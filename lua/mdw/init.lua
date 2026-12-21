local compat = require("mdw.compat")
local config = require("mdw.config")
local index = require("mdw.index")
local pick = require("mdw.pick")
local workspace = require("mdw.workspace")

local M = {}

local COMMANDS = {
  "health",
  "search",
  "index",
  "follow",
  "sidebar",
  "outline",
  "backlinks",
  "outgoing",
  "qf",
  "trouble",
  "rename",
  "move",
  "new",
  "daily",
  "dailies",
  "property",
  "aliases",
  "tags",
  "obsidian",
  "preview",
  "format",
  "lint",
  "image",
  "list",
  "graph",
}

local USAGE = table.concat({
  "Usage:",
  "  :mdw (preview the current note in an Obsidian vault)",
  "  :mdw health",
  "  :mdw search [query]",
  "  :mdw index",
  "  :mdw follow",
  "  :mdw sidebar",
  "  :mdw outline | backlinks | outgoing",
  "  :mdw qf [outline|backlinks|outgoing]",
  "  :mdw rename {path}",
  "  :mdw new {path} [template=name] [backend=local|obsidian]",
  "  :mdw daily [today|yesterday|tomorrow|prev|next|YYYY-MM-DD]",
  "  :mdw dailies [query]",
  "  :mdw property {key} {value}",
  "  :mdw aliases {names}",
  "  :mdw tags {names}",
  "  :mdw obsidian",
  "  :mdw preview [obsidian|browser|live [stop|toggle|url]]",
  "  :mdw format",
  "  :mdw lint",
  "  :mdw image",
  "  :mdw list continue | nest | unnest | check",
  "  :mdw graph [local [depth]|close|install [--source]]",
}, "\n")

local function map_follow(bufnr)
  if config.get().navigation.gd ~= true then
    return
  end
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].filetype == "mdw-sidebar" then
    return
  end
  if not workspace.is_note_name(vim.api.nvim_buf_get_name(bufnr)) then
    return
  end
  vim.keymap.set("n", "gd", function()
    if require("mdw.nav").follow(bufnr) then
      return
    end
    local clients = vim.lsp.get_clients({ bufnr = bufnr })
    if #clients > 0 then
      vim.lsp.buf.definition()
    end
  end, { buffer = bufnr, desc = "Follow mdw link or LSP definition" })
end

local function on_buffer(event)
  local mode = (event.event == "TextChanged" or event.event == "TextChangedI" or event.event == "BufWritePost")
      and "buffer"
    or "auto"
  index.sync_buffer(event.buf, mode)
  map_follow(event.buf)
  require("mdw.lists").map(event.buf)
  require("mdw.lsp").attach(event.buf)
  require("mdw.sidebar").on_note(event.buf)
end

local function on_write(event)
  local format = require("mdw.format")
  local cfg = config.get().format
  if cfg.enabled ~= true then
    return
  end
  if event.event == "BufWritePre" and cfg.format_on_save then
    local ok, err = format.format(event.buf)
    if not ok then
      vim.notify("mdw: " .. (err or "format failed"), vim.log.levels.ERROR)
    end
  elseif event.event == "BufWritePost" and cfg.lint and format.available() then
    local ok, err = format.lint(event.buf)
    if not ok then
      vim.notify("mdw: " .. (err or "lint failed"), vim.log.levels.ERROR)
    end
  end
end

local LIST_ACTIONS = { "continue", "nest", "unnest", "check" }
local GRAPH_ACTIONS = { "local", "close", "install" }

local function complete(arglead, cmdline)
  local before = cmdline:sub(1, #cmdline - #arglead)
  if before:match("^%s*[Mm]dw%s+preview%s+live%s+$") then
    local matches = {}
    for _, name in ipairs({ "stop", "toggle", "url" }) do
      if vim.startswith(name, arglead) then
        matches[#matches + 1] = name
      end
    end
    return matches
  end
  if before:match("^%s*[Mm]dw%s+preview%s+$") then
    local matches = {}
    for _, name in ipairs({ "obsidian", "browser", "live", "stop" }) do
      if vim.startswith(name, arglead) then
        matches[#matches + 1] = name
      end
    end
    return matches
  end
  if before:match("^%s*[Mm]dw%s+list%s+$") then
    local matches = {}
    for _, name in ipairs(LIST_ACTIONS) do
      if vim.startswith(name, arglead) then
        matches[#matches + 1] = name
      end
    end
    return matches
  end
  if before:match("^%s*[Mm]dw%s+graph%s+$") then
    local matches = {}
    for _, name in ipairs(GRAPH_ACTIONS) do
      if vim.startswith(name, arglead) then
        matches[#matches + 1] = name
      end
    end
    return matches
  end
  if before:match("^%s*[Mm]dw%s+%S") then
    return {}
  end
  local matches = {}
  for _, name in ipairs(COMMANDS) do
    if vim.startswith(name, arglead) then
      matches[#matches + 1] = name
    end
  end
  return matches
end

local function current_note()
  return require("mdw.relations").current_relpath(0)
end

local function show_list(view, use_trouble)
  local root, relpath = current_note()
  if not root or not relpath then
    vim.notify("mdw: open a note first", vim.log.levels.ERROR)
    return
  end
  require("mdw.relations").quickfix(root, view, relpath)
  if use_trouble then
    local ok, trouble = pcall(require, "trouble")
    if ok and type(trouble.open) == "function" then
      trouble.open("quickfix")
      return
    end
    vim.notify("mdw: Trouble is not installed, showing the quickfix list", vim.log.levels.INFO)
  end
  vim.cmd("copen")
end

local function list_words(text)
  local items = {}
  for item in (text or ""):gmatch("[^,%s]+") do
    items[#items + 1] = item
  end
  return items
end

local function list_aliases(text)
  text = text or ""
  if text:find(",", 1, true) then
    local items = {}
    for item in text:gmatch("[^,]+") do
      item = vim.trim(item)
      if item ~= "" then
        items[#items + 1] = item
      end
    end
    return items
  end
  text = vim.trim(text)
  if text == "" then
    return {}
  end
  return { text }
end

local function edit_meta(key, value)
  local ok, err = require("mdw.meta").edit_buffer(0, key, value)
  if not ok then
    vim.notify("mdw: " .. (err or "could not edit frontmatter"), vim.log.levels.ERROR)
    return
  end
  index.sync_buffer(vim.api.nvim_get_current_buf(), "buffer")
end

local function dispatch(args, line1, line2, bang)
  local sub, rest = args:match("^(%S+)%s*(.*)$")
  if sub == nil then
    local preview_backend = config.get().preview.backend
    if
      workspace.is_note_name(vim.api.nvim_buf_get_name(0))
      and (preview_backend == "browser" or preview_backend == "live" or require("mdw.obsidian").vault_root(0))
    then
      sub = "preview"
    else
      vim.notify(USAGE, vim.log.levels.INFO)
      return
    end
  end
  rest = vim.trim(rest or "")
  if sub == "health" then
    vim.cmd("checkhealth mdw")
  elseif sub == "search" then
    pick.search(rest)
  elseif sub == "index" then
    local root = workspace.resolve(0)
    local cache = index.rebuild(root)
    local errors = index.error_list(root)
    vim.notify(
      string.format("mdw indexed %d notes in %s (%d skipped)", vim.tbl_count(cache.notes), root, #errors),
      vim.log.levels.INFO
    )
  elseif sub == "follow" then
    if not require("mdw.nav").follow() then
      vim.notify("mdw: cursor is not on a note link", vim.log.levels.WARN)
    end
  elseif sub == "sidebar" then
    require("mdw.sidebar").toggle()
  elseif sub == "outline" or sub == "backlinks" or sub == "outgoing" then
    show_list(sub, false)
  elseif sub == "qf" or sub == "trouble" then
    local view = rest ~= "" and rest or "backlinks"
    if view ~= "outline" and view ~= "backlinks" and view ~= "outgoing" then
      vim.notify("mdw: use outline, backlinks, or outgoing", vim.log.levels.ERROR)
      return
    end
    show_list(view, sub == "trouble")
  elseif sub == "rename" or sub == "move" then
    local root, relpath = current_note()
    if not root or not relpath then
      vim.notify("mdw: open a note first", vim.log.levels.ERROR)
      return
    end
    local ok, err = require("mdw.refactor").rename(root, relpath, rest)
    if not ok then
      vim.notify("mdw: " .. (err or "rename failed"), vim.log.levels.ERROR)
    end
  elseif sub == "new" then
    local relpath, template, backend = require("mdw.create").parse_args(rest)
    require("mdw.create").start({
      relpath = relpath,
      template = template,
      backend = backend,
    }, function(written, err)
      if not written then
        vim.notify("mdw: " .. (err or "could not create the note"), vim.log.levels.ERROR)
        return
      end
      vim.cmd.edit(vim.fn.fnameescape(written))
    end)
  elseif sub == "daily" then
    local when, template, backend = require("mdw.create").parse_args(rest)
    local path, err = require("mdw.daily").open(when, { template = template, backend = backend })
    if not path then
      vim.notify("mdw: " .. (err or "could not open the daily note"), vim.log.levels.ERROR)
    end
  elseif sub == "dailies" then
    local results, err = require("mdw.daily").search(rest)
    if not results then
      vim.notify("mdw: " .. (err or "could not search daily notes"), vim.log.levels.ERROR)
    end
  elseif sub == "property" then
    local key, value = rest:match("^(%S+)%s*(.*)$")
    if not key or value == "" then
      vim.notify("mdw: property needs a key and a value", vim.log.levels.ERROR)
      return
    end
    edit_meta(key, value)
  elseif sub == "aliases" then
    edit_meta("aliases", list_aliases(rest))
  elseif sub == "tags" then
    edit_meta("tags", list_words(rest))
  elseif sub == "preview" then
    local backend, extra
    if rest == "" then
      backend = config.get().preview.backend
      extra = ""
    else
      backend, extra = rest:match("^(%S+)%s*(.*)$")
      extra = vim.trim(extra or "")
    end
    if backend == "stop" then
      local stopped = require("mdw.live").stop()
      vim.notify(
        stopped and "mdw: live preview stopped" or "mdw: live preview is not running",
        vim.log.levels.INFO
      )
      return
    end
    if backend == "live" then
      local live = require("mdw.live")
      if extra == "" then
        local url, err = live.open_current(0)
        if not url then
          vim.notify("mdw: " .. (err or "could not open live preview"), vim.log.levels.ERROR)
        else
          vim.notify("mdw: live preview at " .. url, vim.log.levels.INFO)
        end
      elseif extra == "stop" then
        local stopped = live.stop()
        vim.notify(
          stopped and "mdw: live preview stopped" or "mdw: live preview is not running",
          vim.log.levels.INFO
        )
      elseif extra == "toggle" then
        local result, err = live.toggle()
        if result == false and not err then
          vim.notify("mdw: live preview stopped", vim.log.levels.INFO)
        elseif type(result) == "string" then
          vim.notify("mdw: live preview at " .. result, vim.log.levels.INFO)
        else
          vim.notify("mdw: " .. (err or "could not toggle live preview"), vim.log.levels.ERROR)
        end
      elseif extra == "url" then
        local st = live.status()
        if st.running and st.url then
          vim.notify("mdw: live preview at " .. st.url, vim.log.levels.INFO)
        else
          vim.notify("mdw: live preview is not running", vim.log.levels.INFO)
        end
      else
        vim.notify("mdw: preview live needs stop, toggle, or url", vim.log.levels.ERROR)
      end
      return
    end
    if backend ~= "browser" and backend ~= "obsidian" then
      vim.notify("mdw: preview needs obsidian, browser, or live", vim.log.levels.ERROR)
      return
    end
    local ok, err
    if backend == "browser" then
      ok, err = require("mdw.browser").open_current(0)
    else
      ok, err = require("mdw.obsidian").open_current(0, true)
    end
    if not ok then
      vim.notify("mdw: " .. (err or "could not open preview"), vim.log.levels.ERROR)
    end
  elseif sub == "obsidian" then
    local ok, err = require("mdw.obsidian").open_current(0, false)
    if not ok then
      vim.notify("mdw: " .. (err or "could not open Obsidian"), vim.log.levels.ERROR)
    end
  elseif sub == "format" then
    local ok, err = require("mdw.format").format()
    if not ok then
      vim.notify("mdw: " .. (err or "format failed"), vim.log.levels.ERROR)
    end
  elseif sub == "lint" then
    local ok, err = require("mdw.format").lint()
    if not ok then
      vim.notify("mdw: " .. (err or "lint failed"), vim.log.levels.ERROR)
    end
  elseif sub == "image" then
    local path, err = require("mdw.edit").paste_image()
    if not path then
      vim.notify("mdw: " .. (err or "could not paste an image"), vim.log.levels.ERROR)
    end
  elseif sub == "list" then
    local action = vim.trim(rest or "")
    local lists = require("mdw.lists")
    if action == "continue" then
      lists.continue()
    elseif action == "nest" then
      lists.nest(line1, line2)
    elseif action == "unnest" then
      lists.unnest(line1, line2)
    elseif action == "check" then
      lists.check(line1, line2)
    else
      vim.notify("mdw: list needs continue, nest, unnest, or check", vim.log.levels.ERROR)
    end
  elseif sub == "graph" then
    local graph = require("mdw.graph")
    if rest == "" then
      local ok, err = graph.toggle({ force = bang })
      if not ok and err then
        vim.notify("mdw: " .. err, vim.log.levels.ERROR)
      end
    else
      local action, action_rest = rest:match("^(%S+)%s*(.*)$")
      action_rest = vim.trim(action_rest or "")
      if action == "local" then
        local depth = nil
        if action_rest ~= "" then
          depth = tonumber(action_rest)
          if not depth then
            vim.notify("mdw: graph local depth must be an integer between 1 and 5", vim.log.levels.ERROR)
            return
          end
        end
        local ok, err = graph.open_local(depth, { force = bang })
        if not ok and err then
          vim.notify("mdw: " .. err, vim.log.levels.ERROR)
        end
      elseif action == "close" then
        graph.close()
      elseif action == "install" then
        graph.install({ source = action_rest:find("%-%-source") ~= nil })
      else
        vim.notify("mdw: graph needs local [depth], close, or install [--source]", vim.log.levels.ERROR)
      end
    end
  else
    vim.notify("Unknown mdw command: " .. sub .. "\n" .. USAGE, vim.log.levels.ERROR)
  end
end

function M.typed_mdw(line)
  return line:match("^%s*mdw$") ~= nil
    or line:match("^%s*'<,'>%s*mdw$") ~= nil
    or line:match("^%s*%%%s*mdw$") ~= nil
    or line:match("^%s*[%d%.%$]+,?[%d%.%$]*%s*mdw$") ~= nil
end

function M.command_abbrev()
  if vim.fn.getcmdtype() == ":" and M.typed_mdw(vim.fn.getcmdline()) then
    return "Mdw"
  end
  return "mdw"
end

function M.setup(opts)
  if not compat.supported() then
    error("mdw requires Neovim 0.11 or newer (this is " .. compat.string() .. ")")
  end
  config.apply(opts)
  workspace.reset()
  index.reset()
  local group = vim.api.nvim_create_augroup("mdw", { clear = true })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost", "BufEnter", "FocusGained" }, {
    group = group,
    callback = on_buffer,
  })
  vim.api.nvim_create_autocmd({ "BufWritePre", "BufWritePost" }, {
    group = group,
    callback = on_write,
  })
  pcall(vim.api.nvim_del_user_command, "Mdw")
  pcall(vim.cmd, "cunabbrev mdw")
  vim.cmd("cnoreabbrev <expr> mdw v:lua.require('mdw').command_abbrev()")
  vim.api.nvim_create_user_command("Mdw", function(cmd)
    dispatch(vim.trim(cmd.args or ""), cmd.line1, cmd.line2, cmd.bang)
  end, {
    nargs = "*",
    range = true,
    bang = true,
    complete = complete,
    desc = "Markdown workspace notes",
  })
  pick.configure(config.get().search.enrich_files)
  require("mdw.render").reset()
  require("mdw.render").configure()
  require("mdw.live").reset()
  require("mdw.graph").reset()
  require("mdw.graph").configure()
end

function M.search(query)
  local root = workspace.resolve(0)
  return require("mdw.search").query(root, query or "")
end

function M.rebuild()
  return index.rebuild(workspace.resolve(0))
end

return M
