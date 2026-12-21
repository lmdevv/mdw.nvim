local config = require("mdw.config")
local create = require("mdw.create")
local index = require("mdw.index")
local obsidian = require("mdw.obsidian")
local resolve = require("mdw.resolve")
local workspace = require("mdw.workspace")

local M = {}

local DEFAULT_FLAGS = {
  "tags",
  "folders",
  "attachments",
  "orphans",
  "unresolved",
  "arrows",
}

local CODEBASE_MARKERS = {
  "Cargo.toml",
  "package.json",
  "pyproject.toml",
  "setup.py",
  "go.mod",
  "flake.nix",
  "Makefile",
  "GNUmakefile",
  "CMakeLists.txt",
  "tsconfig.json",
  "composer.json",
  "Gemfile",
  "pom.xml",
  "build.gradle",
  "build.gradle.kts",
  "mix.exs",
  "deno.json",
  "deno.jsonc",
  "pubspec.yaml",
  "Package.swift",
  "meson.build",
  "build.zig",
  "justfile",
  "Justfile",
}

local CODE_EXTENSIONS = {
  lua = true,
  rs = true,
  ts = true,
  tsx = true,
  js = true,
  jsx = true,
  mjs = true,
  cjs = true,
  py = true,
  go = true,
  c = true,
  h = true,
  cpp = true,
  cc = true,
  cxx = true,
  hpp = true,
  java = true,
  kt = true,
  kts = true,
  swift = true,
  rb = true,
  php = true,
  nix = true,
  sh = true,
  bash = true,
  zsh = true,
  zig = true,
  cs = true,
  ex = true,
  exs = true,
  hs = true,
  ml = true,
  mli = true,
  scala = true,
  vue = true,
  svelte = true,
  css = true,
  scss = true,
  html = true,
  sql = true,
  tf = true,
  proto = true,
}

local SKIP_SCAN_DIRS = {
  node_modules = true,
  target = true,
  dist = true,
  build = true,
  vendor = true,
}

local mapped_keys = {}

local session = {
  state = "stopped",
  root = nil,
  buf = nil,
  win = nil,
  job_id = nil,
  origin_win = nil,
  sock_path = nil,
  server_pipe = nil,
  client_pipe = nil,
  pending_cmds = {},
  scope = nil,
  read_buf = "",
  ready = false,
}

local function is_interactive()
  return #vim.api.nvim_list_uis() > 0
end

local function is_windows()
  return vim.fn.has("win32") == 1
end

local function safe_close_pipe(pipe)
  if not pipe then
    return
  end
  pcall(function()
    if not pipe:is_closing() then
      pcall(pipe.read_stop, pipe)
      pipe:close()
    end
  end)
end

local function job_running(job_id)
  if type(job_id) ~= "number" or job_id <= 0 then
    return false
  end
  local ok, res = pcall(vim.fn.jobwait, { job_id }, 0)
  return ok and type(res) == "table" and res[1] == -1
end

local function is_normal_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local cfg = vim.api.nvim_win_get_config(win)
  return (cfg.relative or "") == ""
end

local function resolve_executable(cmd)
  if type(cmd) ~= "string" or cmd == "" then
    return nil
  end
  if cmd:find("/", 1, true) or cmd:find("\\", 1, true) or vim.startswith(cmd, "~") then
    local expanded = vim.fs.normalize(vim.fn.expand(cmd))
    local stat = vim.uv.fs_stat(expanded)
    if stat and stat.type == "file" and vim.fn.executable(expanded) == 1 then
      return expanded
    end
    return nil
  end
  local resolved = vim.fn.exepath(cmd)
  if type(resolved) == "string" and resolved ~= "" and vim.fn.executable(resolved) == 1 then
    return vim.fs.normalize(resolved)
  end
  return nil
end

local function window_dimension(spec, available, min_size)
  local size
  if spec <= 1 then
    size = math.floor(available * spec + 0.5)
  else
    size = math.floor(spec)
  end
  return math.max(min_size, math.min(size, available))
end

local function window_config(root)
  local win_cfg = config.get().graph.window
  local border = win_cfg.border
  local has_border = border ~= nil and border ~= "none" and border ~= ""
  local pad = has_border and 2 or 0
  local total_w = math.max(1, vim.o.columns)
  local total_h = math.max(1, vim.o.lines - vim.o.cmdheight)
  local avail_w = math.max(1, total_w - pad)
  local avail_h = math.max(1, total_h - pad)
  local width = window_dimension(win_cfg.width, avail_w, math.min(10, avail_w))
  local height = window_dimension(win_cfg.height, avail_h, math.min(5, avail_h))
  local row = math.max(0, math.floor((total_h - height - pad) / 2))
  local col = math.max(0, math.floor((total_w - width - pad) / 2))
  local opts = {
    relative = "editor",
    style = "minimal",
    width = width,
    height = height,
    row = row,
    col = col,
    border = border,
    zindex = 50,
  }
  if has_border then
    local name = root and vim.fs.basename(root) or ""
    if name ~= "" then
      opts.title = " mdw graph · " .. name .. " "
      opts.title_pos = "center"
    else
      opts.title = " mdw graph "
      opts.title_pos = "center"
    end
  end
  return opts
end

local function open_float(buf, root)
  local win = vim.api.nvim_open_win(buf, true, window_config(root))
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].cursorline = false
  pcall(function()
    vim.wo[win].winfixbuf = true
  end)
  return win
end

local function focus_target_window()
  if is_normal_window(session.origin_win) then
    vim.api.nvim_set_current_win(session.origin_win)
    return session.origin_win
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if win ~= session.win and is_normal_window(win) then
      session.origin_win = win
      vim.api.nvim_set_current_win(win)
      return win
    end
  end
  return vim.api.nvim_get_current_win()
end

local function sync_state()
  if session.state == "stopped" then
    return
  end
  local alive = session.buf
    and vim.api.nvim_buf_is_valid(session.buf)
    and job_running(session.job_id)
  if not alive then
    M.close()
    return
  end
  if session.state == "visible" and (not session.win or not vim.api.nvim_win_is_valid(session.win)) then
    session.win = nil
    session.state = "hidden"
  end
end

local function hide_window()
  local win = session.win
  session.win = nil
  if win and vim.api.nvim_win_is_valid(win) then
    if vim.api.nvim_get_current_win() == win and vim.api.nvim_get_mode().mode == "t" then
      pcall(vim.cmd, "stopinsert")
    end
    pcall(vim.api.nvim_win_close, win, true)
  end
  if session.buf and vim.api.nvim_buf_is_valid(session.buf) and job_running(session.job_id) then
    session.state = "hidden"
  else
    session.state = "stopped"
  end
  focus_target_window()
end

local function flush_pending()
  local client = session.client_pipe
  if not client or client:is_closing() then
    return
  end
  local queued = session.pending_cmds
  session.pending_cmds = {}
  for _, payload in ipairs(queued) do
    pcall(function()
      client:write(payload)
    end)
  end
end

local function send_command(cmd)
  local ok, encoded = pcall(vim.json.encode, cmd)
  if not ok then
    return false
  end
  local payload = encoded .. "\n"
  local client = session.client_pipe
  if client and not client:is_closing() then
    local write_ok = pcall(function()
      client:write(payload)
    end)
    if write_ok then
      return true
    end
  end
  session.pending_cmds[#session.pending_cmds + 1] = payload
  return false
end

local function open_in_mode(path, mode, line)
  local escaped = vim.fn.fnameescape(path)
  if mode == "vsplit" then
    vim.cmd.vsplit(escaped)
  elseif mode == "split" then
    vim.cmd.split(escaped)
  elseif mode == "tab" then
    vim.cmd.tabedit(escaped)
  else
    vim.cmd.edit(escaped)
  end
  if type(line) == "number" and line >= 1 then
    local total = math.max(1, vim.api.nvim_buf_line_count(0))
    local row = math.min(math.floor(line), total)
    pcall(vim.api.nvim_win_set_cursor, 0, { row, 0 })
  end
  index.sync_buffer(0, "auto")
end

local function handle_ipc_message(msg)
  if type(msg) ~= "table" or type(msg.type) ~= "string" then
    return
  end
  if msg.type == "ready" then
    session.ready = true
    return
  end
  if msg.type == "open_note" then
    if type(msg.path) ~= "string" or msg.path == "" then
      return
    end
    hide_window()
    focus_target_window()
    open_in_mode(msg.path, msg.mode, msg.line)
    return
  end
  if msg.type == "open_unresolved" then
    local root = session.root
    hide_window()
    focus_target_window()
    local title = type(msg.title) == "string" and msg.title or ""
    if title == "" and type(msg.key) == "string" then
      title = msg.key:gsub("^unresolved:", "")
    end
    local proposed = resolve.proposed_wikilink(msg.source or "", title)
    if not proposed and title ~= "" then
      proposed = workspace.is_note_name(title) and title or (title .. ".md")
    end
    if not proposed or proposed == "" then
      vim.notify("mdw: could not determine note path for unresolved link", vim.log.levels.ERROR)
      return
    end
    create.start({ root = root, relpath = proposed }, function(written, err)
      if not written then
        if err and err ~= "cancelled" then
          vim.notify("mdw: " .. tostring(err), vim.log.levels.ERROR)
        end
        return
      end
      focus_target_window()
      open_in_mode(written, msg.mode)
      if session.state ~= "stopped" then
        send_command({ type = "rescan" })
      end
    end)
  end
end

local function handle_ipc_line(line)
  local ok, decoded = pcall(vim.json.decode, line)
  if not ok or type(decoded) ~= "table" then
    return
  end
  handle_ipc_message(decoded)
end

local function make_socket_path()
  local run_dir = vim.fn.stdpath("run")
  if type(run_dir) ~= "string" or run_dir == "" then
    run_dir = "/tmp"
  end
  local name = string.format("mdw-graph-%d-%d.sock", vim.fn.getpid(), vim.uv.hrtime())
  local sock = vim.fs.normalize(run_dir .. "/" .. name)
  if #sock >= 100 or pcall(vim.fn.mkdir, run_dir, "p") ~= true then
    sock = "/tmp/" .. name
  end
  return sock
end

local function start_ipc_server()
  local sock_path = make_socket_path()
  pcall(vim.uv.fs_unlink, sock_path)
  local server = vim.uv.new_pipe(false)
  if not server then
    return nil, nil, "could not allocate IPC pipe"
  end
  local ok_bind, bind_err = server:bind(sock_path)
  if not ok_bind then
    safe_close_pipe(server)
    return nil, nil, "could not bind graph IPC socket: " .. tostring(bind_err)
  end
  local ok_listen, listen_err = server:listen(16, function(err)
    if err then
      return
    end
    local client = vim.uv.new_pipe(false)
    if not client then
      return
    end
    local ok_accept = server:accept(client)
    if not ok_accept or session.server_pipe ~= server then
      safe_close_pipe(client)
      return
    end
    if session.client_pipe and session.client_pipe ~= client then
      safe_close_pipe(session.client_pipe)
    end
    session.client_pipe = client
    session.read_buf = ""
    flush_pending()
    client:read_start(function(read_err, chunk)
      if session.client_pipe ~= client then
        return
      end
      if read_err or not chunk then
        safe_close_pipe(client)
        if session.client_pipe == client then
          session.client_pipe = nil
        end
        return
      end
      session.read_buf = session.read_buf .. chunk
      while true do
        local nl = session.read_buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = vim.trim(session.read_buf:sub(1, nl - 1))
        session.read_buf = session.read_buf:sub(nl + 1)
        if line ~= "" then
          vim.schedule(function()
            handle_ipc_line(line)
          end)
        end
      end
    end)
  end)
  if not ok_listen then
    safe_close_pipe(server)
    pcall(vim.uv.fs_unlink, sock_path)
    return nil, nil, "could not listen on graph IPC socket: " .. tostring(listen_err)
  end
  return sock_path, server, nil
end

local function unmap_keys()
  for _, lhs in ipairs(mapped_keys) do
    pcall(vim.keymap.del, "n", lhs)
  end
  mapped_keys = {}
end

local function cleanup_session(stop_job)
  local job_id = session.job_id
  local buf = session.buf
  local win = session.win
  local sock_path = session.sock_path
  local server_pipe = session.server_pipe
  local client_pipe = session.client_pipe
  local origin_win = session.origin_win

  if stop_job and client_pipe and not client_pipe:is_closing() then
    pcall(function()
      client_pipe:write('{"type":"quit"}\n')
    end)
  end

  session.state = "stopped"
  session.root = nil
  session.buf = nil
  session.win = nil
  session.job_id = nil
  session.origin_win = nil
  session.sock_path = nil
  session.server_pipe = nil
  session.client_pipe = nil
  session.pending_cmds = {}
  session.scope = nil
  session.read_buf = ""
  session.ready = false

  if stop_job and type(job_id) == "number" and job_id > 0 then
    pcall(vim.fn.jobstop, job_id)
  end
  if win and vim.api.nvim_win_is_valid(win) then
    if vim.api.nvim_get_current_win() == win and vim.api.nvim_get_mode().mode == "t" then
      pcall(vim.cmd, "stopinsert")
    end
    pcall(vim.api.nvim_win_close, win, true)
  end
  if buf and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end
  safe_close_pipe(client_pipe)
  safe_close_pipe(server_pipe)
  if sock_path then
    pcall(vim.uv.fs_unlink, sock_path)
  end
  if is_normal_window(origin_win) then
    pcall(vim.api.nvim_set_current_win, origin_win)
  end
end

function M.plugin_root()
  local info = debug.getinfo(1, "S")
  local source = info and info.source or ""
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  if source == "" then
    return nil
  end
  local path = workspace.normalize(source)
  return workspace.normalize(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(path))))
end

function M.managed_binary_path()
  local ext = is_windows() and ".exe" or ""
  return vim.fs.normalize(vim.fn.stdpath("data") .. "/mdw/bin/mdw-graph" .. ext)
end

function M.binary()
  local configured = config.get().graph.command
  if type(configured) == "string" and configured ~= "" then
    local resolved = resolve_executable(configured)
    if resolved then
      return resolved, "config"
    end
    return nil, nil
  end
  local on_path = resolve_executable("mdw-graph")
  if on_path then
    return on_path, "path"
  end
  local managed = resolve_executable(M.managed_binary_path())
  if managed then
    return managed, "managed"
  end
  local plugin_root = M.plugin_root()
  if plugin_root then
    local ext = is_windows() and ".exe" or ""
    local built = resolve_executable(plugin_root .. "/graph/target/release/mdw-graph" .. ext)
    if built then
      return built, "source"
    end
  end
  return nil, nil
end

function M.available()
  return M.binary() ~= nil
end

function M.root(bufnr)
  bufnr = bufnr or 0
  local pinned = config.get().workspace.root
  if type(pinned) == "string" and pinned ~= "" then
    return workspace.resolve(bufnr)
  end
  if vim.bo[bufnr].filetype == "mdw-sidebar" then
    local source = vim.b[bufnr].mdw_source
    if type(source) == "string" and source ~= "" then
      local anchor = vim.fs.dirname(workspace.normalize(source))
      local markers = vim.fs.find(".obsidian", { path = anchor, upward = true, type = "directory" })
      if markers[1] then
        return workspace.normalize(vim.fs.dirname(markers[1]))
      end
    end
  end
  local vault = obsidian.vault_root(bufnr)
  if vault then
    return vault
  end
  return workspace.resolve(bufnr)
end

local function is_code_file(name)
  local ext = name:match("%.([^%.]+)$")
  return ext ~= nil and CODE_EXTENSIONS[ext:lower()] == true
end

local function scan_workspace_mix(root)
  local notes = 0
  local code = 0
  local seen = 0
  local max_files = 250
  local max_depth = 4

  local function walk(dir, depth)
    if depth > max_depth or seen >= max_files then
      return
    end
    local ok, iter = pcall(vim.fs.dir, dir)
    if not ok or type(iter) ~= "function" then
      return
    end
    for name, typ in iter do
      if seen >= max_files then
        return
      end
      if name:sub(1, 1) ~= "." and not SKIP_SCAN_DIRS[name] then
        if typ == "directory" then
          walk(dir .. "/" .. name, depth + 1)
        elseif typ == "file" or typ == "link" then
          seen = seen + 1
          if workspace.is_note_name(name) then
            notes = notes + 1
          elseif is_code_file(name) then
            code = code + 1
          end
        end
      end
    end
  end

  walk(root, 0)
  return notes, code
end

function M.eligible(root, opts)
  opts = opts or {}
  local cfg = config.get()
  local policy = opts.workspaces or cfg.graph.workspaces or "vault"
  if opts.force == true or policy == "any" then
    return true, nil, "any"
  end

  local norm_root = workspace.normalize(root)
  local obs_stat = vim.uv.fs_stat(norm_root .. "/.obsidian")
  if obs_stat and obs_stat.type == "directory" then
    return true, nil, "obsidian"
  end
  if policy == "obsidian" then
    return false,
      "graph view requires an Obsidian vault (.obsidian directory not found); use :Mdw! graph to open anyway",
      "not-obsidian"
  end

  local pinned = cfg.workspace.root
  if type(pinned) == "string" and pinned ~= "" then
    local pinned_norm = pinned:sub(1, 1) == "/" and workspace.normalize(pinned)
      or workspace.normalize(vim.fn.getcwd() .. "/" .. pinned)
    if pinned_norm == norm_root then
      return true, nil, "pinned"
    end
  end

  for _, marker in ipairs(CODEBASE_MARKERS) do
    if vim.uv.fs_stat(norm_root .. "/" .. marker) then
      return false,
        string.format("graph view is disabled in codebases (found %s); use :Mdw! graph to open anyway", marker),
        "codebase"
    end
  end

  local notes, code = scan_workspace_mix(norm_root)
  if notes == 0 then
    return false,
      "graph view requires an Obsidian vault or Markdown workspace (no notes found); use :Mdw! graph to open anyway",
      "no-notes"
  end
  if code > 0 and (notes < 2 or code * 4 > notes) then
    return false,
      string.format(
        "graph view is disabled in codebases (%d code files, %d notes); use :Mdw! graph to open anyway",
        code,
        notes
      ),
      "codebase"
  end

  return true, nil, "markdown"
end

function M.argv(root, opts)
  opts = opts or {}
  local cfg = config.get()
  local bin = opts.bin or M.binary() or "mdw-graph"
  local argv = { bin, root }
  local sock = opts.ipc or opts.sock_path
  if type(sock) == "string" and sock ~= "" then
    argv[#argv + 1] = "--ipc"
    argv[#argv + 1] = sock
  end
  local extensions = opts.extensions or cfg.notes.extensions
  if type(extensions) == "table" and #extensions > 0 then
    argv[#argv + 1] = "--extensions"
    argv[#argv + 1] = table.concat(extensions, ",")
  end
  local defaults = vim.tbl_extend("force", {}, cfg.graph.defaults or {}, opts.defaults or {})
  for _, flag in ipairs(DEFAULT_FLAGS) do
    if defaults[flag] == true then
      argv[#argv + 1] = "--" .. flag
    elseif defaults[flag] == false then
      argv[#argv + 1] = "--no-" .. flag
    end
  end
  local target = opts.relpath or opts.select
  if opts.scope == "local" and type(target) == "string" and target ~= "" then
    local depth = opts.depth or defaults.depth or 1
    argv[#argv + 1] = "--local"
    argv[#argv + 1] = target
    argv[#argv + 1] = "--depth"
    argv[#argv + 1] = tostring(depth)
  else
    if type(target) == "string" and target ~= "" then
      argv[#argv + 1] = "--select"
      argv[#argv + 1] = target
    end
    local depth = opts.depth or defaults.depth
    if type(depth) == "number" and depth ~= 1 then
      argv[#argv + 1] = "--depth"
      argv[#argv + 1] = tostring(depth)
    end
  end
  return argv
end

function M.state()
  sync_state()
  return {
    state = session.state,
    root = session.root,
    buf = session.buf,
    win = session.win,
    job_id = session.job_id,
    origin_win = session.origin_win,
    sock_path = session.sock_path,
    scope = session.scope,
    ready = session.ready,
  }
end

function M.send(cmd)
  sync_state()
  if session.state == "stopped" then
    return false
  end
  return send_command(cmd)
end

function M.close()
  cleanup_session(true)
  return true
end

function M.open(opts)
  opts = opts or {}
  sync_state()
  local current_win = vim.api.nvim_get_current_win()
  local origin_win
  if session.win and current_win == session.win and is_normal_window(session.origin_win) then
    origin_win = session.origin_win
  elseif is_normal_window(current_win) then
    origin_win = current_win
  else
    origin_win = focus_target_window()
  end
  local source_buf = (origin_win and vim.api.nvim_win_is_valid(origin_win))
      and vim.api.nvim_win_get_buf(origin_win)
    or vim.api.nvim_get_current_buf()

  local root = opts.root and workspace.normalize(opts.root) or M.root(source_buf)
  local allowed, reason = M.eligible(root, opts)
  if not allowed then
    return nil, reason
  end
  local scope = opts.scope or "global"
  local depth = opts.depth or config.get().graph.defaults.depth or 1

  local note_path = nil
  local note_relpath = nil
  if type(opts.relpath) == "string" and opts.relpath ~= "" then
    note_relpath = opts.relpath
    note_path = workspace.normalize(root .. "/" .. note_relpath)
  elseif type(opts.path) == "string" and opts.path ~= "" then
    note_path = workspace.normalize(opts.path)
    note_relpath = workspace.relpath(root, note_path)
  elseif vim.api.nvim_buf_is_valid(source_buf) then
    local name = vim.api.nvim_buf_get_name(source_buf)
    if workspace.is_note_name(name) then
      local norm = workspace.normalize(name)
      local rel = workspace.relpath(root, norm)
      if rel then
        note_path = norm
        note_relpath = rel
      end
    end
  end

  if scope == "local" and not note_relpath then
    return nil, "open a note inside the workspace first"
  end

  local bin = opts.bin or M.binary()
  if not bin then
    local err = "mdw-graph was not found; run :mdw graph install"
    if is_interactive() and not opts.no_prompt then
      local choice = vim.fn.confirm(
        "mdw-graph was not found. Install it now?",
        "&Download prebuilt\n&Build with cargo\n&Cancel",
        1
      )
      if choice == 1 then
        local installed, inst_err = M.install({ source = false })
        if installed then
          bin = M.binary() or installed
        else
          return nil, inst_err or err
        end
      elseif choice == 2 then
        local installed, inst_err = M.install({ source = true })
        if installed then
          bin = M.binary() or installed
        else
          return nil, inst_err or err
        end
      end
    end
    if not bin then
      return nil, err
    end
  end

  if
    session.state ~= "stopped"
    and session.root == root
    and session.buf
    and vim.api.nvim_buf_is_valid(session.buf)
    and job_running(session.job_id)
  then
    local prev_scope = session.scope or "global"
    session.origin_win = origin_win
    session.scope = scope
    if session.state == "hidden" or not session.win or not vim.api.nvim_win_is_valid(session.win) then
      session.win = open_float(session.buf, root)
      session.state = "visible"
    else
      vim.api.nvim_set_current_win(session.win)
    end
    if scope == "local" then
      send_command({ type = "local", path = note_path, depth = depth })
    else
      if prev_scope == "local" then
        send_command({ type = "global" })
      end
      if note_path then
        send_command({ type = "focus", path = note_path })
      end
    end
    if is_interactive() then
      pcall(vim.cmd, "startinsert")
    end
    return true
  end

  cleanup_session(true)
  local sock_path, server_pipe, ipc_err = start_ipc_server()
  if not sock_path or not server_pipe then
    return nil, ipc_err
  end

  local argv = M.argv(root, {
    bin = bin,
    ipc = sock_path,
    scope = scope,
    relpath = note_relpath,
    depth = depth,
  })

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].buflisted = false
  vim.bo[buf].swapfile = false

  local win = open_float(buf, root)
  vim.keymap.set("t", "<Esc>", "<Esc>", { buffer = buf, nowait = true, silent = true })

  session.state = "visible"
  session.root = root
  session.buf = buf
  session.win = win
  session.origin_win = origin_win
  session.sock_path = sock_path
  session.server_pipe = server_pipe
  session.client_pipe = nil
  session.pending_cmds = {}
  session.scope = scope
  session.read_buf = ""
  session.ready = false

  local job_id = vim.api.nvim_buf_call(buf, function()
    return vim.fn.jobstart(argv, {
      term = true,
      cwd = root,
      on_exit = function(id)
        vim.schedule(function()
          if session.job_id == id then
            cleanup_session(false)
          end
        end)
      end,
    })
  end)

  if type(job_id) ~= "number" or job_id <= 0 then
    cleanup_session(false)
    return nil, "could not start mdw-graph"
  end

  session.job_id = job_id
  if vim.api.nvim_buf_is_valid(buf) then
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = "mdw-graph"
  end
  if is_interactive() then
    pcall(vim.cmd, "startinsert")
  end
  return true
end

function M.toggle(opts)
  opts = opts or {}
  sync_state()
  local target_scope = opts.scope or "global"
  if session.state == "visible" and session.win and vim.api.nvim_win_is_valid(session.win) then
    local same_scope = target_scope == (session.scope or "global")
    if same_scope then
      if vim.api.nvim_get_current_win() == session.win then
        hide_window()
        return true
      end
      local root = opts.root and workspace.normalize(opts.root) or M.root(0)
      if root == session.root then
        hide_window()
        return true
      end
    end
  end
  return M.open(opts)
end

function M.open_local(depth, opts)
  if depth ~= nil and (type(depth) ~= "number" or depth < 1 or depth > 5 or depth % 1 ~= 0) then
    return nil, "graph depth must be an integer between 1 and 5"
  end
  return M.open(vim.tbl_extend("force", opts or {}, { scope = "local", depth = depth }))
end

function M.platform_target(uname)
  uname = uname or vim.uv.os_uname()
  local sys = (uname.sysname or ""):lower()
  local arch = (uname.machine or ""):lower()
  if arch == "amd64" then
    arch = "x86_64"
  elseif arch == "arm64" then
    arch = "aarch64"
  end
  if sys == "linux" and (arch == "x86_64" or arch == "aarch64") then
    return arch .. "-linux"
  end
  if sys == "darwin" and (arch == "x86_64" or arch == "aarch64") then
    return arch .. "-darwin"
  end
  return nil, string.format("unsupported platform for prebuilt mdw-graph: %s/%s", sys, arch)
end

local function run_cmd(argv, opts)
  local ok, result = pcall(function()
    return vim.system(argv, vim.tbl_extend("force", { text = true }, opts or {})):wait()
  end)
  if not ok or not result then
    return nil, tostring(result)
  end
  return result, nil
end

local function atomic_install_binary(src_path, dest_path)
  local dir = vim.fs.dirname(dest_path)
  vim.fn.mkdir(dir, "p")
  local staged = string.format("%s.tmp.%d.%d", dest_path, vim.fn.getpid(), vim.uv.hrtime())
  local ok_copy, copy_err = vim.uv.fs_copyfile(src_path, staged)
  if not ok_copy then
    return nil, "could not stage binary: " .. tostring(copy_err)
  end
  local ok_chmod, chmod_err = vim.uv.fs_chmod(staged, 493)
  if not ok_chmod then
    pcall(vim.uv.fs_unlink, staged)
    return nil, "could not set executable permissions: " .. tostring(chmod_err)
  end
  local ok_rename, rename_err = vim.uv.fs_rename(staged, dest_path)
  if not ok_rename then
    pcall(vim.uv.fs_unlink, staged)
    return nil, "could not install binary: " .. tostring(rename_err)
  end
  return dest_path, nil
end

local function verify_sha256(file_path, sums_path, asset_name)
  local handle = io.open(sums_path, "rb")
  if not handle then
    return nil, "could not read SHA256SUMS"
  end
  local text = handle:read("*a")
  handle:close()
  local expected = nil
  for line in (text or ""):gmatch("[^\r\n]+") do
    local hash, name = line:match("^([0-9a-fA-F]+)%s+%*?(.+)$")
    if hash and name then
      name = vim.trim(name):gsub("^%./", "")
      if name == asset_name or vim.fs.basename(name) == asset_name then
        expected = hash:lower()
        break
      end
    end
  end
  if not expected then
    return nil, "SHA256SUMS has no entry for " .. asset_name
  end
  local cmd
  if vim.fn.executable("sha256sum") == 1 then
    cmd = { "sha256sum", file_path }
  elseif vim.fn.executable("shasum") == 1 then
    cmd = { "shasum", "-a", "256", file_path }
  else
    return nil, "neither sha256sum nor shasum is available to verify download"
  end
  local res, err = run_cmd(cmd)
  if not res or res.code ~= 0 then
    return nil, "checksum command failed: " .. vim.trim((res and res.stderr) or err or "")
  end
  local actual = (res.stdout or ""):match("^([0-9a-fA-F]+)")
  if not actual or actual:lower() ~= expected then
    return nil, "SHA256 checksum mismatch for " .. asset_name
  end
  return true, nil
end

local function install_prebuilt(repo, tag, dest_path)
  local target, target_err = M.platform_target()
  if not target then
    return nil, target_err
  end
  if vim.fn.executable("curl") ~= 1 then
    return nil, "curl is required to download prebuilt mdw-graph"
  end
  if vim.fn.executable("tar") ~= 1 then
    return nil, "tar is required to extract prebuilt mdw-graph"
  end
  local base_url
  if type(tag) == "string" and tag ~= "" then
    base_url = string.format("https://github.com/%s/releases/download/%s", repo, tag)
  else
    base_url = string.format("https://github.com/%s/releases/latest/download", repo)
  end
  local asset = string.format("mdw-graph-%s.tar.gz", target)
  local tmpdir = vim.fn.tempname()
  vim.fn.mkdir(tmpdir, "p")
  local function finish(path, err)
    pcall(vim.fn.delete, tmpdir, "rf")
    return path, err
  end
  local tarball = tmpdir .. "/" .. asset
  local sums = tmpdir .. "/SHA256SUMS"
  local extract_dir = tmpdir .. "/extract"
  vim.fn.mkdir(extract_dir, "p")

  local dl_asset, dl_err = run_cmd({ "curl", "-fsSL", "-o", tarball, base_url .. "/" .. asset })
  if not dl_asset or dl_asset.code ~= 0 then
    local msg = vim.trim((dl_asset and dl_asset.stderr) or dl_err or "")
    return finish(nil, "download failed for " .. asset .. (msg ~= "" and (": " .. msg) or ""))
  end
  local dl_sums, sums_err = run_cmd({ "curl", "-fsSL", "-o", sums, base_url .. "/SHA256SUMS" })
  if not dl_sums or dl_sums.code ~= 0 then
    local msg = vim.trim((dl_sums and dl_sums.stderr) or sums_err or "")
    return finish(nil, "download failed for SHA256SUMS" .. (msg ~= "" and (": " .. msg) or ""))
  end
  local verified, verify_err = verify_sha256(tarball, sums, asset)
  if not verified then
    return finish(nil, verify_err)
  end
  local extracted, tar_err = run_cmd({ "tar", "-xzf", tarball, "-C", extract_dir })
  if not extracted or extracted.code ~= 0 then
    local msg = vim.trim((extracted and extracted.stderr) or tar_err or "")
    return finish(nil, "could not extract archive" .. (msg ~= "" and (": " .. msg) or ""))
  end
  local ext = is_windows() and ".exe" or ""
  local bin_name = "mdw-graph" .. ext
  local candidates = vim.fs.find(bin_name, { path = extract_dir, type = "file", limit = 1 })
  local bin_src = candidates[1]
  if not bin_src then
    return finish(nil, "archive did not contain " .. bin_name)
  end
  local installed, inst_err = atomic_install_binary(bin_src, dest_path)
  return finish(installed, inst_err)
end

local function install_from_source(dest_path)
  if vim.fn.executable("cargo") ~= 1 then
    return nil, "cargo was not found on PATH"
  end
  local plugin_root = M.plugin_root()
  if not plugin_root then
    return nil, "could not locate mdw.nvim plugin directory"
  end
  local manifest = plugin_root .. "/graph/Cargo.toml"
  if not vim.uv.fs_stat(manifest) then
    return nil, "graph/Cargo.toml was not found at " .. manifest
  end
  local res, err = run_cmd({ "cargo", "build", "--release", "--manifest-path", manifest })
  if not res or res.code ~= 0 then
    local msg = vim.trim((res and (res.stderr ~= "" and res.stderr or res.stdout)) or err or "")
    return nil, "cargo build failed" .. (msg ~= "" and (": " .. msg) or "")
  end
  local ext = is_windows() and ".exe" or ""
  local built = plugin_root .. "/graph/target/release/mdw-graph" .. ext
  if not vim.uv.fs_stat(built) then
    return nil, "cargo build did not produce " .. built
  end
  return atomic_install_binary(built, dest_path)
end

function M.install(opts, cb)
  opts = opts or {}
  local cfg_install = config.get().graph.install
  local repo = opts.repo or cfg_install.repo or "lmdevv/mdw.nvim"
  local tag = opts.tag ~= nil and opts.tag or cfg_install.tag
  local from_source = opts.source == true
  local silent = opts.silent == true
  local dest = M.managed_binary_path()

  local function notify(msg, level)
    if not silent then
      vim.notify("mdw: " .. msg, level or vim.log.levels.INFO)
    end
  end

  local function complete(ok, value)
    if ok then
      notify("installed mdw-graph to " .. value, vim.log.levels.INFO)
    else
      notify("could not install mdw-graph: " .. tostring(value), vim.log.levels.ERROR)
    end
    if cb then
      cb(ok, value)
    end
    if ok then
      return value, nil
    end
    return nil, value
  end

  if from_source then
    notify("building mdw-graph from source with cargo...", vim.log.levels.INFO)
    local path, err = install_from_source(dest)
    return complete(path ~= nil, path or err)
  end

  notify("downloading prebuilt mdw-graph release...", vim.log.levels.INFO)
  local path, prebuilt_err = install_prebuilt(repo, tag, dest)
  if path then
    return complete(true, path)
  end

  local plugin_root = M.plugin_root()
  local manifest = plugin_root and (plugin_root .. "/graph/Cargo.toml") or nil
  if vim.fn.executable("cargo") == 1 and manifest and vim.uv.fs_stat(manifest) then
    notify("prebuilt download failed (" .. tostring(prebuilt_err) .. "); building from source with cargo...", vim.log.levels.WARN)
    local built_path, src_err = install_from_source(dest)
    if built_path then
      return complete(true, built_path)
    end
    return complete(
      false,
      string.format("download failed (%s); cargo fallback failed (%s)", tostring(prebuilt_err), tostring(src_err))
    )
  end

  return complete(false, prebuilt_err)
end

function M.reset()
  unmap_keys()
  cleanup_session(true)
  pcall(vim.api.nvim_del_augroup_by_name, "mdw_graph")
end

function M.configure()
  unmap_keys()
  local group = vim.api.nvim_create_augroup("mdw_graph", { clear = true })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      sync_state()
      if session.state == "visible" and session.win and vim.api.nvim_win_is_valid(session.win) then
        pcall(vim.api.nvim_win_set_config, session.win, window_config(session.root))
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      cleanup_session(true)
    end,
  })

  local cfg = config.get().graph
  if cfg.enabled ~= true then
    return
  end
  if cfg.maps.open then
    vim.keymap.set("n", cfg.maps.open, function()
      local ok, err = M.toggle()
      if not ok and err then
        vim.notify("mdw: " .. err, vim.log.levels.ERROR)
      end
    end, { silent = true, desc = "Toggle mdw graph" })
    mapped_keys[#mapped_keys + 1] = cfg.maps.open
  end
  if cfg.maps.local_graph then
    vim.keymap.set("n", cfg.maps.local_graph, function()
      local ok, err = M.open_local()
      if not ok and err then
        vim.notify("mdw: " .. err, vim.log.levels.ERROR)
      end
    end, { silent = true, desc = "Open local mdw graph" })
    mapped_keys[#mapped_keys + 1] = cfg.maps.local_graph
  end
end

return M
