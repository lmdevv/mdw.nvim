local config = require("mdw.config")
local index = require("mdw.index")
local live_http = require("mdw.live_http")
local live_render = require("mdw.live_render")
local live_ui = require("mdw.live_ui")
local resolve = require("mdw.resolve")
local workspace = require("mdw.workspace")

local M = {}

local MAX_ASSET_BYTES = 50 * 1024 * 1024

local ALLOWED_ASSET_EXTS = {
  png = true,
  jpg = true,
  jpeg = true,
  gif = true,
  webp = true,
  svg = true,
  avif = true,
  ico = true,
  bmp = true,
}

local session = {
  state = "stopped",
  server = nil,
  host = nil,
  port = nil,
  url = nil,
  token = nil,
  clients = {},
  next_client_id = 1,
  active_buf = nil,
  active_win = nil,
  root = nil,
  augroup = nil,
  render_timer = nil,
  scroll_timer = nil,
  revision = 0,
  last_doc_payload = nil,
  last_scroll_payload = nil,
  link_cache = nil,
}

local function generate_token()
  local bytes = vim.uv.random and vim.uv.random(16) or nil
  if type(bytes) == "string" and #bytes > 0 then
    local hex = {}
    for i = 1, #bytes do
      hex[i] = string.format("%02x", bytes:byte(i))
    end
    return table.concat(hex)
  end
  return string.format("%x%x", vim.uv.hrtime(), math.random(1, 0x7fffffff))
end

local function format_url(host, port)
  if host:find(":", 1, true) then
    return string.format("http://[%s]:%d", host, port)
  end
  return string.format("http://%s:%d", host, port)
end

local function normalize_bind_host(host)
  if host == nil or host == "" or host == "localhost" then
    return "127.0.0.1"
  end
  if host == "127.0.0.1" or host == "::1" then
    return host
  end
  return nil
end

local function is_allowed_host(host_header)
  if type(host_header) ~= "string" or host_header == "" or not session.port then
    return false
  end
  local lower = host_header:lower()
  local port = tostring(session.port)
  return lower == ("127.0.0.1:" .. port)
    or lower == ("localhost:" .. port)
    or lower == ("[::1]:" .. port)
end

local function is_allowed_origin(origin_header)
  if origin_header == nil or origin_header == "" then
    return true
  end
  if type(origin_header) ~= "string" or not session.port then
    return false
  end
  local lower = origin_header:lower()
  local port = tostring(session.port)
  return lower == ("http://127.0.0.1:" .. port)
    or lower == ("http://localhost:" .. port)
    or lower == ("http://[::1]:" .. port)
end

local function is_json_content_type(ct)
  if type(ct) ~= "string" then
    return false
  end
  local media = ct:match("^%s*([^;]+)")
  return media ~= nil and vim.trim(media):lower() == "application/json"
end

local function note_key(relpath)
  local base = vim.fs.basename(relpath)
  local stem = workspace.stem(base)
  local dir = vim.fs.dirname(relpath)
  if dir == nil or dir == "." or dir == "" then
    return stem
  end
  return dir .. "/" .. stem
end

local function get_link_lookup(root)
  local ok_idx, cache = pcall(index.ensure, root)
  if not ok_idx or type(cache) ~= "table" then
    return nil
  end
  if
    session.link_cache
    and session.link_cache.root == root
    and session.link_cache.revision == cache.revision
  then
    return session.link_cache
  end

  local by_relpath = {}
  local by_key = {}
  local by_stem = {}
  local by_alias = {}

  for _, note in pairs(cache.notes or {}) do
    by_relpath[note.relpath] = note
    by_key[note_key(note.relpath)] = note

    local stem = workspace.stem(note.filename or vim.fs.basename(note.relpath)):lower()
    if not by_stem[stem] then
      by_stem[stem] = {}
    end
    by_stem[stem][#by_stem[stem] + 1] = note

    for _, alias in ipairs(note.aliases or {}) do
      local key = alias:lower()
      if not by_alias[key] then
        by_alias[key] = {}
      end
      by_alias[key][#by_alias[key] + 1] = note
    end
  end

  session.link_cache = {
    root = root,
    revision = cache.revision,
    by_relpath = by_relpath,
    by_key = by_key,
    by_stem = by_stem,
    by_alias = by_alias,
  }
  return session.link_cache
end

local function fast_resolve_wikilink(lookup, source_relpath, link)
  local target = vim.trim(link.target or "")
  local candidates = {}
  local seen = {}

  local function push(note)
    if note and not seen[note.relpath] then
      seen[note.relpath] = true
      candidates[#candidates + 1] = note
    end
  end

  if target == "" then
    push(source_relpath and lookup.by_relpath[source_relpath] or nil)
  else
    push(lookup.by_relpath[target])
    push(lookup.by_key[target])
    if not target:find("/", 1, true) then
      local lowered = target:lower()
      for _, note in ipairs(lookup.by_stem[lowered] or {}) do
        push(note)
      end
      for _, note in ipairs(lookup.by_alias[lowered] or {}) do
        push(note)
      end
    end
  end

  if #candidates == 0 then
    return { kind = "missing-note" }
  end
  if #candidates > 1 then
    return { kind = "ambiguous" }
  end
  local note = candidates[1]
  if link.block and link.block ~= "" then
    for _, item in ipairs(note.blocks or {}) do
      if item.id == link.block then
        return { kind = "resolved" }
      end
    end
    return { kind = "missing-location" }
  end
  if link.heading and link.heading ~= "" then
    for _, item in ipairs(note.headings or {}) do
      if item.text == link.heading then
        return { kind = "resolved" }
      end
    end
    return { kind = "missing-location" }
  end
  return { kind = "resolved" }
end

local function close_handle(handle)
  if not handle then
    return
  end
  pcall(function()
    if not handle:is_closing() then
      handle:close()
    end
  end)
end

local function stop_timer(timer)
  if not timer then
    return
  end
  pcall(function()
    timer:stop()
  end)
  close_handle(timer)
end

local function is_note_buf(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  local path = vim.api.nvim_buf_get_name(bufnr)
  return workspace.is_note_name(path) or vim.bo[bufnr].filetype == "markdown"
end

local function find_win_for_buf(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == bufnr then
    return cur_win
  end
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
      return win
    end
  end
  return nil
end

local function cancel_timers()
  if session.render_timer then
    pcall(session.render_timer.stop, session.render_timer)
  end
  if session.scroll_timer then
    pcall(session.scroll_timer.stop, session.scroll_timer)
  end
end

local function remove_client(id)
  local client = session.clients[id]
  if not client then
    return
  end
  session.clients[id] = nil
  close_handle(client.socket)
end

local function write_and_close(client, wire)
  session.clients[client.id] = nil
  local sock = client.socket
  if not sock then
    return
  end
  local ok = pcall(function()
    if sock:is_closing() then
      return
    end
    sock:write(wire, function()
      pcall(function()
        if not sock:is_closing() then
          sock:shutdown(function()
            close_handle(sock)
          end)
        end
      end)
    end)
  end)
  if not ok then
    close_handle(sock)
  end
end

local function send_sse_frame(client, frame)
  local sock = client.socket
  if not sock then
    remove_client(client.id)
    return
  end
  local ok = pcall(function()
    if sock:is_closing() then
      error("closing")
    end
    sock:write(frame, function(err)
      if err then
        remove_client(client.id)
      end
    end)
  end)
  if not ok then
    remove_client(client.id)
  end
end

local function broadcast_sse(event, payload)
  local ok, encoded = pcall(vim.json.encode, payload)
  if not ok then
    return
  end
  local frame = live_http.format_sse(event, encoded)
  local ids = {}
  for id, client in pairs(session.clients) do
    if client.kind == "sse" then
      ids[#ids + 1] = id
    end
  end
  for _, id in ipairs(ids) do
    local client = session.clients[id]
    if client then
      send_sse_frame(client, frame)
    end
  end
end

local function current_relpath(bufnr, root)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if type(name) ~= "string" or name == "" then
    return nil
  end
  if root then
    local rel = workspace.relpath(root, name)
    if rel then
      return rel
    end
  end
  return vim.fs.basename(name)
end

local function compute_doc_payload(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local root = session.root or workspace.resolve(bufnr)
  local relpath = current_relpath(bufnr, root)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)

  local resolve_fn = nil
  if root then
    local lookup = get_link_lookup(root)
    if lookup then
      resolve_fn = function(link)
        return fast_resolve_wikilink(lookup, relpath, link)
      end
    end
  end

  local rendered = live_render.render({
    lines = lines,
    relpath = relpath,
    root = root,
    resolve_link = resolve_fn,
  })

  session.revision = session.revision + 1
  return {
    revision = session.revision,
    title = rendered.title,
    relpath = relpath or "",
    html = rendered.html,
    headings = rendered.headings,
    line_count = rendered.line_count,
  }
end

local function compute_scroll_payload(bufnr, win)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local total = math.max(1, vim.api.nvim_buf_line_count(bufnr))
  local cursor_line = 1
  local top_line = 1
  local bottom_line = total

  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == bufnr then
    local ok_cur, cur = pcall(vim.api.nvim_win_get_cursor, win)
    if ok_cur and cur then
      cursor_line = cur[1]
    end
    local ok_info, bounds = pcall(vim.api.nvim_win_call, win, function()
      return { vim.fn.line("w0"), vim.fn.line("w$") }
    end)
    if ok_info and type(bounds) == "table" then
      top_line = bounds[1] or cursor_line
      bottom_line = bounds[2] or total
    end
  end

  return {
    cursor_line = cursor_line,
    top_line = top_line,
    bottom_line = bottom_line,
    total_lines = total,
  }
end

function M.sync_now(bufnr, win)
  if session.state ~= "running" then
    return false
  end
  bufnr = (bufnr == nil or bufnr == 0) and (session.active_buf or vim.api.nvim_get_current_buf()) or bufnr
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  cancel_timers()
  win = win or find_win_for_buf(bufnr)
  session.active_buf = bufnr
  session.active_win = win
  session.root = workspace.resolve(bufnr)

  local doc = compute_doc_payload(bufnr)
  if doc then
    session.last_doc_payload = doc
    broadcast_sse("update", doc)
  end

  local scroll = compute_scroll_payload(bufnr, win)
  if scroll then
    session.last_scroll_payload = scroll
    broadcast_sse("scroll", scroll)
  end
  return true
end

local function broadcast_scroll_now(bufnr, win)
  if session.state ~= "running" then
    return
  end
  local scroll = compute_scroll_payload(bufnr, win)
  if not scroll then
    return
  end
  session.last_scroll_payload = scroll
  broadcast_sse("scroll", scroll)
end

local function schedule_render(bufnr)
  if session.state ~= "running" then
    return
  end
  local debounce = config.get().preview.live.debounce_ms or 40
  if not session.render_timer then
    session.render_timer = vim.uv.new_timer()
  end
  session.render_timer:stop()
  session.render_timer:start(
    debounce,
    0,
    vim.schedule_wrap(function()
      if session.state ~= "running" then
        return
      end
      local target_buf = bufnr or session.active_buf
      if target_buf and target_buf == session.active_buf and vim.api.nvim_buf_is_valid(target_buf) then
        local win = find_win_for_buf(target_buf)
        M.sync_now(target_buf, win)
      end
    end)
  )
end

local function schedule_scroll(bufnr, win)
  if session.state ~= "running" then
    return
  end
  local debounce = math.min(config.get().preview.live.debounce_ms or 40, 20)
  if not session.scroll_timer then
    session.scroll_timer = vim.uv.new_timer()
  end
  session.scroll_timer:stop()
  session.scroll_timer:start(
    debounce,
    0,
    vim.schedule_wrap(function()
      if session.state ~= "running" then
        return
      end
      local target_buf = bufnr or session.active_buf
      if target_buf and target_buf == session.active_buf and vim.api.nvim_buf_is_valid(target_buf) then
        local target_win = (win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == target_buf)
            and win
          or find_win_for_buf(target_buf)
        if target_win then
          broadcast_scroll_now(target_buf, target_win)
        end
      end
    end)
  )
end

local function read_asset(root, raw_rel)
  if type(root) ~= "string" or root == "" then
    return nil, 404, "Not Found"
  end
  local decoded = live_http.url_decode(raw_rel or "")
  if decoded == "" or decoded:find("\0", 1, true) or decoded:sub(1, 1) == "/" or decoded:find("\\", 1, true) then
    return nil, 403, "Forbidden"
  end
  for seg in decoded:gmatch("[^/]+") do
    if seg == ".." or seg:sub(1, 1) == "." or seg == "node_modules" then
      return nil, 403, "Forbidden"
    end
  end

  local ext = decoded:match("%.([^./\\]+)$")
  if not ext or not ALLOWED_ASSET_EXTS[ext:lower()] then
    return nil, 403, "Forbidden"
  end

  local real_root = vim.uv.fs_realpath(root) or workspace.normalize(root)
  real_root = real_root:gsub("/+$", "")
  local candidate = real_root .. "/" .. decoded
  local real_path = vim.uv.fs_realpath(candidate)
  if not real_path then
    return nil, 404, "Not Found"
  end
  real_path = vim.fs.normalize(real_path)
  local norm_root = vim.fs.normalize(real_root)
  if not vim.startswith(real_path, norm_root .. "/") then
    return nil, 403, "Forbidden"
  end
  local real_rel = real_path:sub(#norm_root + 2)
  if workspace.skipped(real_rel) then
    return nil, 403, "Forbidden"
  end
  local real_ext = real_path:match("%.([^./\\]+)$")
  if not real_ext or not ALLOWED_ASSET_EXTS[real_ext:lower()] then
    return nil, 403, "Forbidden"
  end

  local stat = vim.uv.fs_stat(real_path)
  if not stat or stat.type ~= "file" then
    return nil, 404, "Not Found"
  end
  if stat.size > MAX_ASSET_BYTES then
    return nil, 413, "Payload Too Large"
  end

  local fd = vim.uv.fs_open(real_path, "r", 438)
  if not fd then
    return nil, 404, "Not Found"
  end
  local data = ""
  if stat.size > 0 then
    data = vim.uv.fs_read(fd, stat.size, 0) or ""
  end
  vim.uv.fs_close(fd)
  return data, 200, live_http.mime_type(real_path)
end

local function target_window()
  if not session.active_buf or not vim.api.nvim_buf_is_valid(session.active_buf) then
    return nil
  end
  if
    session.active_win
    and vim.api.nvim_win_is_valid(session.active_win)
    and vim.api.nvim_win_get_buf(session.active_win) == session.active_buf
  then
    return session.active_win
  end
  return find_win_for_buf(session.active_buf)
end

local function handle_request(client, req)
  if session.state ~= "running" then
    remove_client(client.id)
    return
  end

  if not is_allowed_host(req.headers["host"]) or not is_allowed_origin(req.headers["origin"]) then
    write_and_close(
      client,
      live_http.format_response(403, "Forbidden", {
        ["Content-Type"] = "text/plain; charset=utf-8",
      }, "Forbidden")
    )
    return
  end

  local method = req.method
  local path = req.path

  if method == "GET" and (path == "/" or path == "/index.html") then
    local live_cfg = config.get().preview.live
    local html = live_ui.html({
      theme = live_cfg.theme,
      sync_scroll = live_cfg.sync_scroll,
      token = session.token,
    })
    write_and_close(
      client,
      live_http.format_response(200, "OK", {
        ["Content-Type"] = "text/html; charset=utf-8",
        ["Cache-Control"] = "no-store",
        ["X-Content-Type-Options"] = "nosniff",
      }, html)
    )
    return
  end

  if method == "GET" and path == "/events" then
    client.kind = "sse"
    client.handling = false
    if client.socket and not client.socket:is_closing() then
      pcall(client.socket.read_start, client.socket, function(read_err, chunk)
        if read_err or not chunk then
          remove_client(client.id)
        end
      end)
    end
    send_sse_frame(client, live_http.format_sse_headers())
    if session.last_doc_payload then
      local ok, encoded = pcall(vim.json.encode, session.last_doc_payload)
      if ok then
        send_sse_frame(client, live_http.format_sse("update", encoded))
      end
    end
    if session.last_scroll_payload then
      local ok, encoded = pcall(vim.json.encode, session.last_scroll_payload)
      if ok then
        send_sse_frame(client, live_http.format_sse("scroll", encoded))
      end
    end
    return
  end

  if method == "GET" and path == "/api/state" then
    local payload = {
      doc = session.last_doc_payload or vim.NIL,
      scroll = session.last_scroll_payload or vim.NIL,
    }
    local body = vim.json.encode(payload)
    write_and_close(
      client,
      live_http.format_response(200, "OK", {
        ["Content-Type"] = "application/json; charset=utf-8",
        ["Cache-Control"] = "no-store",
        ["X-Content-Type-Options"] = "nosniff",
      }, body)
    )
    return
  end

  if method == "GET" and vim.startswith(path, "/asset/") then
    local rel = path:sub(8)
    local data, code, info = read_asset(session.root, rel)
    if not data then
      write_and_close(
        client,
        live_http.format_response(code, info, {
          ["Content-Type"] = "text/plain; charset=utf-8",
          ["X-Content-Type-Options"] = "nosniff",
        }, info)
      )
      return
    end
    write_and_close(
      client,
      live_http.format_response(200, "OK", {
        ["Content-Type"] = info,
        ["Cache-Control"] = "no-cache",
        ["X-Content-Type-Options"] = "nosniff",
        ["Content-Security-Policy"] = "default-src 'none'; sandbox",
      }, data)
    )
    return
  end

  if method == "POST" and (path == "/api/jump" or path == "/api/open") then
    if not session.token or req.headers["x-mdw-token"] ~= session.token then
      write_and_close(
        client,
        live_http.format_response(403, "Forbidden", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"error":"invalid token"}')
      )
      return
    end
    if not is_json_content_type(req.headers["content-type"]) then
      write_and_close(
        client,
        live_http.format_response(415, "Unsupported Media Type", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"error":"content-type must be application/json"}')
      )
      return
    end
  end

  if method == "POST" and path == "/api/jump" then
    local ok, body = pcall(vim.json.decode, req.body)
    if not ok or type(body) ~= "table" or type(body.line) ~= "number" then
      write_and_close(
        client,
        live_http.format_response(400, "Bad Request", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"error":"invalid line"}')
      )
      return
    end
    local win = target_window()
    if not win then
      write_and_close(
        client,
        live_http.format_response(409, "Conflict", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"error":"no active note window"}')
      )
      return
    end
    local buf = vim.api.nvim_win_get_buf(win)
    local max_line = math.max(1, vim.api.nvim_buf_line_count(buf))
    local line = math.max(1, math.min(math.floor(body.line), max_line))
    pcall(vim.api.nvim_win_set_cursor, win, { line, 0 })
    pcall(vim.api.nvim_win_call, win, function()
      vim.cmd("normal! zz")
    end)
    broadcast_scroll_now(buf, win)
    write_and_close(
      client,
      live_http.format_response(200, "OK", {
        ["Content-Type"] = "application/json; charset=utf-8",
      }, '{"ok":true}')
    )
    return
  end

  if method == "POST" and path == "/api/open" then
    local ok, body = pcall(vim.json.decode, req.body)
    if not ok or type(body) ~= "table" then
      write_and_close(
        client,
        live_http.format_response(400, "Bad Request", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"error":"invalid payload"}')
      )
      return
    end

    local win = target_window()
    if not win then
      write_and_close(
        client,
        live_http.format_response(409, "Conflict", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"error":"no active note window"}')
      )
      return
    end

    local root = session.root
    if not root and session.active_buf and vim.api.nvim_buf_is_valid(session.active_buf) then
      root = workspace.resolve(session.active_buf)
    end
    if not root then
      write_and_close(
        client,
        live_http.format_response(200, "OK", {
          ["Content-Type"] = "application/json; charset=utf-8",
        }, '{"ok":false,"kind":"no-workspace"}')
      )
      return
    end

    pcall(index.ensure, root)
    if session.active_buf and vim.api.nvim_buf_is_valid(session.active_buf) then
      pcall(index.sync_buffer, session.active_buf, "buffer")
    end
    local source_rel = session.active_buf
        and vim.api.nvim_buf_is_valid(session.active_buf)
        and current_relpath(session.active_buf, root)
      or ""
    local link = {
      syntax = type(body.syntax) == "string" and body.syntax or "wikilink",
      target = type(body.target) == "string" and body.target or "",
      heading = type(body.heading) == "string" and body.heading or nil,
      block = type(body.block) == "string" and body.block or nil,
    }
    local result = resolve.resolve(root, source_rel, link)
    if
      (result.kind == "resolved" or result.kind == "missing-location" or result.kind == "ambiguous")
      and result.matches[1]
    then
      local match = result.matches[1]
      local open_ok = true
      local open_err = nil
      local ok_call, call_err = pcall(vim.api.nvim_win_call, win, function()
        local cur_name = vim.api.nvim_buf_get_name(0)
        local same_file = cur_name ~= "" and workspace.normalize(cur_name) == workspace.normalize(match.path)
        if not same_file then
          vim.cmd.edit(vim.fn.fnameescape(match.path))
        end
        local max_line = math.max(1, vim.api.nvim_buf_line_count(0))
        local target_line = math.max(1, math.min(match.line or 1, max_line))
        pcall(vim.api.nvim_win_set_cursor, 0, { target_line, 0 })
      end)
      if not ok_call then
        open_ok = false
        open_err = tostring(call_err)
      else
        local new_buf = vim.api.nvim_win_get_buf(win)
        session.active_buf = new_buf
        session.active_win = win
        M.sync_now(new_buf, win)
      end
      write_and_close(
        client,
        live_http.format_response(
          200,
          "OK",
          { ["Content-Type"] = "application/json; charset=utf-8" },
          vim.json.encode({ ok = open_ok, relpath = match.relpath, line = match.line or 1, error = open_err })
        )
      )
      return
    end

    write_and_close(
      client,
      live_http.format_response(
        200,
        "OK",
        { ["Content-Type"] = "application/json; charset=utf-8" },
        vim.json.encode({ ok = false, kind = result.kind })
      )
    )
    return
  end

  write_and_close(
    client,
    live_http.format_response(404, "Not Found", {
      ["Content-Type"] = "text/plain; charset=utf-8",
    }, "Not Found")
  )
end

local function on_connection(err)
  if err or session.state ~= "running" or not session.server then
    return
  end
  local sock = vim.uv.new_tcp()
  if not sock then
    return
  end
  local accepted = session.server:accept(sock)
  if not accepted then
    close_handle(sock)
    return
  end

  local id = session.next_client_id
  session.next_client_id = id + 1
  local client = {
    id = id,
    socket = sock,
    kind = "http",
    handling = false,
    buf = "",
  }
  session.clients[id] = client

  sock:read_start(function(read_err, chunk)
    if read_err then
      remove_client(id)
      return
    end
    if not chunk then
      if client.handling then
        pcall(sock.read_stop, sock)
        return
      end
      remove_client(id)
      return
    end
    if client.kind == "sse" or client.handling then
      return
    end
    client.buf = client.buf .. chunk
    local parsed = live_http.parse_request(client.buf)
    if parsed.status == "incomplete" then
      return
    end
    client.handling = true
    pcall(sock.read_stop, sock)
    if parsed.status == "error" then
      write_and_close(
        client,
        live_http.format_response(parsed.code, parsed.reason, {
          ["Content-Type"] = "text/plain; charset=utf-8",
        }, parsed.reason)
      )
      return
    end
    client.buf = ""
    vim.schedule(function()
      if session.clients[id] then
        handle_request(client, parsed)
      end
    end)
  end)
end

local function setup_autocmds()
  local group = vim.api.nvim_create_augroup("mdw_live", { clear = true })
  session.augroup = group

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost" }, {
    group = group,
    callback = function(ev)
      if session.state ~= "running" then
        return
      end
      if ev.buf == session.active_buf then
        schedule_render(ev.buf)
      elseif config.get().preview.live.follow_buffer and is_note_buf(ev.buf) then
        session.active_buf = ev.buf
        session.active_win = find_win_for_buf(ev.buf)
        schedule_render(ev.buf)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinScrolled" }, {
    group = group,
    callback = function(ev)
      if session.state ~= "running" then
        return
      end
      if not config.get().preview.live.sync_scroll then
        return
      end
      local win = (ev.event == "WinScrolled" and tonumber(ev.match)) or vim.api.nvim_get_current_win()
      if not win or not vim.api.nvim_win_is_valid(win) then
        return
      end
      local buf = vim.api.nvim_win_get_buf(win)
      if buf == session.active_buf then
        session.active_win = win
        schedule_scroll(buf, win)
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    callback = function(ev)
      if session.state ~= "running" then
        return
      end
      if not config.get().preview.live.follow_buffer then
        return
      end
      if is_note_buf(ev.buf) then
        cancel_timers()
        local win = vim.api.nvim_get_current_win()
        session.active_buf = ev.buf
        session.active_win = win
        M.sync_now(ev.buf, win)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = group,
    callback = function(ev)
      if session.state ~= "running" then
        return
      end
      if ev.buf == session.active_buf then
        cancel_timers()
        session.active_buf = nil
        session.active_win = nil
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.stop()
    end,
  })
end

function M.start(opts)
  opts = opts or {}
  if session.state == "running" then
    local cur_buf = vim.api.nvim_get_current_buf()
    if is_note_buf(cur_buf) then
      M.sync_now(cur_buf, vim.api.nvim_get_current_win())
    end
    if opts.open == true then
      local ok, proc, open_err = pcall(vim.ui.open, session.url)
      if not ok then
        return nil, tostring(proc)
      end
      if not proc then
        return nil, open_err or "could not open the browser"
      end
    end
    return session.url, nil
  end

  local live_cfg = config.get().preview.live
  local raw_host = opts.host or live_cfg.host or "127.0.0.1"
  local host = normalize_bind_host(raw_host)
  if not host then
    return nil, "live preview host must be loopback (127.0.0.1, localhost, or ::1)"
  end
  local port = opts.port ~= nil and opts.port or live_cfg.port or 0

  local server = vim.uv.new_tcp()
  if not server then
    return nil, "could not create TCP server"
  end

  local pcall_ok, ok_bind, bind_err = pcall(server.bind, server, host, port)
  if not pcall_ok or not ok_bind then
    close_handle(server)
    return nil, "could not bind live preview server: " .. tostring(pcall_ok and bind_err or ok_bind)
  end

  local listen_pcall, ok_listen, listen_err = pcall(server.listen, server, 128, on_connection)
  if not listen_pcall or not ok_listen then
    close_handle(server)
    return nil, "could not listen on live preview server: " .. tostring(listen_pcall and listen_err or ok_listen)
  end

  local addr = server:getsockname()
  local actual_port = addr and addr.port or port
  local url = format_url(host, actual_port)

  session.state = "running"
  session.server = server
  session.host = host
  session.port = actual_port
  session.url = url
  session.token = generate_token()
  session.clients = {}
  session.revision = 0
  session.last_doc_payload = nil
  session.last_scroll_payload = nil
  session.link_cache = nil

  setup_autocmds()

  local cur_buf = vim.api.nvim_get_current_buf()
  if is_note_buf(cur_buf) then
    M.sync_now(cur_buf, vim.api.nvim_get_current_win())
  end

  if opts.open == true then
    local ok, proc, open_err = pcall(vim.ui.open, url)
    if not ok then
      return nil, tostring(proc)
    end
    if not proc then
      return nil, open_err or "could not open the browser"
    end
  end

  return url, nil
end

function M.stop()
  if session.state ~= "running" then
    return false
  end

  local close_frame = live_http.format_sse("close", "{}")
  local clients = session.clients
  session.clients = {}

  for _, client in pairs(clients) do
    local sock = client.socket
    if sock then
      if client.kind == "sse" then
        local ok = pcall(function()
          if not sock:is_closing() then
            sock:write(close_frame, function()
              pcall(function()
                if not sock:is_closing() then
                  sock:shutdown(function()
                    close_handle(sock)
                  end)
                end
              end)
            end)
          end
        end)
        if not ok then
          close_handle(sock)
        end
      else
        close_handle(sock)
      end
    end
  end

  stop_timer(session.render_timer)
  stop_timer(session.scroll_timer)
  session.render_timer = nil
  session.scroll_timer = nil

  if session.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, session.augroup)
    session.augroup = nil
  end

  close_handle(session.server)
  session.server = nil
  session.state = "stopped"
  session.host = nil
  session.port = nil
  session.url = nil
  session.token = nil
  session.active_buf = nil
  session.active_win = nil
  session.root = nil
  session.last_doc_payload = nil
  session.last_scroll_payload = nil
  session.link_cache = nil
  return true
end

function M.open_current(bufnr, opts)
  opts = opts or {}
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if not is_note_buf(bufnr) then
    return nil, "open a note first"
  end
  local win = find_win_for_buf(bufnr)
  local url, err = M.start({ open = false })
  if not url then
    return nil, err
  end
  session.active_buf = bufnr
  session.active_win = win
  M.sync_now(bufnr, win)

  local should_open = opts.open
  if should_open == nil then
    should_open = config.get().preview.live.open ~= false
  end
  if should_open then
    local ok, proc, open_err = pcall(vim.ui.open, url)
    if not ok then
      return nil, tostring(proc)
    end
    if not proc then
      return nil, open_err or "could not open the browser"
    end
  end
  return url, nil
end

function M.toggle(opts)
  if session.state == "running" then
    M.stop()
    return false, nil
  end
  return M.open_current(0, opts)
end

function M.status()
  local sse_count = 0
  for _, client in pairs(session.clients) do
    if client.kind == "sse" then
      sse_count = sse_count + 1
    end
  end
  local relpath = nil
  if session.active_buf and vim.api.nvim_buf_is_valid(session.active_buf) then
    relpath = current_relpath(session.active_buf, session.root)
  end
  return {
    running = session.state == "running",
    state = session.state,
    host = session.host,
    port = session.port,
    url = session.url,
    clients = sse_count,
    buf = session.active_buf,
    relpath = relpath,
    revision = session.revision,
  }
end

function M.reset()
  M.stop()
end

return M
