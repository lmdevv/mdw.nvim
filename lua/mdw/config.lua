local M = {}

local EXTENSIONS = { "md", "markdown", "mdc", "mdx", "mkd" }

local defaults = {
  workspace = {
    root = nil,
  },
  search = {
    enrich_files = false,
    picker = "auto",
  },
  notes = {
    extensions = EXTENSIONS,
  },
  navigation = {
    gd = true,
  },
  create = {
    backend = "local",
    templates = {},
    default_template = nil,
  },
  daily = {
    folder = nil,
    format = nil,
    template = nil,
  },
  obsidian = {
    enabled = false,
    command = "obsidian",
    import_daily = true,
  },
  preview = {
    backend = "obsidian",
    url = "https://md.luismario.me",
    live = {
      host = "127.0.0.1",
      port = 0,
      open = true,
      sync_scroll = true,
      follow_buffer = true,
      debounce_ms = 40,
      theme = "auto",
    },
  },
  format = {
    enabled = true,
    command = "rumdl",
    format_on_save = false,
    lint = true,
  },
  edit = {
    attachments = "assets",
    clipboard = nil,
  },
  lists = {
    level = 2,
    maps = {
      continue = nil,
      open = nil,
      nest = nil,
      unnest = nil,
      check = nil,
    },
  },
  render = {
    enabled = false,
    opts = {},
  },
  lsp = {
    enabled = false,
    command = "markdown-oxide",
    rename = false,
  },
  graph = {
    enabled = false,
    workspaces = "vault",
    command = nil,
    maps = {
      open = "<leader>mG",
      local_graph = nil,
    },
    window = {
      width = 0.9,
      height = 0.9,
      border = "rounded",
    },
    defaults = {
      depth = 1,
      tags = nil,
      folders = nil,
      attachments = nil,
      orphans = nil,
      unresolved = nil,
      arrows = nil,
    },
    install = {
      repo = "lmdevv/mdw.nvim",
      tag = nil,
    },
  },
}

local state = {
  ready = false,
  config = vim.deepcopy(defaults),
}

local function copy_extensions(list)
  local out = {}
  for i, ext in ipairs(list) do
    if type(ext) ~= "string" or ext == "" then
      error("mdw: notes.extensions[" .. i .. "] must be a non-empty string")
    end
    out[i] = ext:lower():gsub("^%.", "")
  end
  return out
end

function M.defaults()
  return vim.deepcopy(defaults)
end

function M.ready()
  return state.ready
end

function M.get()
  return state.config
end

function M.apply(opts)
  if opts ~= nil and type(opts) ~= "table" then
    error("mdw: setup options must be a table")
  end
  opts = opts or {}
  local workspace = opts.workspace or {}
  local search = opts.search or {}
  local notes = opts.notes or {}

  if workspace.root ~= nil and type(workspace.root) ~= "string" then
    error("mdw: workspace.root must be a string")
  end
  if search.enrich_files ~= nil and type(search.enrich_files) ~= "boolean" then
    error("mdw: search.enrich_files must be a boolean")
  end
  local pickers = { auto = true, mini = true, snacks = true, telescope = true, select = true }
  if search.picker ~= nil and pickers[search.picker] ~= true then
    error("mdw: search.picker must be auto, mini, snacks, telescope, or select")
  end

  local extensions = notes.extensions and copy_extensions(notes.extensions) or vim.deepcopy(EXTENSIONS)
  local navigation = opts.navigation or {}
  local create = opts.create or {}
  local daily = opts.daily or {}
  local obsidian = opts.obsidian or {}
  local preview = opts.preview or {}
  if
    preview.backend ~= nil
    and preview.backend ~= "obsidian"
    and preview.backend ~= "browser"
    and preview.backend ~= "live"
  then
    error("mdw: preview.backend must be obsidian, browser, or live")
  end
  if preview.url ~= nil
    and (type(preview.url) ~= "string" or not preview.url:match("^https?://[^/%s?#]+[^%s?#]*$"))
  then
    error("mdw: preview.url must be an HTTP(S) URL without a query or fragment")
  end
  if preview.live ~= nil and type(preview.live) ~= "table" then
    error("mdw: preview.live must be a table")
  end
  local preview_live = preview.live or {}
  if preview_live.host ~= nil then
    if
      type(preview_live.host) ~= "string"
      or (preview_live.host ~= "127.0.0.1" and preview_live.host ~= "localhost" and preview_live.host ~= "::1")
    then
      error("mdw: preview.live.host must be 127.0.0.1, localhost, or ::1")
    end
  end
  if
    preview_live.port ~= nil
    and (
      type(preview_live.port) ~= "number"
      or preview_live.port < 0
      or preview_live.port > 65535
      or preview_live.port % 1 ~= 0
    )
  then
    error("mdw: preview.live.port must be an integer between 0 and 65535")
  end
  if preview_live.open ~= nil and type(preview_live.open) ~= "boolean" then
    error("mdw: preview.live.open must be a boolean")
  end
  if preview_live.sync_scroll ~= nil and type(preview_live.sync_scroll) ~= "boolean" then
    error("mdw: preview.live.sync_scroll must be a boolean")
  end
  if preview_live.follow_buffer ~= nil and type(preview_live.follow_buffer) ~= "boolean" then
    error("mdw: preview.live.follow_buffer must be a boolean")
  end
  if
    preview_live.debounce_ms ~= nil
    and (type(preview_live.debounce_ms) ~= "number" or preview_live.debounce_ms < 0)
  then
    error("mdw: preview.live.debounce_ms must be a non-negative number")
  end
  if
    preview_live.theme ~= nil
    and preview_live.theme ~= "auto"
    and preview_live.theme ~= "dark"
    and preview_live.theme ~= "light"
  then
    error("mdw: preview.live.theme must be auto, dark, or light")
  end
  if navigation.gd ~= nil and type(navigation.gd) ~= "boolean" then
    error("mdw: navigation.gd must be a boolean")
  end
  if create.backend ~= nil and create.backend ~= "local" and create.backend ~= "obsidian" then
    error("mdw: create.backend must be local or obsidian")
  end
  if create.templates ~= nil and type(create.templates) ~= "table" then
    error("mdw: create.templates must be a table")
  end
  if create.default_template ~= nil and type(create.default_template) ~= "string" then
    error("mdw: create.default_template must be a string")
  end
  if daily.folder ~= nil and type(daily.folder) ~= "string" then
    error("mdw: daily.folder must be a string")
  end
  if daily.format ~= nil and type(daily.format) ~= "string" then
    error("mdw: daily.format must be a string")
  end
  if daily.template ~= nil and type(daily.template) ~= "string" then
    error("mdw: daily.template must be a string")
  end
  if obsidian.enabled ~= nil and type(obsidian.enabled) ~= "boolean" then
    error("mdw: obsidian.enabled must be a boolean")
  end
  if obsidian.command ~= nil and type(obsidian.command) ~= "string" then
    error("mdw: obsidian.command must be a string")
  end
  if obsidian.import_daily ~= nil and type(obsidian.import_daily) ~= "boolean" then
    error("mdw: obsidian.import_daily must be a boolean")
  end
  local format = opts.format or {}
  local edit = opts.edit or {}
  local render = opts.render or {}
  local lsp = opts.lsp or {}
  if format.enabled ~= nil and type(format.enabled) ~= "boolean" then
    error("mdw: format.enabled must be a boolean")
  end
  if format.command ~= nil and type(format.command) ~= "string" then
    error("mdw: format.command must be a string")
  end
  if format.format_on_save ~= nil and type(format.format_on_save) ~= "boolean" then
    error("mdw: format.format_on_save must be a boolean")
  end
  if format.lint ~= nil and type(format.lint) ~= "boolean" then
    error("mdw: format.lint must be a boolean")
  end
  if edit.attachments ~= nil and type(edit.attachments) ~= "string" then
    error("mdw: edit.attachments must be a string")
  end
  if edit.clipboard ~= nil and type(edit.clipboard) ~= "table" then
    error("mdw: edit.clipboard must be a command list")
  end
  if render.enabled ~= nil and type(render.enabled) ~= "boolean" then
    error("mdw: render.enabled must be a boolean")
  end
  if render.opts ~= nil and type(render.opts) ~= "table" then
    error("mdw: render.opts must be a table")
  end
  if lsp.enabled ~= nil and type(lsp.enabled) ~= "boolean" then
    error("mdw: lsp.enabled must be a boolean")
  end
  if lsp.command ~= nil and type(lsp.command) ~= "string" then
    error("mdw: lsp.command must be a string")
  end
  if lsp.rename ~= nil and type(lsp.rename) ~= "boolean" then
    error("mdw: lsp.rename must be a boolean")
  end
  local lists = opts.lists or {}
  local list_maps = lists.maps or {}
  if lists.level ~= nil and (type(lists.level) ~= "number" or lists.level < 1 or lists.level % 1 ~= 0) then
    error("mdw: lists.level must be a positive integer")
  end
  if lists.maps ~= nil and type(lists.maps) ~= "table" then
    error("mdw: lists.maps must be a table")
  end
  local function map_key(name)
    local value = list_maps[name]
    if value ~= nil and value ~= false and type(value) ~= "string" then
      error("mdw: lists.maps." .. name .. " must be a string")
    end
    if value == false or value == "" then
      return nil
    end
    return value
  end
  if opts.graph ~= nil and type(opts.graph) ~= "table" then
    error("mdw: graph must be a table")
  end
  local graph = opts.graph or {}
  if graph.enabled ~= nil and type(graph.enabled) ~= "boolean" then
    error("mdw: graph.enabled must be a boolean")
  end
  local graph_workspaces = { vault = true, obsidian = true, any = true }
  if graph.workspaces ~= nil and graph_workspaces[graph.workspaces] ~= true then
    error("mdw: graph.workspaces must be vault, obsidian, or any")
  end
  if graph.command ~= nil and type(graph.command) ~= "string" then
    error("mdw: graph.command must be a string")
  end
  if graph.maps ~= nil and type(graph.maps) ~= "table" then
    error("mdw: graph.maps must be a table")
  end
  local graph_maps = graph.maps or {}
  local function graph_map_key(name, fallback)
    local value = graph_maps[name]
    if value == nil then
      return fallback
    end
    if value == false or value == "" then
      return nil
    end
    if type(value) ~= "string" then
      error("mdw: graph.maps." .. name .. " must be a string or false")
    end
    return value
  end
  if graph.window ~= nil and type(graph.window) ~= "table" then
    error("mdw: graph.window must be a table")
  end
  local graph_window = graph.window or {}
  local function graph_dimension(name, fallback)
    local value = graph_window[name]
    if value == nil then
      return fallback
    end
    local valid_ratio = type(value) == "number" and value > 0 and value <= 1
    local valid_cells = type(value) == "number" and value >= 10 and value % 1 == 0
    if not valid_ratio and not valid_cells then
      error("mdw: graph.window." .. name .. " must be a ratio in (0, 1] or an integer >= 10")
    end
    return value
  end
  if
    graph_window.border ~= nil
    and type(graph_window.border) ~= "string"
    and type(graph_window.border) ~= "table"
  then
    error("mdw: graph.window.border must be a string or table")
  end
  if graph.defaults ~= nil and type(graph.defaults) ~= "table" then
    error("mdw: graph.defaults must be a table")
  end
  local graph_defaults = graph.defaults or {}
  if
    graph_defaults.depth ~= nil
    and (
      type(graph_defaults.depth) ~= "number"
      or graph_defaults.depth < 1
      or graph_defaults.depth > 5
      or graph_defaults.depth % 1 ~= 0
    )
  then
    error("mdw: graph.defaults.depth must be an integer between 1 and 5")
  end
  for _, flag in ipairs({ "tags", "folders", "attachments", "orphans", "unresolved", "arrows" }) do
    if graph_defaults[flag] ~= nil and type(graph_defaults[flag]) ~= "boolean" then
      error("mdw: graph.defaults." .. flag .. " must be a boolean")
    end
  end
  if graph.install ~= nil and type(graph.install) ~= "table" then
    error("mdw: graph.install must be a table")
  end
  local graph_install = graph.install or {}
  if graph_install.repo ~= nil and (type(graph_install.repo) ~= "string" or graph_install.repo == "") then
    error("mdw: graph.install.repo must be a non-empty string")
  end
  if graph_install.tag ~= nil and type(graph_install.tag) ~= "string" then
    error("mdw: graph.install.tag must be a string")
  end
  local templates = {}
  for name, body in pairs(create.templates or {}) do
    if type(name) ~= "string" or type(body) ~= "string" then
      error("mdw: create.templates entries must be strings")
    end
    templates[name] = body
  end
  state.config = {
    workspace = {
      root = workspace.root,
    },
    search = {
      enrich_files = search.enrich_files == true,
      picker = search.picker or "auto",
    },
    notes = {
      extensions = extensions,
    },
    navigation = {
      gd = navigation.gd ~= false,
    },
    create = {
      backend = create.backend or "local",
      templates = templates,
      default_template = create.default_template,
    },
    daily = {
      folder = daily.folder,
      format = daily.format,
      template = daily.template,
    },
    obsidian = {
      enabled = obsidian.enabled == true,
      command = obsidian.command or "obsidian",
      import_daily = obsidian.import_daily ~= false,
    },
    preview = {
      backend = preview.backend or "obsidian",
      url = preview.url or "https://md.luismario.me",
      live = {
        host = preview_live.host or "127.0.0.1",
        port = preview_live.port ~= nil and preview_live.port or 0,
        open = preview_live.open ~= false,
        sync_scroll = preview_live.sync_scroll ~= false,
        follow_buffer = preview_live.follow_buffer ~= false,
        debounce_ms = preview_live.debounce_ms ~= nil and preview_live.debounce_ms or 40,
        theme = preview_live.theme or "auto",
      },
    },
    format = {
      enabled = format.enabled ~= false,
      command = format.command or "rumdl",
      format_on_save = format.format_on_save == true,
      lint = format.lint ~= false,
    },
    edit = {
      attachments = edit.attachments or "assets",
      clipboard = edit.clipboard,
    },
    lists = {
      level = lists.level or 2,
      maps = {
        continue = map_key("continue"),
        open = map_key("open"),
        nest = map_key("nest"),
        unnest = map_key("unnest"),
        check = map_key("check"),
      },
    },
    render = {
      enabled = render.enabled == true,
      opts = render.opts or {},
    },
    lsp = {
      enabled = lsp.enabled == true,
      command = lsp.command or "markdown-oxide",
      rename = lsp.rename == true,
    },
    graph = {
      enabled = graph.enabled == true,
      workspaces = graph.workspaces or "vault",
      command = graph.command ~= "" and graph.command or nil,
      maps = {
        open = graph_map_key("open", "<leader>mG"),
        local_graph = graph_map_key("local_graph", nil),
      },
      window = {
        width = graph_dimension("width", 0.9),
        height = graph_dimension("height", 0.9),
        border = graph_window.border ~= nil and vim.deepcopy(graph_window.border) or "rounded",
      },
      defaults = {
        depth = graph_defaults.depth or 1,
        tags = graph_defaults.tags,
        folders = graph_defaults.folders,
        attachments = graph_defaults.attachments,
        orphans = graph_defaults.orphans,
        unresolved = graph_defaults.unresolved,
        arrows = graph_defaults.arrows,
      },
      install = {
        repo = graph_install.repo or "lmdevv/mdw.nvim",
        tag = graph_install.tag ~= "" and graph_install.tag or nil,
      },
    },
  }
  state.ready = true
  return state.config
end

return M
