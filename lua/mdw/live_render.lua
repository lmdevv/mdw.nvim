local live_http = require("mdw.live_http")

local M = {}

local IMAGE_EXTS = {
  png = true,
  jpg = true,
  jpeg = true,
  gif = true,
  webp = true,
  svg = true,
  avif = true,
  ico = true,
}

local CALLOUT_LABELS = {
  note = "Note",
  abstract = "Abstract",
  summary = "Summary",
  info = "Info",
  todo = "Todo",
  tip = "Tip",
  hint = "Hint",
  important = "Important",
  success = "Success",
  check = "Check",
  done = "Done",
  question = "Question",
  help = "Help",
  faq = "FAQ",
  warning = "Warning",
  caution = "Caution",
  attention = "Attention",
  failure = "Failure",
  fail = "Fail",
  missing = "Missing",
  danger = "Danger",
  error = "Error",
  bug = "Bug",
  example = "Example",
  quote = "Quote",
  cite = "Cite",
}

local function escape_html(text)
  if type(text) ~= "string" then
    return ""
  end
  return (
    text
      :gsub("&", "&amp;")
      :gsub("<", "&lt;")
      :gsub(">", "&gt;")
      :gsub('"', "&quot;")
      :gsub("'", "&#39;")
  )
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_image_path(path)
  if type(path) ~= "string" then
    return false
  end
  local clean = path:gsub("[?#].*$", "")
  local ext = clean:match("%.([^./\\]+)$")
  return ext ~= nil and IMAGE_EXTS[ext:lower()] == true
end

local function slugify(text, counts)
  local slug = text:lower():gsub("[^%w%s%-]", ""):gsub("%s+", "-"):gsub("%-+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" then
    slug = "section"
  end
  local seen = counts[slug] or 0
  counts[slug] = seen + 1
  if seen == 0 then
    return slug
  end
  return slug .. "-" .. tostring(seen + 1)
end

local function extract_block_id(text)
  local before, id = text:match("^(.-)%s+%^([A-Za-z0-9%-]+)%s*$")
  if id then
    return before, id
  end
  id = text:match("^%^([A-Za-z0-9%-]+)%s*$")
  if id then
    return "", id
  end
  return text, nil
end

local function clean_tag(value)
  if type(value) ~= "string" then
    return nil
  end
  local tag = value:gsub("^#+", ""):gsub("[/%-]+$", "")
  if tag == "" or tag:find("//", 1, true) or not tag:match("^[%w_][%w_%-/]*$") then
    return nil
  end
  return tag
end

local function split_target(raw)
  raw = live_http.url_decode(trim(raw or ""))
  local hash = raw:find("#", 1, true)
  if not hash then
    return raw, nil, nil
  end
  local base = raw:sub(1, hash - 1)
  local rest = raw:sub(hash + 1)
  if rest:sub(1, 1) == "^" then
    return base, nil, rest:sub(2)
  end
  return base, rest, nil
end

local function dirname(relpath)
  if type(relpath) ~= "string" or relpath == "" then
    return ""
  end
  local dir = relpath:match("^(.*)/[^/]+$")
  return dir or ""
end

local function join_rel(dir, rel)
  if type(rel) ~= "string" or rel == "" then
    return nil
  end
  local parts = {}
  if rel:sub(1, 1) == "/" then
    rel = rel:sub(2)
  elseif dir and dir ~= "" and dir ~= "." then
    for part in dir:gmatch("[^/]+") do
      parts[#parts + 1] = part
    end
  end
  for part in rel:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then
        return nil
      end
      table.remove(parts)
    elseif part ~= "." and part ~= "" then
      parts[#parts + 1] = part
    end
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, "/")
end

local function find_workspace_asset(root, filename)
  if type(root) ~= "string" or root == "" or not vim or not vim.fs then
    return nil
  end
  local lowered = filename:lower()
  local fallback = nil
  local function walk(dir, prefix)
    local ok, iter = pcall(vim.fs.dir, dir)
    if not ok or type(iter) ~= "function" then
      return nil
    end
    local entries = {}
    for name, typ in iter do
      entries[#entries + 1] = { name = name, typ = typ }
    end
    table.sort(entries, function(a, b)
      return a.name < b.name
    end)
    for _, entry in ipairs(entries) do
      local name, typ = entry.name, entry.typ
      if name:sub(1, 1) ~= "." and name ~= "node_modules" then
        local rel = prefix ~= "" and (prefix .. "/" .. name) or name
        if typ == "directory" then
          local hit = walk(dir .. "/" .. name, rel)
          if hit then
            return hit
          end
        elseif typ == "file" then
          if name == filename then
            return rel
          end
          if not fallback and name:lower() == lowered then
            fallback = rel
          end
        end
      end
    end
    return nil
  end
  return walk(root, "") or fallback
end

local function stat_file(path)
  if not vim or not vim.uv or type(path) ~= "string" then
    return false
  end
  local st = vim.uv.fs_stat(path)
  return st ~= nil and st.type == "file"
end

local function resolve_asset_url(raw_src, ctx, is_embed)
  local src = trim(raw_src or "")
  if src:sub(1, 1) == "<" and src:sub(-1) == ">" then
    src = src:sub(2, -2)
  end
  -- Strip optional title in markdown image destination: path "title"
  local url_part, title = src:match('^(%S+)%s+"(.-)"$')
  if not url_part then
    url_part, title = src:match("^(%S+)%s+'(.-)'$")
  end
  if url_part then
    src = url_part
  end

  local lower = src:lower()
  if lower:match("^https?://") then
    return src, title
  end
  if lower:match("^javascript:") or lower:match("^vbscript:") or lower:match("^data:") then
    return "", title
  end

  local decoded = live_http.url_decode(src)
  local note_dir = dirname(ctx.relpath)

  if is_embed and not decoded:find("/", 1, true) then
    local root = ctx.root
    if type(root) == "string" and root ~= "" then
      local candidates = {}
      if note_dir ~= "" then
        candidates[#candidates + 1] = join_rel(note_dir, decoded)
      end
      candidates[#candidates + 1] = join_rel("", decoded)
      candidates[#candidates + 1] = join_rel("assets", decoded)
      for _, cand in ipairs(candidates) do
        if cand and stat_file(root .. "/" .. cand) then
          return "/asset/" .. live_http.url_encode_path(cand), title
        end
      end
      local found = find_workspace_asset(root, decoded)
      if found then
        return "/asset/" .. live_http.url_encode_path(found), title
      end
    end
    local fallback_rel = join_rel(note_dir, decoded) or decoded
    return "/asset/" .. live_http.url_encode_path(fallback_rel), title
  end

  local rel
  if is_embed and decoded:find("/", 1, true) then
    rel = join_rel("", decoded)
    if rel and ctx.root and not stat_file(ctx.root .. "/" .. rel) and note_dir ~= "" then
      local local_rel = join_rel(note_dir, decoded)
      if local_rel and stat_file(ctx.root .. "/" .. local_rel) then
        rel = local_rel
      end
    end
  else
    rel = join_rel(note_dir, decoded)
  end

  if not rel then
    return "", title
  end
  return "/asset/" .. live_http.url_encode_path(rel), title
end

local function parse_scalar(raw)
  raw = trim(raw or "")
  if raw == "" then
    return nil
  end
  local q = raw:sub(1, 1)
  if (q == '"' or q == "'") and #raw >= 2 and raw:sub(-1) == q then
    local inner = raw:sub(2, -2)
    if q == '"' then
      inner = inner:gsub('\\"', '"'):gsub("\\\\", "\\")
    end
    return inner
  end
  return raw
end

local function parse_flow_list(inner)
  local items = {}
  local buf = {}
  local quote = nil
  local i = 1
  local function flush()
    local text = trim(table.concat(buf))
    buf = {}
    if text ~= "" then
      items[#items + 1] = parse_scalar(text) or text
    end
  end
  while i <= #inner do
    local ch = inner:sub(i, i)
    if quote then
      if ch == "\\" and quote == '"' and i < #inner then
        buf[#buf + 1] = inner:sub(i, i + 1)
        i = i + 2
      elseif ch == quote then
        buf[#buf + 1] = ch
        quote = nil
        i = i + 1
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    elseif ch == '"' or ch == "'" then
      quote = ch
      buf[#buf + 1] = ch
      i = i + 1
    elseif ch == "," then
      flush()
      i = i + 1
    else
      buf[#buf + 1] = ch
      i = i + 1
    end
  end
  flush()
  return items
end

local function parse_frontmatter(lines)
  if not lines[1] or trim(lines[1]) ~= "---" then
    return nil, 1
  end
  local closing = nil
  for i = 2, #lines do
    local t = trim(lines[i])
    if t == "---" or t == "..." then
      closing = i
      break
    end
  end
  if not closing then
    return nil, 1
  end

  local entries = {}
  local current = nil
  local title = nil

  for i = 2, closing - 1 do
    local line = lines[i]
    if trim(line) ~= "" and not line:match("^%s*#") then
      local list_item = line:match("^%s*%-%s+(.*)$")
      local key, val = line:match("^%s*([%w_%-]+)%s*:%s*(.*)$")
      if list_item and not key and current and current.kind == "list" then
        local parsed = parse_scalar(list_item)
        if parsed and parsed ~= "" then
          current.values[#current.values + 1] = parsed
        end
      elseif key then
        val = trim(val)
        local entry
        if val == "" then
          entry = { key = key, kind = "list", values = {} }
        elseif val:sub(1, 1) == "[" and val:sub(-1) == "]" then
          entry = { key = key, kind = "list", values = parse_flow_list(val:sub(2, -2)) }
        else
          local parsed = parse_scalar(val) or val
          entry = { key = key, kind = "scalar", value = parsed }
          if key:lower() == "title" and parsed ~= "" then
            title = parsed
          end
        end
        entries[#entries + 1] = entry
        current = entry
      end
    end
  end

  return {
    start_line = 1,
    end_line = closing,
    entries = entries,
    title = title,
  }, closing + 1
end

local function render_frontmatter(fm)
  if not fm or #fm.entries == 0 then
    return string.format(
      '<section class="frontmatter is-empty" data-line-start="%d" data-line-end="%d"></section>',
      fm.start_line,
      fm.end_line
    )
  end
  local rows = {}
  for _, entry in ipairs(fm.entries) do
    local val_html
    if entry.kind == "list" then
      local pills = {}
      for _, v in ipairs(entry.values) do
        local label = entry.key:lower():match("^tags?$") and ("#" .. v:gsub("^#+", "")) or v
        pills[#pills + 1] = '<span class="fm-pill">' .. escape_html(label) .. "</span>"
      end
      val_html = '<div class="fm-pills">' .. table.concat(pills, "") .. "</div>"
    else
      val_html = '<span class="fm-val">' .. escape_html(entry.value) .. "</span>"
    end
    rows[#rows + 1] = '<div class="fm-row"><dt class="fm-key">'
      .. escape_html(entry.key)
      .. '</dt><dd class="fm-data">'
      .. val_html
      .. "</dd></div>"
  end
  return string.format(
    '<section class="frontmatter" data-line-start="%d" data-line-end="%d"><dl class="fm-grid">%s</dl></section>',
    fm.start_line,
    fm.end_line,
    table.concat(rows, "")
  )
end

local function find_bracket_close(text, open_pos)
  local depth = 0
  local i = open_pos
  local n = #text
  while i <= n do
    local ch = text:sub(i, i)
    if ch == "\\" and i < n then
      i = i + 2
    elseif ch == "`" then
      local ticks = text:match("^`+", i)
      local close = text:find(ticks, i + #ticks, true)
      if close then
        i = close + #ticks
      else
        i = i + #ticks
      end
    elseif ch == "[" then
      depth = depth + 1
      i = i + 1
    elseif ch == "]" then
      depth = depth - 1
      if depth == 0 then
        return i
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return nil
end

local function find_paren_close(text, open_pos)
  local depth = 0
  local i = open_pos
  local n = #text
  while i <= n do
    local ch = text:sub(i, i)
    if ch == "\\" and i < n then
      i = i + 2
    elseif ch == "(" then
      depth = depth + 1
      i = i + 1
    elseif ch == ")" then
      depth = depth - 1
      if depth == 0 then
        return i
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return nil
end

local function is_word_char(ch)
  return ch ~= "" and ch:match("[%w_]") ~= nil
end

local function find_delim_close(text, delim, start_pos, word_boundary)
  local dlen = #delim
  local i = start_pos
  local n = #text
  while i <= n - dlen + 1 do
    local ch = text:sub(i, i)
    if ch == "\\" and i < n then
      i = i + 2
    elseif ch == "`" then
      local ticks = text:match("^`+", i)
      local close = text:find(ticks, i + #ticks, true)
      if close then
        i = close + #ticks
      else
        i = i + #ticks
      end
    elseif text:sub(i, i + dlen - 1) == delim then
      local prev = i > 1 and text:sub(i - 1, i - 1) or ""
      local after = text:sub(i + dlen, i + dlen)
      local ok = not prev:match("%s")
      if ok and word_boundary and is_word_char(after) then
        ok = false
      end
      if ok then
        return i
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return nil
end

local function render_wikilink(raw_inner, is_embed, ctx)
  local pipe = raw_inner:find("|", 1, true)
  local raw_target = raw_inner
  local label = nil
  if pipe then
    raw_target = raw_inner:sub(1, pipe - 1)
    label = raw_inner:sub(pipe + 1)
  end

  if is_embed and is_image_path(raw_target) then
    local src = resolve_asset_url(raw_target, ctx, true)
    local alt = label and trim(label) or raw_target:match("([^/]+)$") or raw_target
    if src == "" then
      return '<span class="mdw-img-missing">' .. escape_html(alt) .. "</span>"
    end
    return string.format(
      '<img class="mdw-img" src="%s" alt="%s" loading="lazy">',
      escape_html(src),
      escape_html(alt)
    )
  end

  local target, heading, block = split_target(raw_target)
  local display = label
  if not display or display == "" then
    if target == "" then
      if block and block ~= "" then
        display = "^" .. block
      elseif heading and heading ~= "" then
        display = "#" .. heading
      else
        display = raw_target
      end
    else
      display = raw_target
    end
  end

  local missing = false
  if type(ctx.resolve_link) == "function" then
    local res = ctx.resolve_link({
      syntax = "wikilink",
      target = target,
      heading = heading,
      block = block,
      label = label,
      embed = is_embed,
    })
    if type(res) == "table" then
      if res.kind == "missing-note" or res.kind == "missing-location" or res.resolved == false then
        missing = true
      end
    end
  end

  local classes = { "mdw-wikilink" }
  if is_embed then
    classes[#classes + 1] = "mdw-embed"
  end
  if missing then
    classes[#classes + 1] = "is-missing"
  end

  local attrs = {
    'href="#"',
    'class="' .. table.concat(classes, " ") .. '"',
    'data-link-syntax="wikilink"',
    'data-link-target="' .. escape_html(target) .. '"',
  }
  if heading and heading ~= "" then
    attrs[#attrs + 1] = 'data-link-heading="' .. escape_html(heading) .. '"'
  end
  if block and block ~= "" then
    attrs[#attrs + 1] = 'data-link-block="' .. escape_html(block) .. '"'
  end
  return "<a " .. table.concat(attrs, " ") .. ">" .. escape_html(display) .. "</a>"
end

local function render_inline(text, ctx, in_link)
  if not text or text == "" then
    return ""
  end
  local out = {}
  local i = 1
  local n = #text

  while i <= n do
    local ch = text:sub(i, i)
    local pair = text:sub(i, i + 1)
    local tri = text:sub(i, i + 2)

    -- Backslash escape for ASCII punctuation
    if ch == "\\" and i < n and text:sub(i + 1, i + 1):match("[%p]") then
      out[#out + 1] = escape_html(text:sub(i + 1, i + 1))
      i = i + 2

    -- Inline code span
    elseif ch == "`" then
      local ticks = text:match("^`+", i)
      local tlen = #ticks
      local search = i + tlen
      local closer = nil
      while search <= n do
        local pos = text:find(ticks, search, true)
        if not pos then
          break
        end
        local before_tick = pos > 1 and text:sub(pos - 1, pos - 1) or ""
        local after_tick = text:sub(pos + tlen, pos + tlen)
        if before_tick ~= "`" and after_tick ~= "`" then
          closer = pos
          break
        end
        search = pos + 1
      end
      if closer then
        local code = text:sub(i + tlen, closer - 1)
        if #code >= 2 and code:sub(1, 1) == " " and code:sub(-1) == " " and code:find("[^ ]") then
          code = code:sub(2, -2)
        end
        out[#out + 1] = "<code>" .. escape_html(code) .. "</code>"
        i = closer + tlen
      else
        out[#out + 1] = escape_html(ticks)
        i = i + tlen
      end

    -- Obsidian embed ![[...]]
    elseif tri == "![[" then
      local close = text:find("]]", i + 3, true)
      if close then
        out[#out + 1] = render_wikilink(text:sub(i + 3, close - 1), true, ctx)
        i = close + 2
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Wikilink [[...]]
    elseif pair == "[[" and not in_link then
      local close = text:find("]]", i + 2, true)
      if close then
        out[#out + 1] = render_wikilink(text:sub(i + 2, close - 1), false, ctx)
        i = close + 2
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Markdown image ![alt](dest)
    elseif pair == "![" then
      local close_b = find_bracket_close(text, i + 1)
      if close_b and text:sub(close_b + 1, close_b + 1) == "(" then
        local close_p = find_paren_close(text, close_b + 1)
        if close_p then
          local alt = text:sub(i + 2, close_b - 1)
          local dest = text:sub(close_b + 2, close_p - 1)
          local src, title = resolve_asset_url(dest, ctx, false)
          if src == "" then
            out[#out + 1] = '<span class="mdw-img-missing">' .. escape_html(alt) .. "</span>"
          else
            local title_attr = title and (' title="' .. escape_html(title) .. '"') or ""
            out[#out + 1] = string.format(
              '<img class="mdw-img" src="%s" alt="%s"%s loading="lazy">',
              escape_html(src),
              escape_html(alt),
              title_attr
            )
          end
          i = close_p + 1
        else
          out[#out + 1] = escape_html(ch)
          i = i + 1
        end
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Markdown link [label](dest)
    elseif ch == "[" and not in_link then
      local close_b = find_bracket_close(text, i)
      if close_b and text:sub(close_b + 1, close_b + 1) == "(" then
        local close_p = find_paren_close(text, close_b + 1)
        if close_p then
          local label = text:sub(i + 1, close_b - 1)
          local dest = trim(text:sub(close_b + 2, close_p - 1))
          if dest:sub(1, 1) == "<" and dest:sub(-1) == ">" then
            dest = dest:sub(2, -2)
          end
          local dest_url, dest_title = dest:match('^(%S+)%s+"(.-)"$')
          if not dest_url then
            dest_url, dest_title = dest:match("^(%S+)%s+'(.-)'$")
          end
          if dest_url then
            dest = dest_url
          end
          local rendered_label = render_inline(label, ctx, true)
          local lower = dest:lower()
          local title_attr = dest_title and (' title="' .. escape_html(dest_title) .. '"') or ""
          if lower:match("^https?://") or lower:match("^mailto:") then
            out[#out + 1] = string.format(
              '<a href="%s" target="_blank" rel="noopener noreferrer"%s>%s</a>',
              escape_html(dest),
              title_attr,
              rendered_label
            )
          elseif lower:match("^javascript:") or lower:match("^vbscript:") or lower:match("^data:") then
            out[#out + 1] = rendered_label
          else
            local target, heading, block = split_target(dest)
            local attrs = {
              'href="#"',
              'class="mdw-link"',
              'data-link-syntax="markdown"',
              'data-link-target="' .. escape_html(target) .. '"',
            }
            if heading and heading ~= "" then
              attrs[#attrs + 1] = 'data-link-heading="' .. escape_html(heading) .. '"'
            end
            if block and block ~= "" then
              attrs[#attrs + 1] = 'data-link-block="' .. escape_html(block) .. '"'
            end
            if dest_title then
              attrs[#attrs + 1] = 'title="' .. escape_html(dest_title) .. '"'
            end
            out[#out + 1] = "<a " .. table.concat(attrs, " ") .. ">" .. rendered_label .. "</a>"
          end
          i = close_p + 1
        else
          out[#out + 1] = escape_html(ch)
          i = i + 1
        end
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Autolink <https://...> or <mailto:...>
    elseif ch == "<" and not in_link then
      local close = text:find(">", i + 1, true)
      local inner = close and text:sub(i + 1, close - 1) or ""
      if close and (inner:match("^https?://[^%s<>]+$") or inner:match("^mailto:[^%s<>]+$")) then
        out[#out + 1] = string.format(
          '<a href="%s" target="_blank" rel="noopener noreferrer">%s</a>',
          escape_html(inner),
          escape_html(inner)
        )
        i = close + 1
      elseif close and inner:match("^[%w.+_%-]+@[%w.%-]+%.[%a]+$") then
        out[#out + 1] = string.format(
          '<a href="mailto:%s" target="_blank" rel="noopener noreferrer">%s</a>',
          escape_html(inner),
          escape_html(inner)
        )
        i = close + 1
      else
        out[#out + 1] = "&lt;"
        i = i + 1
      end

    -- Bare URL
    elseif
      not in_link
      and (text:sub(i, i + 6) == "http://" or text:sub(i, i + 7) == "https://")
      and (i == 1 or text:sub(i - 1, i - 1):match("[%s%(%[]"))
    then
      local url = text:match("^(https?://[^%s<>]+)", i)
      if url then
        url = url:gsub("[%)%].,;!?]+$", "")
        out[#out + 1] = string.format(
          '<a href="%s" target="_blank" rel="noopener noreferrer">%s</a>',
          escape_html(url),
          escape_html(url)
        )
        i = i + #url
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Bold + Italic ***...***
    elseif tri == "***" and not text:sub(i + 3, i + 3):match("%s") then
      local close = find_delim_close(text, "***", i + 3, false)
      if close and close > i + 3 then
        out[#out + 1] = "<strong><em>" .. render_inline(text:sub(i + 3, close - 1), ctx, in_link) .. "</em></strong>"
        i = close + 3
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Bold **...** or __...__
    elseif (pair == "**" or pair == "__") and not text:sub(i + 2, i + 2):match("%s") then
      local prev = i > 1 and text:sub(i - 1, i - 1) or ""
      local word_bound = pair == "__"
      local close = (not word_bound or not is_word_char(prev))
          and find_delim_close(text, pair, i + 2, word_bound)
        or nil
      if close and close > i + 2 then
        out[#out + 1] = "<strong>" .. render_inline(text:sub(i + 2, close - 1), ctx, in_link) .. "</strong>"
        i = close + 2
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Strikethrough ~~...~~
    elseif pair == "~~" and not text:sub(i + 2, i + 2):match("%s") then
      local close = find_delim_close(text, "~~", i + 2, false)
      if close and close > i + 2 then
        out[#out + 1] = "<del>" .. render_inline(text:sub(i + 2, close - 1), ctx, in_link) .. "</del>"
        i = close + 2
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Highlight ==...==
    elseif pair == "==" and not text:sub(i + 2, i + 2):match("%s") then
      local close = find_delim_close(text, "==", i + 2, false)
      if close and close > i + 2 then
        out[#out + 1] = "<mark>" .. render_inline(text:sub(i + 2, close - 1), ctx, in_link) .. "</mark>"
        i = close + 2
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Italic *...* or _..._
    elseif (ch == "*" or ch == "_") and text:sub(i + 1, i + 1) ~= ch and not text:sub(i + 1, i + 1):match("%s") then
      local prev = i > 1 and text:sub(i - 1, i - 1) or ""
      local word_bound = ch == "_"
      local close = (not word_bound or not is_word_char(prev))
          and find_delim_close(text, ch, i + 1, word_bound)
        or nil
      if close and close > i + 1 then
        out[#out + 1] = "<em>" .. render_inline(text:sub(i + 1, close - 1), ctx, in_link) .. "</em>"
        i = close + 1
      else
        out[#out + 1] = escape_html(ch)
        i = i + 1
      end

    -- Inline #tag
    elseif ch == "#" and not in_link then
      local prev = i > 1 and text:sub(i - 1, i - 1) or ""
      if prev ~= "#" and not prev:match("[%w_]") then
        local raw_tag = text:match("^([%w_][%w_%-/]*)", i + 1)
        local tag = raw_tag and clean_tag(raw_tag) or nil
        if tag then
          out[#out + 1] = '<span class="mdw-tag">#' .. escape_html(tag) .. "</span>"
          i = i + 1 + #raw_tag
        else
          out[#out + 1] = "#"
          i = i + 1
        end
      else
        out[#out + 1] = "#"
        i = i + 1
      end

    else
      out[#out + 1] = escape_html(ch)
      i = i + 1
    end
  end

  return table.concat(out)
end

local function fence_open(line)
  local indent, marker, rest = line:match("^(%s*)(`+)(.*)$")
  if not marker then
    indent, marker, rest = line:match("^(%s*)(~+)(.*)$")
  end
  if not marker or #indent >= 4 or #marker < 3 then
    return nil
  end
  if marker:sub(1, 1) == "`" and rest:find("`", 1, true) then
    return nil
  end
  local lang = trim(rest):match("^(%S+)") or ""
  return { char = marker:sub(1, 1), len = #marker, lang = lang }
end

local function fence_closes(line, fence)
  local indent = line:match("^(%s*)") or ""
  if #indent >= 4 then
    return false
  end
  local marker = line:sub(#indent + 1):match("^(" .. fence.char .. "+)%s*$")
  return marker ~= nil and #marker >= fence.len
end

local function match_heading(line)
  local indent, hashes, rest = line:match("^(%s*)(#+)[%s]+(.-)%s*$")
  if not indent or #indent >= 4 or not hashes or #hashes < 1 or #hashes > 6 then
    return nil
  end
  local cleaned, bid = extract_block_id(rest)
  cleaned = trim(cleaned:gsub("%s+#+$", ""))
  if cleaned == "" then
    return nil
  end
  return #hashes, cleaned, bid
end

local function is_hr(line)
  local indent, rest = line:match("^(%s*)(.-)%s*$")
  if not indent or #indent >= 4 then
    return false
  end
  local compact = rest:gsub("%s+", "")
  if #compact < 3 then
    return false
  end
  return compact:match("^%-+$") ~= nil or compact:match("^%*+$") ~= nil or compact:match("^_+$") ~= nil
end

local function split_table_row(line)
  local s = trim(line)
  if s:sub(1, 1) == "|" then
    s = s:sub(2)
  end
  if s:sub(-1) == "|" and s:sub(-2, -2) ~= "\\" then
    s = s:sub(1, -2)
  end
  local cells = {}
  local buf = {}
  local i = 1
  local n = #s
  while i <= n do
    local ch = s:sub(i, i)
    if ch == "\\" and i < n and s:sub(i + 1, i + 1) == "|" then
      buf[#buf + 1] = "|"
      i = i + 2
    elseif ch == "`" then
      local ticks = s:match("^`+", i)
      local close = s:find(ticks, i + #ticks, true)
      if close then
        buf[#buf + 1] = s:sub(i, close + #ticks - 1)
        i = close + #ticks
      else
        buf[#buf + 1] = ch
        i = i + 1
      end
    elseif ch == "|" then
      cells[#cells + 1] = trim(table.concat(buf))
      buf = {}
      i = i + 1
    else
      buf[#buf + 1] = ch
      i = i + 1
    end
  end
  cells[#cells + 1] = trim(table.concat(buf))
  return cells
end

local function parse_table_sep(line)
  if not line or not line:find("-", 1, true) then
    return nil
  end
  local trimmed = trim(line)
  if not trimmed:find("|", 1, true) then
    return nil
  end
  local cells = split_table_row(trimmed)
  if #cells == 0 then
    return nil
  end
  local aligns = {}
  for _, cell in ipairs(cells) do
    local left, dashes, right = cell:match("^(:?)(%-+)(:?)$")
    if not dashes then
      return nil
    end
    if left == ":" and right == ":" then
      aligns[#aligns + 1] = "center"
    elseif right == ":" then
      aligns[#aligns + 1] = "right"
    elseif left == ":" then
      aligns[#aligns + 1] = "left"
    else
      aligns[#aligns + 1] = ""
    end
  end
  return aligns
end

local function is_table_start(items, idx)
  local first = items[idx]
  local second = items[idx + 1]
  if not first or not second then
    return nil
  end
  if not first.text:find("|", 1, true) then
    return nil
  end
  local aligns = parse_table_sep(second.text)
  if not aligns then
    return nil
  end
  local headers = split_table_row(first.text)
  if #headers ~= #aligns then
    return nil
  end
  return headers, aligns
end

local function indent_width(ws)
  local w = 0
  for i = 1, #ws do
    w = w + (ws:sub(i, i) == "\t" and 2 or 1)
  end
  return w
end

local function match_list_item(line)
  local ws, marker, rest = line:match("^(%s*)([-*+])%s+(.*)$")
  if marker then
    return {
      indent = indent_width(ws),
      kind = "ul",
      text = rest,
    }
  end
  local ows, num, punct, orest = line:match("^(%s*)(%d+)([%.%)])%s+(.*)$")
  if num and punct then
    return {
      indent = indent_width(ows),
      kind = "ol",
      start = tonumber(num) or 1,
      text = orest,
    }
  end
  return nil
end

local function is_blockquote_line(line)
  return line:match("^%s*>") ~= nil
end

local function strip_blockquote(line)
  local rest = line:match("^%s*>%s?(.*)$")
  return rest or ""
end

local function is_block_starter(items, idx)
  local text = items[idx].text
  if trim(text) == "" then
    return true
  end
  if fence_open(text) then
    return true
  end
  if match_heading(text) then
    return true
  end
  if is_hr(text) then
    return true
  end
  if is_blockquote_line(text) then
    return true
  end
  if match_list_item(text) then
    return true
  end
  if is_table_start(items, idx) then
    return true
  end
  return false
end

local render_blocks

local function strip_indent_cols(line, cols)
  local stripped = 0
  local i = 1
  local n = #line
  while i <= n and stripped < cols do
    local ch = line:sub(i, i)
    if ch == " " then
      stripped = stripped + 1
      i = i + 1
    elseif ch == "\t" then
      stripped = stripped + 2
      i = i + 1
    else
      break
    end
  end
  return line:sub(i)
end

local function list_fence_open(line)
  local trimmed = trim(line)
  local marker, rest = trimmed:match("^(`+)(.*)$")
  if not marker then
    marker, rest = trimmed:match("^(~+)(.*)$")
  end
  if not marker or #marker < 3 then
    return nil
  end
  if marker:sub(1, 1) == "`" and rest:find("`", 1, true) then
    return nil
  end
  return { char = marker:sub(1, 1), len = #marker }
end

local function list_fence_closes(line, fence)
  local trimmed = trim(line)
  local marker = trimmed:match("^(" .. fence.char .. "+)$")
  return marker ~= nil and #marker >= fence.len
end

local function render_list_nodes(nodes, ctx)
  if #nodes == 0 then
    return ""
  end
  local parts = {}
  local i = 1
  while i <= #nodes do
    local kind = nodes[i].kind
    local group_start = nodes[i].start_line
    local group_end = nodes[i].end_line
    local start_num = nodes[i].start
    local group_items = {}

    while i <= #nodes and nodes[i].kind == kind do
      local node = nodes[i]
      if node.end_line > group_end then
        group_end = node.end_line
      end
      local head_text = table.concat(node.lines, "\n")
      local cleaned, bid = extract_block_id(head_text)
      local box, task_rest = cleaned:match("^%[([ xX])%]%s+(.*)$")
      if not box then
        box = cleaned:match("^%[([ xX])%]$")
        task_rest = ""
      end

      local li_attrs = {}
      if bid then
        li_attrs[#li_attrs + 1] = 'id="block-' .. escape_html(bid) .. '"'
      end
      local prefix = ""
      if box then
        local checked = box:lower() == "x"
        li_attrs[#li_attrs + 1] = checked and 'class="task-item is-checked"' or 'class="task-item"'
        prefix = checked and '<input type="checkbox" disabled checked> '
          or '<input type="checkbox" disabled> '
        cleaned = task_rest
      end
      li_attrs[#li_attrs + 1] = string.format('data-line-start="%d"', node.start_line)
      li_attrs[#li_attrs + 1] = string.format('data-line-end="%d"', node.end_line)

      local inner_html = prefix .. render_inline(cleaned, ctx, false)
      if node.blocks and #node.blocks > 0 then
        local extra = render_blocks(node.blocks, ctx)
        if extra ~= "" then
          inner_html = inner_html .. "\n" .. extra
        end
      end
      if #node.children > 0 then
        inner_html = inner_html .. "\n" .. render_list_nodes(node.children, ctx)
      end
      group_items[#group_items + 1] = "<li " .. table.concat(li_attrs, " ") .. ">" .. inner_html .. "</li>"
      i = i + 1
    end

    local attrs = {
      string.format('data-line-start="%d"', group_start),
      string.format('data-line-end="%d"', group_end),
    }
    if kind == "ol" and start_num and start_num ~= 1 then
      attrs[#attrs + 1] = string.format('start="%d"', start_num)
    end
    parts[#parts + 1] = string.format("<%s %s>\n%s\n</%s>", kind, table.concat(attrs, " "), table.concat(group_items, "\n"), kind)
  end
  return table.concat(parts, "\n")
end

local function parse_list(items, idx)
  local roots = {}
  local stack = {}
  local n = #items
  local active_fence = nil
  local fence_indent = 0

  local function update_end(node, line_no)
    if line_no > node.end_line then
      node.end_line = line_no
    end
  end

  while idx <= n do
    local entry = items[idx]
    local text = entry.text

    if active_fence and #stack > 0 then
      local top = stack[#stack]
      top.blocks[#top.blocks + 1] = {
        line = entry.line,
        text = strip_indent_cols(text, fence_indent),
      }
      for _, anc in ipairs(stack) do
        update_end(anc, entry.line)
      end
      if list_fence_closes(text, active_fence) then
        active_fence = nil
        fence_indent = 0
      end
      idx = idx + 1
    elseif trim(text) == "" then
      local look = idx + 1
      while look <= n and trim(items[look].text) == "" do
        look = look + 1
      end
      if look <= n then
        local next_text = items[look].text
        local next_indent = indent_width(next_text:match("^(%s*)") or "")
        if match_list_item(next_text) then
          idx = look
        elseif #stack > 0 and next_indent > stack[#stack].indent and list_fence_open(next_text) then
          idx = look
        else
          break
        end
      else
        break
      end
    else
      local line_indent = indent_width(text:match("^(%s*)") or "")
      local opened_fence = #stack > 0 and line_indent > stack[#stack].indent and list_fence_open(text) or nil
      if opened_fence then
        local top = stack[#stack]
        active_fence = opened_fence
        fence_indent = line_indent
        top.blocks[#top.blocks + 1] = {
          line = entry.line,
          text = strip_indent_cols(text, fence_indent),
        }
        for _, anc in ipairs(stack) do
          update_end(anc, entry.line)
        end
        idx = idx + 1
      else
        local m = match_list_item(text)
        if m then
          local node = {
            indent = m.indent,
            kind = m.kind,
            start = m.start,
            start_line = entry.line,
            end_line = entry.line,
            lines = { m.text },
            blocks = {},
            children = {},
          }
          while #stack > 0 and m.indent <= stack[#stack].indent do
            table.remove(stack)
          end
          if #stack == 0 then
            roots[#roots + 1] = node
          else
            local parent = stack[#stack]
            parent.children[#parent.children + 1] = node
            for _, anc in ipairs(stack) do
              update_end(anc, entry.line)
            end
          end
          stack[#stack + 1] = node
          idx = idx + 1
        elseif #stack > 0 and line_indent > stack[#stack].indent then
          local top = stack[#stack]
          if #top.blocks > 0 then
            top.blocks[#top.blocks + 1] = {
              line = entry.line,
              text = strip_indent_cols(text, top.indent + 2),
            }
          else
            top.lines[#top.lines + 1] = trim(text)
          end
          for _, anc in ipairs(stack) do
            update_end(anc, entry.line)
          end
          idx = idx + 1
        else
          break
        end
      end
    end
  end

  return roots, idx
end

render_blocks = function(items, ctx)
  local out = {}
  local i = 1
  local n = #items

  while i <= n do
    local entry = items[i]
    local line = entry.text
    local lnum = entry.line

    -- Blank line
    if trim(line) == "" then
      i = i + 1

    -- Fenced code block
    elseif fence_open(line) then
      local fence = fence_open(line)
      local start_line = lnum
      local code_lines = {}
      i = i + 1
      local end_line = start_line
      while i <= n do
        end_line = items[i].line
        if fence_closes(items[i].text, fence) then
          i = i + 1
          break
        end
        code_lines[#code_lines + 1] = items[i].text
        i = i + 1
      end
      local lang = fence.lang or ""
      local header = lang ~= "" and ('<div class="code-header"><span class="code-lang">' .. escape_html(lang) .. "</span></div>")
        or ""
      local code_class = lang ~= "" and (' class="language-' .. escape_html(lang) .. '"') or ""
      out[#out + 1] = string.format(
        '<div class="code-block" data-lang="%s" data-line-start="%d" data-line-end="%d">%s<pre><code%s>%s</code></pre></div>',
        escape_html(lang),
        start_line,
        end_line,
        header,
        code_class,
        escape_html(table.concat(code_lines, "\n"))
      )

    -- ATX heading
    elseif match_heading(line) then
      local level, htext, bid = match_heading(line)
      local id = slugify(htext, ctx.slug_counts)
      if not ctx.first_heading then
        ctx.first_heading = htext
      end
      ctx.headings[#ctx.headings + 1] = {
        level = level,
        text = htext,
        id = id,
        line = lnum,
      }
      local block_anchor = bid and ('<span id="block-' .. escape_html(bid) .. '"></span>') or ""
      out[#out + 1] = string.format(
        '<h%d id="%s" data-line-start="%d" data-line-end="%d">%s%s</h%d>',
        level,
        escape_html(id),
        lnum,
        lnum,
        block_anchor,
        render_inline(htext, ctx, false),
        level
      )
      i = i + 1

    -- Horizontal rule
    elseif is_hr(line) then
      out[#out + 1] = string.format('<hr data-line-start="%d" data-line-end="%d">', lnum, lnum)
      i = i + 1

    -- Blockquote / Obsidian callout
    elseif is_blockquote_line(line) then
      local start_line = lnum
      local inner = {}
      local end_line = lnum
      while i <= n and is_blockquote_line(items[i].text) do
        end_line = items[i].line
        inner[#inner + 1] = {
          line = items[i].line,
          text = strip_blockquote(items[i].text),
        }
        i = i + 1
      end

      local ctype, fold, ctitle = inner[1].text:match("^%[!([%w_%-]+)%]([+-]?)%s*(.*)$")
      if ctype then
        local kind = ctype:lower()
        local label = trim(ctitle or "")
        if label == "" then
          label = CALLOUT_LABELS[kind] or (kind:sub(1, 1):upper() .. kind:sub(2))
        end
        local body_items = {}
        for j = 2, #inner do
          body_items[#body_items + 1] = inner[j]
        end
        local body_html = #body_items > 0 and render_blocks(body_items, ctx) or ""
        local fold_attr = fold ~= "" and (' data-fold="' .. escape_html(fold) .. '"') or ""
        out[#out + 1] = string.format(
          '<div class="callout callout-%s" data-callout="%s"%s data-line-start="%d" data-line-end="%d"><div class="callout-title">%s</div><div class="callout-body">%s</div></div>',
          escape_html(kind),
          escape_html(kind),
          fold_attr,
          start_line,
          end_line,
          render_inline(label, ctx, false),
          body_html
        )
      else
        local inner_html = render_blocks(inner, ctx)
        out[#out + 1] = string.format(
          '<blockquote data-line-start="%d" data-line-end="%d">%s</blockquote>',
          start_line,
          end_line,
          inner_html
        )
      end

    -- GFM table
    elseif is_table_start(items, i) then
      local headers, aligns = is_table_start(items, i)
      local start_line = lnum
      local header_line = lnum
      local end_line = items[i + 1].line
      local body_rows = {}
      i = i + 2
      while i <= n and trim(items[i].text) ~= "" and items[i].text:find("|", 1, true) do
        if match_heading(items[i].text) or fence_open(items[i].text) then
          break
        end
        body_rows[#body_rows + 1] = {
          line = items[i].line,
          cells = split_table_row(items[i].text),
        }
        end_line = items[i].line
        i = i + 1
      end

      local ths = {}
      for c, h in ipairs(headers) do
        local style = aligns[c] ~= "" and (' style="text-align:' .. aligns[c] .. '"') or ""
        ths[#ths + 1] = "<th" .. style .. ">" .. render_inline(h, ctx, false) .. "</th>"
      end
      local trs = {}
      for _, row in ipairs(body_rows) do
        local tds = {}
        for c = 1, #headers do
          local style = aligns[c] ~= "" and (' style="text-align:' .. aligns[c] .. '"') or ""
          tds[#tds + 1] = "<td" .. style .. ">" .. render_inline(row.cells[c] or "", ctx, false) .. "</td>"
        end
        trs[#trs + 1] = string.format(
          '<tr data-line-start="%d" data-line-end="%d">%s</tr>',
          row.line,
          row.line,
          table.concat(tds, "")
        )
      end
      out[#out + 1] = string.format(
        '<div class="table-wrap" data-line-start="%d" data-line-end="%d"><table><thead><tr data-line-start="%d" data-line-end="%d">%s</tr></thead><tbody>%s</tbody></table></div>',
        start_line,
        end_line,
        header_line,
        header_line,
        table.concat(ths, ""),
        table.concat(trs, "\n")
      )

    -- Lists
    elseif match_list_item(line) then
      local roots, next_i = parse_list(items, i)
      out[#out + 1] = render_list_nodes(roots, ctx)
      i = next_i

    -- Paragraph
    else
      local start_line = lnum
      local end_line = lnum
      local plines = {}
      while i <= n do
        if i > 1 and #plines > 0 and is_block_starter(items, i) then
          break
        end
        plines[#plines + 1] = items[i].text
        end_line = items[i].line
        i = i + 1
      end
      local last = plines[#plines]
      local cleaned_last, bid = extract_block_id(last)
      plines[#plines] = cleaned_last

      local rendered_lines = {}
      for idx, pl in ipairs(plines) do
        local hard_break = false
        local text_line = pl
        if idx < #plines then
          if text_line:sub(-2) == "  " then
            hard_break = true
            text_line = text_line:gsub("%s+$", "")
          elseif text_line:sub(-1) == "\\" then
            hard_break = true
            text_line = text_line:sub(1, -2)
          end
        end
        rendered_lines[#rendered_lines + 1] = render_inline(text_line, ctx, false) .. (hard_break and "<br>" or "")
      end

      local id_attr = bid and (' id="block-' .. escape_html(bid) .. '"') or ""
      out[#out + 1] = string.format(
        '<p%s data-line-start="%d" data-line-end="%d">%s</p>',
        id_attr,
        start_line,
        end_line,
        table.concat(rendered_lines, "\n")
      )
    end
  end

  return table.concat(out, "\n")
end

local function stem_from_relpath(relpath)
  if type(relpath) ~= "string" or relpath == "" then
    return nil
  end
  local base = relpath:match("([^/]+)$") or relpath
  return (base:gsub("%.[^.]+$", ""))
end

function M.render(input)
  input = input or {}
  local lines = input.lines or {}
  local ctx = {
    relpath = input.relpath,
    root = input.root,
    resolve_link = input.resolve_link,
    slug_counts = {},
    headings = {},
    first_heading = nil,
  }

  local parts = {}
  local fm, body_start = parse_frontmatter(lines)
  if fm then
    parts[#parts + 1] = render_frontmatter(fm)
  end

  local body_items = {}
  for idx = body_start, #lines do
    body_items[#body_items + 1] = {
      line = idx,
      text = lines[idx] or "",
    }
  end

  local body_html = render_blocks(body_items, ctx)
  if body_html ~= "" then
    parts[#parts + 1] = body_html
  end

  local title = (fm and fm.title)
    or ctx.first_heading
    or input.title
    or stem_from_relpath(input.relpath)
    or "Untitled"

  return {
    html = table.concat(parts, "\n"),
    title = title,
    headings = ctx.headings,
    line_count = #lines,
  }
end

return M
