local compat = require("mdw.compat")
local config = require("mdw.config")
local index = require("mdw.index")
local pick = require("mdw.pick")
local workspace = require("mdw.workspace")

local M = {}

function M.collect()
  local report = {
    version = compat.string(),
    version_ok = compat.supported(),
    setup = config.ready(),
    root = nil,
    notes = 0,
    revision = 0,
    errors = {},
    mini_pick = pick.available(),
    picker = "select",
    enrich = false,
    enrich_wrapped = pick.wrapped(),
    obsidian = false,
    obsidian_command = nil,
    rumdl = false,
    format_on_save = false,
    lint = false,
    render = false,
    render_ready = false,
    lsp = false,
    lsp_ready = false,
    lsp_rename = false,
    graph_enabled = false,
    graph_binary = nil,
    graph_source = nil,
    live_running = false,
    live_url = nil,
    live_clients = 0,
    live_host = nil,
    live_port = nil,
  }
  if not report.setup then
    return report
  end
  report.enrich = config.get().search.enrich_files
  report.picker = pick.backend()
  report.browser_url = config.get().preview.url
  local live_status = require("mdw.live").status()
  local live_cfg = config.get().preview.live
  report.live_running = live_status.running
  report.live_url = live_status.url
  report.live_clients = live_status.clients
  report.live_host = live_status.host or live_cfg.host
  report.live_port = live_status.port ~= nil and live_status.port or live_cfg.port
  report.obsidian = config.get().obsidian.enabled
    or config.get().create.backend == "obsidian"
    or require("mdw.obsidian").vault_root(0) ~= nil
  report.obsidian_command = require("mdw.obsidian").available()
  report.rumdl = require("mdw.format").available()
  report.format_on_save = config.get().format.format_on_save
  report.lint = config.get().format.lint
  report.render = config.get().render.enabled
  report.render_ready = require("mdw.render").active()
  report.lsp = config.get().lsp.enabled
  report.lsp_ready = require("mdw.lsp").available()
  report.lsp_rename = config.get().lsp.rename
  report.graph_enabled = config.get().graph.enabled
  local graph_bin, graph_src = require("mdw.graph").binary()
  report.graph_binary = graph_bin
  report.graph_source = graph_src
  local ok, root = pcall(workspace.resolve, 0)
  if ok and root then
    report.root = root
    local cache = index.ensure(root)
    report.revision = cache.revision
    report.notes = #index.list(root)
    report.errors = index.error_list(root)
  end
  return report
end

function M.check()
  local report = M.collect()
  vim.health.start("mdw")
  if report.version_ok then
    vim.health.ok("Neovim " .. report.version)
  else
    vim.health.error("Neovim " .. report.version .. " is older than 0.11")
  end
  if not report.setup then
    vim.health.warn("require('mdw').setup() has not been called")
    return report
  end
  if report.root then
    vim.health.ok("workspace " .. report.root)
  else
    vim.health.error("workspace root could not be resolved")
  end
  vim.health.info(string.format("%d notes, index revision %d", report.notes, report.revision))
  if report.picker == "select" then
    vim.health.info(":mdw search uses vim.ui.select")
  else
    vim.health.ok(":mdw search uses " .. report.picker)
  end
  local requested = config.get().search.picker or "auto"
  if requested ~= "auto" and requested ~= report.picker then
    vim.health.warn("search.picker is " .. requested .. ", which is not available")
  end
  if report.enrich and report.enrich_wrapped then
    vim.health.ok("file-search enrichment is enabled")
  elseif report.enrich then
    vim.health.warn("search.enrich_files is set, but no file picker could be wrapped")
  else
    vim.health.info("file-search enrichment is off")
  end
  if report.obsidian and report.obsidian_command then
    vim.health.ok("obsidian CLI is available")
  elseif report.obsidian then
    vim.health.warn("obsidian CLI was not found; enable Settings > General > Command line interface in Obsidian")
  else
    vim.health.info("obsidian CLI integration is off")
  end
  vim.health.info("browser preview: " .. report.browser_url .. " (saved note snapshot; no external compressor required)")
  if report.live_running and report.live_url then
    vim.health.ok(
      string.format(
        "live preview: %s (%d client%s)",
        report.live_url,
        report.live_clients,
        report.live_clients == 1 and "" or "s"
      )
    )
  else
    vim.health.info(
      string.format(
        "live preview: stopped (bind %s:%d, run :mdw preview live)",
        report.live_host or "127.0.0.1",
        report.live_port or 0
      )
    )
  end
  if report.rumdl then
    vim.health.ok("rumdl is available")
  else
    vim.health.info("rumdl was not found; :mdw format and :mdw lint are unavailable")
  end
  if report.format_on_save then
    vim.health.info("format on save is on")
  end
  if report.render and report.render_ready then
    vim.health.ok("render-markdown is enabled")
  elseif report.render then
    vim.health.warn("render.enabled is set, but render-markdown is not installed")
  else
    vim.health.info("in-buffer rendering is off")
  end
  if report.lsp and report.lsp_ready then
    vim.health.ok("markdown-oxide is available")
  elseif report.lsp then
    vim.health.warn("lsp.enabled is set, but markdown-oxide was not found")
  else
    vim.health.info("markdown-oxide is off")
  end
  if report.lsp_rename then
    vim.health.info("rename is owned by the language server")
  end
  if report.graph_enabled and report.graph_binary then
    vim.health.ok("mdw-graph is available (" .. report.graph_binary .. ")")
  elseif report.graph_enabled then
    vim.health.warn("graph.enabled is set, but mdw-graph was not found; run :mdw graph install or enable it via NixVim")
  elseif report.graph_binary then
    vim.health.info("mdw-graph is available (" .. report.graph_binary .. "), graph.enabled is off")
  else
    vim.health.info("graph view is off")
  end
  for _, err in ipairs(report.errors) do
    vim.health.warn(err.path .. ": " .. err.message)
  end
  return report
end

return M
