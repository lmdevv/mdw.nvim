local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(arg[0])))
vim.o.runtimepath = root .. "," .. vim.env.VIMRUNTIME
vim.o.packpath = ""
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local failures = 0
local checks = 0

local function fail(message)
  failures = failures + 1
  io.stderr:write("FAIL " .. message .. "\n")
end

local function eq(actual, expected, message)
  checks = checks + 1
  if actual ~= expected then
    fail(message .. "\n  expected: " .. vim.inspect(expected) .. "\n  actual:   " .. vim.inspect(actual))
  end
end

local function truthy(value, message)
  checks = checks + 1
  if not value then
    fail(message .. "\n  value: " .. vim.inspect(value))
  end
end

local function same(actual, expected, message)
  checks = checks + 1
  if not vim.deep_equal(actual, expected) then
    fail(message .. "\n  expected: " .. vim.inspect(expected) .. "\n  actual:   " .. vim.inspect(actual))
  end
end

local saved_cwd = vim.fn.getcwd()
local temps = {}

local function tmp()
  local dir = string.format("/tmp/mdw-m1-%d", vim.uv.hrtime())
  vim.fn.mkdir(dir, "p")
  temps[#temps + 1] = dir
  return dir
end

local function write(dir, rel, text)
  local path = dir .. "/" .. rel
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local handle = assert(io.open(path, "wb"))
  handle:write(text)
  handle:close()
  return path
end

local function git_init(dir)
  local result = vim.system({ "git", "init", "-q" }, { cwd = dir }):wait()
  if result.code ~= 0 then
    error("git init failed: " .. (result.stderr or ""))
  end
end

local function rels(results)
  local out = {}
  for _, item in ipairs(results) do
    out[#out + 1] = item.relpath
  end
  return out
end

local function reasons(results)
  local out = {}
  for _, item in ipairs(results) do
    out[#out + 1] = item.relpath .. "=" .. item.reason
  end
  return out
end

local tests = {}
local function add(name, fn)
  tests[#tests + 1] = { name = name, fn = fn }
end

add("plugin file loads once", function()
  vim.g.loaded_mdw = nil
  vim.cmd("runtime plugin/mdw.lua")
  eq(vim.g.loaded_mdw, true, "plugin sets loaded flag")
  vim.cmd("runtime plugin/mdw.lua")
  eq(vim.g.loaded_mdw, true, "second runtime keeps the flag")
end)

add("setup is idempotent", function()
  local mdw = require("mdw")
  mdw.setup({})
  local first = #vim.api.nvim_get_autocmds({ group = "mdw" })
  mdw.setup({})
  local second = #vim.api.nvim_get_autocmds({ group = "mdw" })
  eq(first, second, "autocmd count stays stable")
  truthy(first > 0, "autocmds exist")
  truthy(vim.api.nvim_get_commands({ builtin = false }).Mdw ~= nil, "command is registered")
  truthy(mdw.typed_mdw("mdw"), "plain :mdw is recognized")
  truthy(mdw.typed_mdw("1,2mdw"), "a line range is recognized")
  truthy(mdw.typed_mdw("'<,'>mdw"), "a visual range is recognized")
  eq(mdw.typed_mdw("echo mdw"), false, "mdw inside another command is left alone")
  local saved_notify = vim.notify
  local shown = {}
  vim.notify = function(msg)
    shown[#shown + 1] = msg
  end
  local typed = pcall(function()
    vim.fn.feedkeys(":mdw\r", "tx")
  end)
  vim.notify = saved_notify
  truthy(typed, ":mdw runs")
  truthy(table.concat(shown, "\n"):find(":mdw health", 1, true) ~= nil, ":mdw prints the lowercase usage")
end)

add("scanner reads metadata and ignores code, links, and labels", function()
  local scan = require("mdw.scan")
  local note = scan.parse([=[
---
title: "Budget: yearly"
aliases:
  - yearly plan
tags: [work, home]
---

# Ignored heading

See [[Other|UniqueLabel]] and [[Note#Section]].
[see](file.md#section) and #public
`#hidden` and #shown

```lua
#secret
```

<div>#jsxTag</div>
]=], "plan.md", "plan")
  eq(note.title, "Budget: yearly", "frontmatter title wins")
  eq(note.title_source, "frontmatter", "title source")
  same(note.aliases, { "yearly plan" }, "aliases")
  same(note.tags, { "work", "home", "public", "shown", "jsxTag" }, "tags skip code, wikilinks, and destinations")

  local heading = scan.parse("# Café notes\n\n#later\n", "cafe.md", "cafe")
  eq(heading.title, "Café notes", "first ATX heading")
  same(heading.tags, { "later" }, "tag after heading")

  local stem = scan.parse("no heading\n", "stem.md", "stem")
  eq(stem.title, "stem", "filename stem title")
  eq(stem.title_source, "filename", "filename title source")

  local numeric = scan.parse("---\ntitle: 12\n---\n# Real\n", "n.md", "n")
  eq(numeric.title, "Real", "non-string title falls through to heading")

  local bad = scan.parse("---\ntitle: \"nope\n", "bad.md", "bad")
  eq(bad, nil, "unclosed frontmatter is skipped")
end)

add("search ranking, tags, and dedupe", function()
  local search = require("mdw.search")
  local function note(fields)
    return fields
  end
  local notes = {
    note({
      path = "/w/exact.md",
      relpath = "exact.md",
      filename = "exact.md",
      title = "Budget",
      aliases = { "yearly" },
      tags = { "work" },
    }),
    note({
      path = "/w/prefix.md",
      relpath = "prefix.md",
      filename = "prefix.md",
      title = "Budget plan",
      aliases = {},
      tags = {},
    }),
    note({
      path = "/w/middle.md",
      relpath = "middle.md",
      filename = "middle.md",
      title = "Annual budget",
      aliases = {},
      tags = {},
    }),
    note({
      path = "/w/budget-notes.md",
      relpath = "budget-notes.md",
      filename = "budget-notes.md",
      title = "Other",
      aliases = {},
      tags = {},
    }),
    note({
      path = "/w/dir/budget/other.md",
      relpath = "dir/budget/other.md",
      filename = "other.md",
      title = "Else",
      aliases = {},
      tags = {},
    }),
    note({
      path = "/w/misc.md",
      relpath = "misc.md",
      filename = "misc.md",
      title = "Else",
      aliases = {},
      tags = { "budget" },
    }),
    note({
      path = "/w/a/note.md",
      relpath = "a/note.md",
      filename = "note.md",
      title = "Same",
      aliases = {},
      tags = { "work" },
    }),
    note({
      path = "/w/b/note.md",
      relpath = "b/note.md",
      filename = "note.md",
      title = "Same",
      aliases = {},
      tags = { "work", "home" },
    }),
    note({
      path = "/w/nested.md",
      relpath = "nested.md",
      filename = "nested.md",
      title = "Nested",
      aliases = {},
      tags = { "parent/child" },
    }),
    note({
      path = "/w/lower.md",
      relpath = "lower.md",
      filename = "lower.md",
      title = "budget",
      aliases = {},
      tags = {},
    }),
  }
  same(rels(search.query_notes(notes, "budget")), {
    "exact.md",
    "lower.md",
    "prefix.md",
    "middle.md",
    "budget-notes.md",
    "dir/budget/other.md",
    "misc.md",
  }, "rank order for budget")
  same(reasons(search.query_notes(notes, "budget")), {
    "exact.md=title",
    "lower.md=title",
    "prefix.md=title",
    "middle.md=title",
    "budget-notes.md=filename",
    "dir/budget/other.md=path",
    "misc.md=tag",
  }, "match reasons")
  same(rels(search.query_notes(notes, "yearly")), { "exact.md" }, "alias absent from filename")
  local yearly = search.query_notes(notes, "yearly")[1]
  eq(yearly.reason, "alias", "alias reason")
  eq(yearly.text, "exact.md\tBudget\tyearly\t#work", "row is path, title, aliases, tags")
  local both = search.query_notes(notes, "#work #home")[1]
  eq(both.text, "b/note.md\tSame\t#work #home", "row shows every tag")
  local filename_only = search.query_notes({
    {
      path = "/w/plain.md",
      relpath = "plain.md",
      filename = "plain.md",
      title = "plain",
      title_source = "filename",
      aliases = {},
      tags = {},
    },
  }, "")[1]
  eq(filename_only.text, "plain.md", "filename fallback title is omitted")
  eq(#search.query_notes(notes, "budget"), 7, "one result per note")
  same(rels(search.query_notes(notes, "#work #home")), { "b/note.md" }, "tag filters are AND")
  same(rels(search.query_notes(notes, "#parent")), {}, "#parent does not match parent/child")
  same(rels(search.query_notes(notes, "#parent/child")), { "nested.md" }, "exact nested tag")
  same(rels(search.query_notes(notes, "#WORK")), { "a/note.md", "b/note.md", "exact.md" }, "tag filters ignore case")
  same(rels(search.query_notes(notes, "Budget")), { "exact.md", "prefix.md" }, "smartcase keeps Budget and drops lowercase budget")
  same(rels(search.query_notes(notes, "Same")), { "a/note.md", "b/note.md" }, "duplicate filenames stay separate")
  same(rels(search.query_notes(notes, "annual report")), {}, "every text token must match")
end)

add("choose opens the note in the window behind the picker", function()
  local dir = tmp()
  local path = write(dir, "open.md", "# Open\n")
  local stay = write(dir, "stay.md", "# Stay\n")
  vim.cmd.edit(vim.fn.fnameescape(stay))
  local target = vim.api.nvim_get_current_win()
  vim.cmd.split()
  local picker = vim.api.nvim_get_current_win()
  local previous = package.loaded["mini.pick"]
  package.loaded["mini.pick"] = {
    get_picker_state = function()
      return { windows = { target = target } }
    end,
  }
  require("mdw.pick").choose({ path = path })
  package.loaded["mini.pick"] = previous
  eq(vim.api.nvim_win_get_buf(target), vim.fn.bufnr(path), "target window shows the chosen note")
  eq(vim.api.nvim_get_current_win(), picker, "the picker window stays current")
  vim.cmd.close()
end)

add("workspace discovery and index", function()
  local mdw = require("mdw")
  local workspace = require("mdw.workspace")
  local index = require("mdw.index")

  local loose_parent = tmp()
  local loose = loose_parent .. "/sub"
  vim.fn.mkdir(loose, "p")
  local loose_file = write(loose, "loose.md", "# Loose\n")
  write(loose_parent, "outside.md", "# Outside\n")
  mdw.setup({})
  vim.cmd.edit(vim.fn.fnameescape(loose_file))
  eq(workspace.resolve(0), workspace.normalize(loose), "file outside git uses its directory")
  mdw.rebuild()
  same(rels(mdw.search("")), { "loose.md" }, "parent note stays outside the directory workspace")

  local repo = tmp()
  git_init(repo)
  local nested = write(repo, "notes/a.md", "# Inside\n")
  write(repo, "other.md", "# Other\n")
  write(repo, ".hidden/skip.md", "# Skip\n")
  write(repo, "node_modules/pkg/skip.md", "# Skip\n")
  write(repo, "keep.mdc", "# Mdc\n")
  write(repo, "keep.markdown", "# Markdown\n")
  write(repo, "keep.mdx", "# Mdx\n")
  write(repo, "keep.mkd", "# Mkd\n")
  write(repo, "skip.txt", "# Text\n")
  write(repo, "bad.md", "---\ntitle: \"nope\n")
  write(repo, "alias.md", "---\naliases:\n  - yearly plan\n---\n\nBody\n")
  mdw.setup({})
  vim.cmd.edit(vim.fn.fnameescape(nested))
  eq(workspace.resolve(0), workspace.normalize(repo), "git toplevel of the current file")
  local found = mdw.search("")
  local found_rels = rels(found)
  same(found_rels, {
    "alias.md",
    "keep.markdown",
    "keep.mdc",
    "keep.mdx",
    "keep.mkd",
    "notes/a.md",
    "other.md",
  }, "extensions are indexed and hidden, modules, text, and malformed files are not")
  truthy(#index.error_list(repo) == 1, "malformed file is reported")
  eq(index.error_list(repo)[1].path, "bad.md", "malformed path")
  same(rels(mdw.search("yearly")), { "alias.md" }, "alias search in the git workspace")

  local repo_b = tmp()
  git_init(repo_b)
  local other = write(repo_b, "b.md", "# Bee\n")
  vim.cmd.edit(vim.fn.fnameescape(other))
  eq(workspace.resolve(0), workspace.normalize(repo_b), "switching buffers switches workspace")
  same(rels(mdw.search("")), { "b.md" }, "search follows the current file workspace")

  local pinned_parent = tmp()
  local pinned = pinned_parent .. "/notes"
  vim.fn.mkdir(pinned, "p")
  write(pinned, "only.md", "# Only\n")
  write(pinned_parent, "nope.md", "# Nope\n")
  vim.cmd.cd(pinned_parent)
  mdw.setup({ workspace = { root = "notes" } })
  eq(workspace.resolve(0), workspace.normalize(pinned), "relative workspace.root is pinned")
  same(rels(mdw.search("")), { "only.md" }, "pinned root ignores the sibling file")
  vim.cmd.cd(saved_cwd)
end)

add("open buffers win over older saved copies", function()
  local mdw = require("mdw")
  local index = require("mdw.index")
  local dir = tmp()
  local path = write(dir, "live.md", "---\naliases:\n  - disk\n---\n")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  same(rels(mdw.search("disk")), { "live.md" }, "disk alias is visible")
  vim.cmd.edit(vim.fn.fnameescape(path))
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "---", "aliases:", "  - unsavedalias", "---", "" })
  vim.bo.modified = true
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = vim.api.nvim_get_current_buf() })
  same(rels(mdw.search("unsavedalias")), { "live.md" }, "buffer text is indexed")
  same(rels(mdw.search("disk")), {}, "stale disk alias is not indexed")
  write(dir, "live.md", "---\naliases:\n  - external\n---\n")
  mdw.rebuild()
  same(rels(mdw.search("unsavedalias")), { "live.md" }, "rebuild keeps the dirty buffer")
  vim.bo.modified = false
  write(dir, "live.md", "---\naliases:\n  - external\n---\n")
  vim.api.nvim_exec_autocmds("BufEnter", { buffer = vim.api.nvim_get_current_buf() })
  same(rels(mdw.search("external")), { "live.md" }, "external edit is visible after refresh")
  eq(#index.error_list(dir), 0, "live note has no error")
end)

add("commands, health, choose, and picker fallback", function()
  local dir = tmp()
  local path = write(dir, "my notes/plan.md", "# Plan\n\n#work\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  local health = require("mdw.health").collect()
  eq(health.version_ok, true, "neovim version is supported")
  eq(health.setup, true, "setup was called")
  eq(health.root, require("mdw.workspace").normalize(dir), "health reports the root")
  eq(health.notes, 1, "health counts notes")
  eq(health.enrich, false, "enrichment defaults off")
  truthy(pcall(require("mdw.health").check), "health check runs")

  local chosen = nil
  package.loaded["mini.pick"] = nil
  vim.ui.select = function(items, _, on_choice)
    chosen = items
    on_choice(nil)
  end
  vim.cmd("Mdw search #work")
  eq(chosen[1].relpath, "my notes/plan.md", "search command reaches vim.ui.select")
  require("mdw.pick").choose(chosen[1])
  eq(require("mdw.workspace").normalize(vim.api.nvim_buf_get_name(0)), require("mdw.workspace").normalize(path), "choose opens the note")

  local started = nil
  package.loaded["mini.pick"] = {
    start = function(opts)
      started = opts
      return nil
    end,
    builtin = { files = function() end },
    registry = { files = function() end },
    default_match = function(_, inds)
      return inds
    end,
  }
  vim.cmd("Mdw search plan")
  eq(started.source.name, "mdw notes", "mini.pick source name")
  eq(started.source.items[1].reason, "title", "mini.pick item keeps the match reason")
  local inds = started.source.match(nil, nil, {})
  same(inds, { 1 }, "empty picker query keeps the current order")
  package.loaded["mini.pick"] = nil

  vim.cmd("Mdw index")
  local saved_open = vim.ui.open
  local opened = {}
  vim.ui.open = function(url)
    opened[#opened + 1] = url
    return {}
  end
  vim.cmd("Mdw")
  eq(#opened, 1, "bare :Mdw on a note launches default live preview")
  vim.cmd("Mdw preview live stop")
  vim.ui.open = saved_open
  local unknown = pcall(vim.cmd, "Mdw nope")
  truthy(not unknown, "unknown subcommand fails")
end)

add("mini.pick enrichment wraps once and can be removed", function()
  local dir = tmp()
  write(dir, "x.md", "---\naliases:\n  - yearly\n---\n# Secret\n")
  write(dir, "readme.txt", "hello\n")
  local calls = 0
  local captured = nil
  local original_files
  original_files = function(_, opts)
    calls = calls + 1
    captured = opts
    return "original"
  end
  local original_registry = function()
    return "registry"
  end
  package.loaded["mini.pick"] = {
    builtin = { files = original_files },
    registry = { files = original_registry },
    default_match = function(stritems, inds, query, opts)
      if not (opts and opts.sync) then
        return nil -- mini.pick matches asynchronously while a picker is active.
      end
      local prompt = table.concat(query)
      local out = {}
      for _, index in ipairs(inds) do
        if prompt == "" or stritems[index]:find(prompt, 1, true) then
          out[#out + 1] = index
        end
      end
      return out
    end,
  }
  local mdw = require("mdw")
  vim.cmd.cd(dir)
  mdw.setup({ workspace = { root = dir }, search = { enrich_files = true } })
  local wrapped = package.loaded["mini.pick"].builtin.files
  mdw.setup({ workspace = { root = dir }, search = { enrich_files = true } })
  eq(package.loaded["mini.pick"].builtin.files, wrapped, "second setup does not wrap again")
  eq(wrapped(), "original", "wrapped files calls the original picker")
  eq(calls, 1, "original files picker runs once")
  truthy(type(captured.source.match) == "function", "enrichment installs a match function")
  local stritems = { "x.md", "readme.txt" }
  local matched = captured.source.match(stritems, { 1, 2 }, { "y", "e", "a", "r", "l", "y" })
  same(matched, { 1 }, "alias match is added to file search")
  same(captured.source.match(stritems, { 1, 2 }, {}), { 1, 2 }, "empty query keeps notes and other files")
  same(
    captured.source.match(stritems, { 1, 2 }, { "r", "e", "a", "d", "m", "e" }),
    { 2 },
    "ordinary file name matches remain visible"
  )
  write(dir, "Mixed Case.md", "---\naliases: [playback]\n---\n# Secret Title\n")
  require("mdw.index").rebuild(dir)
  package.loaded["mini.pick"].get_picker_items = function()
    return { "Mixed Case.md", "readme.txt" }
  end
  local lowered = { "mixed case.md", "readme.txt" }
  same(
    captured.source.match(lowered, { 1, 2 }, vim.fn.split("playback", "\\zs")),
    { 1 },
    "alias matches use original paths when mini lowercases stritems"
  )
  same(
    captured.source.match(lowered, { 1, 2 }, vim.fn.split("secret title", "\\zs")),
    { 1 },
    "title matches use original paths when mini lowercases stritems"
  )
  same(
    captured.source.match(lowered, { 1, 2 }, vim.fn.split("readme", "\\zs")),
    { 2 },
    "ordinary filename matches still work with original picker items"
  )
  package.loaded["mini.pick"].get_picker_items = nil
  eq(package.loaded["mini.pick"].registry.files(), "original", "registry.files uses the enriched builtin")

  vim.cmd.cd("/tmp")
  package.loaded["mini.pick"].builtin.files()
  eq(captured, nil, "file search outside the workspace stays ordinary")

  mdw.setup({ workspace = { root = dir }, search = { enrich_files = false } })
  eq(package.loaded["mini.pick"].builtin.files, original_files, "disabling enrichment restores files")
  eq(package.loaded["mini.pick"].registry.files, original_registry, "disabling enrichment restores the registry")
  vim.cmd.cd(saved_cwd)
  package.loaded["mini.pick"] = nil
end)

add("snacks and telescope file search use note metadata", function()
  local dir = tmp()
  write(dir, "x.md", "---\naliases:\n  - yearly\ntags: [parent/child]\n---\n# Secret\n")
  write(dir, "readme.txt", "hello\n")
  local snacks_seen = nil
  local snacks_pick = function(source, opts)
    snacks_seen = opts
    return source
  end
  package.loaded["snacks"] = { picker = { pick = snacks_pick } }
  local telescope_seen = nil
  local find_files = function(opts)
    telescope_seen = opts
  end
  package.loaded["telescope.builtin"] = { find_files = find_files, fd = find_files }
  package.loaded["telescope.config"] = {
    values = {
      file_sorter = function()
        return {
          scoring_function = function(_, prompt, line)
            if prompt == "" or (line and tostring(line):find(prompt, 1, true)) then
              return 5
            end
            return -1
          end,
        }
      end,
    },
  }
  package.loaded["mini.pick"] = nil
  local mdw = require("mdw")
  vim.cmd.cd(dir)
  mdw.setup({ workspace = { root = dir }, search = { enrich_files = true } })
  require("snacks").picker.pick("files", {})
  local yearly = snacks_seen.finder(nil, { filter = { search = "yearly", pattern = "" } })
  eq(#yearly, 1, "snacks file search finds an alias")
  eq(yearly[1].text, "x.md", "snacks alias match is the note file")
  local parent = snacks_seen.finder(nil, { filter = { search = "#parent", pattern = "" } })
  eq(#parent, 0, "snacks #parent does not match parent/child")
  local child = snacks_seen.finder(nil, { filter = { search = "#parent/child", pattern = "" } })
  eq(child[1].text, "x.md", "snacks matches the whole tag")
  snacks_seen = nil
  require("snacks").picker.pick("files", { cwd = "/tmp" })
  eq(snacks_seen.finder, nil, "snacks file search outside the workspace stays ordinary")

  require("telescope.builtin").find_files({})
  local score = telescope_seen.sorter.scoring_function({}, "yearly", "x.md", { path = dir .. "/x.md" })
  truthy(score < 0, "telescope keeps an alias match")
  eq(
    telescope_seen.sorter.scoring_function({}, "#parent", "x.md", { path = dir .. "/x.md" }),
    -1,
    "telescope #parent does not match parent/child"
  )
  telescope_seen = nil
  require("telescope.builtin").find_files({ cwd = "/tmp" })
  eq(telescope_seen.sorter, nil, "telescope file search outside the workspace stays ordinary")

  mdw.setup({ workspace = { root = dir }, search = { enrich_files = false } })
  eq(require("snacks").picker.pick, snacks_pick, "disabling enrichment restores snacks")
  eq(require("telescope.builtin").find_files, find_files, "disabling enrichment restores telescope")
  package.loaded["snacks"] = nil
  package.loaded["telescope.builtin"] = nil
  package.loaded["telescope.config"] = nil
  package.loaded["mini.pick"] = nil
  vim.cmd.cd(saved_cwd)
end)

add("snacks and telescope show ranked note search", function()
  local dir = tmp()
  write(dir, "plan.md", "---\ntitle: Budget\ntags: work\n---\n# Budget\n")
  write(dir, "other.md", "# Other\n")
  local mdw = require("mdw")
  local ui = require("mdw.ui")
  local pick = require("mdw.pick")
  vim.cmd.cd(dir)
  local previous_select = vim.ui.select
  local loaded = {}
  for _, name in ipairs({
    "snacks",
    "telescope",
    "telescope.pickers",
    "telescope.finders",
    "telescope.actions",
    "telescope.actions.state",
    "telescope.sorters",
    "telescope.config",
    "mini.pick",
  }) do
    loaded[name] = package.loaded[name]
  end

  local snacks_opts = nil
  package.loaded["mini.pick"] = nil
  package.loaded["telescope"] = nil
  package.loaded["snacks"] = {
    picker = {
      pick = function(opts)
        snacks_opts = opts
      end,
    },
  }
  mdw.setup({ workspace = { root = dir }, search = { picker = "auto" } })
  eq(pick.backend(), "snacks", "auto uses snacks when mini.pick is absent")
  vim.cmd("Mdw search")
  eq(snacks_opts.title, "mdw notes", "snacks picker title")
  eq(snacks_opts.live, true, "note search is a live snacks finder")
  local empty = snacks_opts.finder(nil, { filter = { search = "" } })
  eq(#empty, 2, "an empty snacks query lists every note")
  local budget = snacks_opts.finder(nil, { filter = { search = "budget" } })
  eq(#budget, 1, "snacks query keeps mdw ranking")
  eq(budget[1].mdw.relpath, "plan.md", "snacks result is the matching note")
  local closed = false
  snacks_opts.confirm({
    close = function()
      closed = true
    end,
  }, budget[1])
  eq(closed, true, "snacks confirm closes the picker")
  eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"), "plan.md", "snacks confirm opens the note")

  package.loaded["mini.pick"] = {
    start = function()
      error("mini.pick should stay closed when snacks is selected")
    end,
  }
  snacks_opts = nil
  mdw.setup({ workspace = { root = dir }, search = { picker = "snacks" } })
  vim.cmd("Mdw search")
  truthy(snacks_opts ~= nil, "explicit snacks wins over mini.pick")
  snacks_opts = nil
  ui.choose("mdw links", {
    { text = "first link", choose = function() end },
  })
  eq(snacks_opts.live, nil, "the link chooser is a static snacks list")
  eq(snacks_opts.items[1].text, "first link", "the link chooser shows the candidate")

  local spec = nil
  package.loaded["telescope"] = {}
  package.loaded["telescope.pickers"] = {
    new = function(_, opts)
      spec = opts
      return {
        find = function()
          opts.attach_mappings(0)
        end,
      }
    end,
  }
  package.loaded["telescope.finders"] = {
    new_dynamic = function(opts)
      return opts
    end,
    new_table = function(opts)
      return opts
    end,
  }
  package.loaded["telescope.actions"] = {
    select_default = {
      replace = function(_, fn)
        spec.select = fn
      end,
    },
    close = function() end,
  }
  package.loaded["telescope.actions.state"] = {
    get_selected_entry = function()
      return spec.finder.fn("other")[1] and { value = spec.finder.fn("other")[1] } or nil
    end,
  }
  package.loaded["telescope.sorters"] = {
    Sorter = {
      new = function(_, opts)
        return opts
      end,
    },
  }
  package.loaded["telescope.config"] = {
    values = {
      generic_sorter = function()
        return { name = "generic" }
      end,
    },
  }
  mdw.setup({ workspace = { root = dir }, search = { picker = "telescope" } })
  vim.cmd("Mdw search")
  eq(spec.prompt_title, "mdw notes", "telescope picker title")
  eq(#spec.finder.fn(""), 2, "an empty telescope query lists every note")
  eq(spec.finder.fn("budget")[1].relpath, "plan.md", "telescope query keeps mdw ranking")
  eq(spec.sorter.scoring_function(), 1, "telescope keeps mdw order")
  spec.select()
  eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":t"), "other.md", "telescope confirm opens the note")

  local selected = nil
  vim.ui.select = function(items, _, on_choice)
    selected = items
    on_choice(nil)
  end
  mdw.setup({ workspace = { root = dir }, search = { picker = "select" } })
  vim.cmd("Mdw search")
  eq(#selected, 2, "select shows the note list even when other pickers exist")
  eq(pcall(mdw.setup, { search = { picker = "fzf" } }), false, "an unknown picker name is rejected")

  vim.ui.select = previous_select
  for name, value in pairs(loaded) do
    package.loaded[name] = value
  end
  vim.cmd.cd(saved_cwd)
end)

add("links resolve outside code and ignore labels", function()
  local scan = require("mdw.scan")
  local note = scan.parse([=[
# Top ^alpha

See [[Budget|Label]] and [[Note#Section]] and [[#Top]].
[rel](../exact.md#Forecast)
`[[hidden]]`

```md
[[fenced]]
```

https://example.com/a
]=], "links.md", "links")
  eq(note.headings[1].text, "Top", "heading text drops the block id")
  eq(note.headings[1].level, 1, "heading level")
  eq(note.blocks[1].id, "alpha", "block id")
  eq(note.blocks[1].line, note.headings[1].line, "block shares the heading line")
  local targets = {}
  for _, link in ipairs(note.links) do
    targets[#targets + 1] = link.syntax .. ":" .. link.target .. ":" .. tostring(link.heading) .. ":" .. tostring(link.block)
  end
  same(targets, {
    "wikilink:Budget:nil:nil",
    "wikilink:Note:Section:nil",
    "wikilink::Top:nil",
    "markdown:../exact.md:Forecast:nil",
    "url:https://example.com/a:nil:nil",
  }, "code and fences are not links")
  eq(note.links[1].label, "Label", "wikilink label is kept on the occurrence")

  local dir = tmp()
  write(dir, "exact.md", "---\naliases:\n  - yearly plan\n---\n# Forecast\n")
  write(dir, "a/note.md", "# A\n")
  write(dir, "b/note.md", "# B\n")
  write(dir, "label.md", "See [[Missing|UniqueLabel]] and [[yearly plan]] and [[note]] and [[exact#Gone]] and [[#Missing]].\n")
  write(dir, "UniqueLabel.md", "# Label file\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  local resolve = require("mdw.resolve")
  local label = require("mdw.index").note(dir, "label.md")
  local function linked(target)
    for _, link in ipairs(label.links) do
      if link.target == target or (target == "" and link.heading == "Missing") then
        return resolve.resolve(dir, "label.md", link)
      end
    end
    error("missing link " .. target)
  end
  local yearly = linked("yearly plan")
  eq(yearly.kind, "resolved", "alias resolves")
  eq(yearly.matches[1].relpath, "exact.md", "alias finds the note")
  local ambiguous = linked("note")
  eq(ambiguous.kind, "ambiguous", "duplicate stems are ambiguous")
  eq(#ambiguous.matches, 2, "both note.md files are candidates")
  local missing = linked("Missing")
  eq(missing.kind, "missing-note", "unknown wikilink is missing")
  eq(missing.proposed, "Missing.md", "proposed path uses the target, not the label")
  local gone = linked("exact")
  eq(gone.kind, "missing-location", "missing heading is not a missing note")
  eq(gone.detail, "heading", "missing location names the heading")
  local same_file = linked("")
  eq(same_file.kind, "missing-location", "same-file heading can be missing")
end)

add("follow opens a unique note and creates only after confirmation", function()
  local dir = tmp()
  local exact = write(dir, "exact.md", "# Exact\n")
  local links = write(dir, "links.md", "See [[exact]] and [[Brand New]].\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  vim.cmd.edit(vim.fn.fnameescape(links))
  local note = require("mdw.index").note(dir, "links.md")
  local exact_link, new_link
  for _, link in ipairs(note.links) do
    if link.target == "exact" then
      exact_link = link
    elseif link.target == "Brand New" then
      new_link = link
    end
  end
  vim.api.nvim_win_set_cursor(0, { exact_link.line, exact_link.start_col - 1 })
  truthy(require("mdw.nav").follow(), "follow handles the link")
  eq(require("mdw.workspace").normalize(vim.api.nvim_buf_get_name(0)), require("mdw.workspace").normalize(exact), "unique link opens the note")

  vim.cmd.edit(vim.fn.fnameescape(links))
  vim.api.nvim_win_set_cursor(0, { new_link.line, new_link.start_col - 1 })
  local saved = vim.fn.confirm
  vim.fn.confirm = function()
    return 2
  end
  truthy(require("mdw.nav").follow(), "declined create still handles the link")
  eq(vim.uv.fs_stat(dir .. "/Brand New.md"), nil, "cancel creates no file")
  vim.fn.confirm = function()
    return 1
  end
  require("mdw.nav").follow()
  truthy(vim.uv.fs_stat(dir .. "/Brand New.md") ~= nil, "confirmed create writes the note")
  eq(require("mdw.workspace").normalize(vim.api.nvim_buf_get_name(0)), require("mdw.workspace").normalize(dir .. "/Brand New.md"), "created note opens")
  vim.fn.confirm = saved
end)

add("backlinks, outgoing links, sidebar, and quickfix share one index", function()
  local dir = tmp()
  local source = write(dir, "source.md", "# Source\n\nSee [[dest]] and [[missing one]].\n")
  write(dir, "dest.md", "# Dest\n\nBack to [[source]].\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  local relations = require("mdw.relations")
  local back = relations.backlinks(dir, "dest.md")
  eq(back[1].relpath, "source.md", "backlink names the source")
  eq(#back, 1, "one backlink")
  local outgoing = relations.outgoing(dir, require("mdw.index").note(dir, "source.md"))
  eq(#outgoing, 2, "outgoing keeps the unresolved link")
  truthy(outgoing[2].text:find("missing", 1, true) ~= nil, "unresolved outgoing link stays visible")
  local qf = relations.quickfix(dir, "backlinks", "dest.md")
  eq(#qf, 1, "quickfix uses the backlink result")
  eq(vim.fn.getqflist({ title = 0 }).title, "mdw backlinks", "quickfix title")

  vim.cmd.edit(vim.fn.fnameescape(source))
  local sidebar = require("mdw.sidebar")
  sidebar.open()
  eq(vim.bo.filetype, "mdw-sidebar", "sidebar filetype")
  eq(sidebar.source_path(), require("mdw.workspace").normalize(source), "sidebar keeps the source note")
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  truthy(table.concat(lines, "\n"):find("Source", 1, true) ~= nil, "outline shows the heading")
  eq(require("mdw.index").note(dir, "mdw://sidebar"), nil, "sidebar is not a note")
  sidebar.close()
end)

add("sidebar all view stacks outline, backlinks, and outgoing links", function()
  local dir = tmp()
  local source = write(dir, "source.md", "# Source\n\nSee [[dest]].\n")
  local dest = write(dir, "dest.md", "# Dest\n\nBack to [[source]].\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  vim.cmd.edit(vim.fn.fnameescape(source))
  local sidebar = require("mdw.sidebar")
  sidebar.open()

  local function sidebar_windows()
    local panes = {}
    local legend = nil
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].filetype == "mdw-sidebar" then
        local pane = { win = win, buf = buf, pos = vim.api.nvim_win_get_position(win) }
        if vim.b[buf].mdw_legend then
          legend = pane
        else
          panes[#panes + 1] = pane
        end
      end
    end
    table.sort(panes, function(a, b)
      return a.pos[1] < b.pos[1]
    end)
    return panes, legend
  end

  local panes, legend = sidebar_windows()
  eq(#panes, 3, "sidebar opens with all three views")
  truthy(legend, "sidebar has a key legend")
  same(vim.api.nvim_buf_get_lines(legend.buf, 0, -1, false), {
    "a All  o Outline  b Backlinks",
    "l Links  Enter Open  q Close",
  }, "legend shows the sidebar keys")
  eq(vim.api.nvim_win_get_height(legend.win), 2, "legend stays compact")
  eq(vim.wo[legend.win].statusline, " ", "legend hides its internal buffer name")
  truthy(legend.pos[1] > panes[3].pos[1], "legend is below the three views")
  for index, view in ipairs({ "Outline", "Backlinks", "Links" }) do
    local pane = panes[index]
    eq(pane.pos[2], panes[1].pos[2], "all views share the sidebar column")
    if index > 1 then
      truthy(pane.pos[1] > panes[index - 1].pos[1], "all views are stacked vertically")
    end
    local lines = vim.api.nvim_buf_get_lines(pane.buf, 0, -1, false)
    eq(lines[1], view, "pane title omits the file name")
    eq(vim.wo[pane.win].statusline, " ", "pane hides its internal buffer name")
    truthy(vim.b[pane.buf].mdw_items[3] ~= nil, view .. " pane has a jump target")
  end

  vim.api.nvim_set_current_win(panes[3].win)
  vim.api.nvim_win_set_cursor(panes[3].win, { 3, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
  eq(vim.api.nvim_buf_get_name(0), dest, "Enter in outgoing opens the linked note")
  for _, pane in ipairs(panes) do
    eq(vim.b[pane.buf].mdw_source, dest, "all panes follow the current note")
  end
  vim.cmd.edit(vim.fn.fnameescape(source))

  vim.api.nvim_set_current_win(panes[2].win)
  vim.cmd("normal o")
  local single, single_legend = sidebar_windows()
  eq(#single, 1, "o returns to the single outline view")
  truthy(single_legend, "legend remains in the single view")
  eq(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], "Outline", "outline is shown")
  vim.cmd("normal a")
  eq(#sidebar_windows(), 3, "a restores all three views")
  vim.cmd("normal b")
  eq(#sidebar_windows(), 1, "b shows only backlinks")
  vim.cmd("normal q")
  eq(sidebar.is_open(), false, "q closes the sidebar")
  sidebar.open()
  eq(#sidebar_windows(), 3, "reopening starts in the all view")
  sidebar.close()
end)

add("sidebar jumps preserve unsaved note buffers", function()
  local dir = tmp()
  local source = write(dir, "source.md", "# Initial\n\nSee [[dest]].\n")
  local dest = write(dir, "dest.md", "# Dest\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  vim.cmd.edit(vim.fn.fnameescape(source))
  local source_buf = vim.api.nvim_get_current_buf()
  local source_win = vim.api.nvim_get_current_win()
  vim.api.nvim_buf_set_lines(source_buf, -1, -1, false, { "", "## Unsaved" })
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = source_buf })

  local sidebar = require("mdw.sidebar")
  sidebar.open()
  local outline_win = vim.api.nvim_get_current_win()
  local outline_buf = vim.api.nvim_get_current_buf()
  local outline = vim.api.nvim_buf_get_lines(outline_buf, 0, -1, false)
  same(outline, { "Outline", "", "Initial", "  Unsaved" }, "outline includes the unsaved heading")
  vim.api.nvim_win_set_cursor(outline_win, { 4, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
  eq(vim.api.nvim_get_current_win(), source_win, "outline jump returns to the note window")
  eq(vim.api.nvim_get_current_buf(), source_buf, "outline jump keeps the same buffer")
  eq(vim.api.nvim_win_get_cursor(source_win)[1], 5, "outline jump reaches the unsaved heading")
  eq(vim.bo[source_buf].modified, true, "outline jump keeps unsaved changes")
  eq(vim.fn.readfile(source)[#vim.fn.readfile(source)], "See [[dest]].", "outline jump does not save the note")

  local links_win = nil
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.api.nvim_buf_get_name(buf) == "mdw://sidebar/outgoing" then
      links_win = win
    end
  end
  truthy(links_win, "links pane remains open")
  vim.api.nvim_set_current_win(links_win)
  vim.api.nvim_win_set_cursor(links_win, { 3, 0 })
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "xt", false)
  eq(vim.api.nvim_buf_get_name(0), dest, "link jump opens the destination")
  eq(vim.bo[source_buf].modified, true, "link jump keeps the source buffer unsaved")
  eq(vim.api.nvim_buf_get_lines(source_buf, 4, 5, false)[1], "## Unsaved", "unsaved text stays in memory")
  sidebar.close()
  vim.api.nvim_buf_delete(source_buf, { force = true })
end)

add("rename updates references and refuses dirty buffers", function()
  local dir = tmp()
  write(dir, "exact.md", "# Exact\n\nSelf [[exact|Keep]].\n")
  write(dir, "other.md", "Go [[exact#Exact]] and [Plan](exact.md).\n")
  write(dir, "taken.md", "# Taken\n")
  local mdw = require("mdw")
  mdw.setup({ workspace = { root = dir } })
  mdw.rebuild()
  local refactor = require("mdw.refactor")
  local blocked = refactor.plan(dir, "exact.md", "taken.md")
  eq(blocked, nil, "existing destination is refused")
  vim.cmd.edit(vim.fn.fnameescape(dir .. "/other.md"))
  vim.bo.modified = true
  local dirty = refactor.plan(dir, "exact.md", "moved.md")
  local applied, err = refactor.apply(dirty)
  eq(applied, nil, "dirty buffer blocks the rename")
  truthy(err:find("unsaved", 1, true) ~= nil, "dirty error names unsaved changes")
  truthy(vim.uv.fs_stat(dir .. "/exact.md") ~= nil, "source remains")
  vim.bo.modified = false
  local plan = refactor.plan(dir, "exact.md", "nested/moved.md")
  local ok = refactor.apply(plan)
  eq(ok, true, "rename applies")
  truthy(vim.uv.fs_stat(dir .. "/nested/moved.md") ~= nil, "note moved")
  eq(vim.uv.fs_stat(dir .. "/exact.md"), nil, "old path is gone")
  local other = assert(io.open(dir .. "/other.md", "rb")):read("*a")
  truthy(other:find("[[nested/moved#Exact]]", 1, true) ~= nil, "wikilink keeps the heading")
  truthy(other:find("[Plan](nested/moved.md)", 1, true) ~= nil, "markdown link keeps the label")
  local moved = assert(io.open(dir .. "/nested/moved.md", "rb")):read("*a")
  truthy(moved:find("[[nested/moved|Keep]]", 1, true) ~= nil, "self link keeps the label")
end)

add("frontmatter edits preserve unrelated lines", function()
  local meta = require("mdw.meta")
  local text = "---\n# comment\nkept: 1\ntags:\n  - a\n---\n\n# Hi\n"
  local updated = meta.apply(text, "tags", { "work", "home" })
  truthy(updated:find("# comment", 1, true) ~= nil, "comment stays")
  truthy(updated:find("kept: 1", 1, true) ~= nil, "unknown key stays")
  truthy(updated:find("  %- work", 1, false) ~= nil or updated:find("  - work", 1, true) ~= nil, "new tag is written")
  truthy(updated:find("  - a\n", 1, true) == nil, "old tag is replaced")
  truthy(updated:find("# Hi", 1, true) ~= nil, "body stays")
  local bad, err = meta.apply("---\ntitle: |\n  hello\n---\n", "title", "Next")
  eq(bad, nil, "multiline value is not rewritten")
  truthy(err:find("unsupported", 1, true) ~= nil, "unsupported syntax is reported")
  local added = meta.apply("# Plain\n", "title", "Plain")
  truthy(added:find("title: Plain", 1, true) ~= nil, "missing frontmatter is added")
  truthy(added:find("# Plain", 1, true) ~= nil, "body remains under new frontmatter")
end)

add("create, daily notes, and obsidian cli", function()
  local dir = tmp()
  local day = "KEEP {{title}} {{place}}\n"
  local mdw = require("mdw")
  mdw.setup({
    workspace = { root = dir },
    create = {
      templates = { day = day },
      backend = "local",
    },
    daily = { folder = "daily", template = "day" },
  })
  local saved = vim.fn.confirm
  vim.fn.confirm = function()
    return 2
  end
  local cancelled = require("mdw.create").create({ root = dir, relpath = "skip.md", template = "day" })
  eq(cancelled, nil, "declined create returns nothing")
  eq(vim.uv.fs_stat(dir .. "/skip.md"), nil, "declined create writes nothing")
  vim.fn.confirm = function()
    return 1
  end
  local created = require("mdw.create").create({ root = dir, relpath = "made note.md", template = "day", title = "Made" })
  truthy(created ~= nil, "confirmed create writes")
  local made = assert(io.open(created, "rb")):read("*a")
  truthy(made:find("KEEP Made", 1, true) ~= nil, "template title is filled")
  truthy(made:find("{{place}}", 1, true) ~= nil, "unknown template field is preserved")
  local again = require("mdw.create").create({ root = dir, relpath = "made note.md", confirm = false })
  eq(again, nil, "existing note is not overwritten")

  write(dir, "daily/2020-01-02.md", "OLD\n")
  local daily = require("mdw.daily")
  local reused = daily.open("2020-01-02", { root = dir, confirm = false })
  local old = assert(io.open(reused, "rb")):read("*a")
  eq(old, "OLD\n", "existing daily note is not rewritten")
  local fresh = daily.open("2020-01-03", { root = dir, confirm = false })
  local body = assert(io.open(fresh, "rb")):read("*a")
  truthy(body:find("KEEP 2020-01-03", 1, true) ~= nil, "new daily note uses the template")
  local previous = daily.open("prev", { root = dir, confirm = false })
  eq(vim.fs.basename(previous), "2020-01-02.md", "prev opens the earlier daily note")
  eq(vim.uv.fs_stat(dir .. "/daily/2020-01-01.md"), nil, "prev does not create a missing day")
  mdw.setup({
    workspace = { root = dir },
    daily = { format = "dddd" },
  })
  local spec = daily.spec(dir)
  eq(spec, nil, "unsupported daily format is reported")

  local script = dir .. "/obsidian"
  local log = dir .. "/obsidian.log"
  local handle = assert(io.open(script, "wb"))
  handle:write(string.format([=[
#!/bin/sh
printf 'cwd=%%s\n' "$PWD" >> %q
printf '%%s\n' "$@" >> %q
vault="$PWD"
path=""
for arg in "$@"; do
  case "$arg" in
    path=*) path=${arg#path=} ;;
  esac
done
if [ -n "$vault" ] && [ -n "$path" ]; then
  mkdir -p "$(dirname "$vault/$path")"
  printf 'from cli\n' > "$vault/$path"
fi
]=], log, log))
  handle:close()
  vim.uv.fs_chmod(script, 493)
  mdw.setup({
    workspace = { root = dir },
    create = { backend = "obsidian" },
    obsidian = { enabled = true, command = script },
  })
  local cli = require("mdw.create").create({
    root = dir,
    relpath = "from cli.md",
    template = "Travel",
    confirm = false,
    backend = "obsidian",
  })
  truthy(cli ~= nil, "obsidian backend creates the file")
  local recorded = assert(io.open(log, "rb")):read("*a")
  truthy(recorded:find("cwd=" .. dir, 1, true) ~= nil, "CLI runs from the vault directory")
  truthy(recorded:find("path=from cli.md", 1, true) ~= nil, "path is an argument")
  truthy(recorded:find("template=Travel", 1, true) ~= nil, "template name is an argument")
  truthy(recorded:find("create\n", 1, true) ~= nil, "create is a separate argument")
  local cli_body = assert(io.open(cli, "rb")):read("*a")
  eq(cli_body, "from cli\n", "local template body is not written for the cli backend")
  vim.fn.confirm = saved
end)

add("Obsidian preview detects the current buffer vault", function()
  local dir = tmp()
  git_init(dir)
  local vault = dir .. "/vault with spaces"
  write(vault, ".obsidian/app.json", "{}\n")
  local relpath = 'folder/日本語 "quoted" & note.md'
  local path = write(vault, relpath, "# Preview\n")
  local script = write(dir, "obsidian", string.format([=[#!/bin/sh
printf 'cwd=%%s\n' "$PWD" >> %q
printf '%%s\n' "$@" >> %q
if [ -f "$PWD/.fail-open" ] && [ "$1" = "open" ]; then
  printf 'cannot open note\n' >&2
  exit 1
fi
]=], dir .. "/cli.log", dir .. "/cli.log"))
  vim.uv.fs_chmod(script, 493)
  local mdw = require("mdw")
  local obsidian = require("mdw.obsidian")
  mdw.setup({ preview = { backend = "obsidian" }, obsidian = { command = script }, format = { enabled = false } })
  vim.cmd.edit(vim.fn.fnameescape(path))
  eq(require("mdw.workspace").resolve(0), dir, "ordinary workspace remains the git root")
  eq(obsidian.vault_root(0), vault, "preview finds a nested vault above the note")
  eq(require("mdw.health").collect().obsidian, true, "health recognizes automatic vault integration")
  local saved_notify = vim.notify
  local notices = {}
  vim.notify = function(message)
    notices[#notices + 1] = message
  end
  local function recorded()
    return table.concat(vim.fn.readfile(dir .. "/cli.log"), "\n")
  end
  vim.cmd("Mdw")
  local log = recorded()
  truthy(log:find("cwd=" .. vault, 1, true), "CLI uses the vault rather than the git root")
  truthy(log:find("open\npath=" .. relpath, 1, true), "open receives the exact relative note path")
  truthy(log:find("eval\ncode=", 1, true), "bare command requests Reading view")
  truthy(log:find("getFileByPath(" .. vim.json.encode(relpath) .. ")", 1, true), "preview safely encodes special filenames")
  truthy(log:find("mode: 'preview'", 1, true), "Reading view is selected explicitly")
  eq(#notices, 0, "successful preview does not report an error")
  os.remove(dir .. "/cli.log")
  vim.cmd("Mdw preview")
  truthy(recorded():find("eval\ncode=", 1, true), "explicit preview uses Reading view")
  truthy(vim.fn.getcompletion("Mdw pre", "cmdline")[1] == "preview", "preview completes")
  mdw.setup({ workspace = { root = dir }, preview = { backend = "obsidian" }, obsidian = { command = script }, format = { enabled = false } })
  os.remove(dir .. "/cli.log")
  vim.cmd("Mdw preview")
  truthy(recorded():find("cwd=" .. vault, 1, true), "a pinned workspace does not change the preview vault")
  os.remove(dir .. "/cli.log")
  vim.cmd("Mdw obsidian")
  truthy(not recorded():find("eval", 1, true), "obsidian command preserves the app's view mode")
  os.remove(dir .. "/cli.log")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# Unsaved" })
  vim.cmd("Mdw preview")
  truthy(notices[#notices]:find(":write", 1, true), "modified note asks to save")
  eq(vim.uv.fs_stat(dir .. "/cli.log"), nil, "modified note does not launch the CLI")
  same(vim.fn.readfile(path), { "# Preview" }, "preview leaves unsaved changes on disk untouched")
  vim.bo.modified = false
  write(vault, ".fail-open", "")
  vim.cmd("Mdw preview")
  truthy(notices[#notices]:find("cannot open note", 1, true), "CLI failures reach the user")
  truthy(not recorded():find("eval", 1, true), "failed open does not change the view")
  os.remove(dir .. "/cli.log")
  os.remove(vault .. "/.fail-open")
  mdw.setup({ preview = { backend = "obsidian" }, obsidian = { command = dir .. "/missing-cli" } })
  vim.cmd("Mdw preview")
  truthy(notices[#notices]:find("Command line interface", 1, true), "missing CLI explains setup")
  local outside = write(dir, "ordinary.md", "# Ordinary\n")
  vim.cmd.edit(vim.fn.fnameescape(outside))
  vim.cmd("Mdw")
  truthy(notices[#notices]:find("Usage:", 1, true), "bare command outside a vault shows usage")
  vim.cmd("Mdw preview")
  truthy(notices[#notices]:find("not inside an Obsidian vault", 1, true), "explicit preview requires a vault")
  vim.cmd.enew()
  vim.cmd("Mdw preview")
  truthy(notices[#notices]:find("open a note first", 1, true), "unnamed buffers cannot preview")
  vim.cmd.edit(vim.fn.fnameescape(vault .. "/new.md"))
  vim.cmd("Mdw preview")
  truthy(notices[#notices]:find(":write", 1, true), "a new note must exist on disk")
  vim.notify = saved_notify
end)

add("browser preview uses saved bytes and handles routing and failures", function()
  local dir = tmp()
  local path = write(dir, "saved 日本語.md", "# Saved\r\n\r\ncafé 🙂\r\n")
  local mdw = require("mdw")
  local browser = require("mdw.browser")
  mdw.setup({ format = { enabled = false } })
  vim.cmd.edit(vim.fn.fnameescape(path))
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# Unsaved" })
  local saved_open, saved_notify = vim.ui.open, vim.notify
  local opened, notices = {}, {}
  vim.ui.open = function(url)
    opened[#opened + 1] = url
    return {}
  end
  vim.notify = function(message) notices[#notices + 1] = message end
  vim.cmd("Mdw preview browser")
  eq(#opened, 1, "explicit browser preview opens with unsaved buffer changes")
  truthy(opened[1]:find("https://md.luismario.me/#v=1&doc=", 1, true) == 1, "production viewer is the default")
  local first = opened[1]
  eq(browser.url(), first, "the same saved note produces the same link")
  truthy(vim.bo.modified, "browser preview leaves the buffer modified")
  eq(assert(io.open(path, "rb")):read("*a"), "# Saved\r\n\r\ncafé 🙂\r\n", "browser preview does not save the buffer")
  same(vim.fn.getcompletion("Mdw preview b", "cmdline"), { "browser" }, "browser backend completes")
  same(vim.fn.getcompletion("Mdw preview o", "cmdline"), { "obsidian" }, "Obsidian backend completes")
  write(dir, "saved 日本語.md", "# New disk contents\n")
  truthy(browser.url() ~= first, "preview reads fresh disk contents rather than the stale buffer")
  mdw.setup({ preview = { backend = "browser", url = "http://localhost:5184/" }, format = { enabled = false } })
  vim.cmd("Mdw preview")
  truthy(opened[#opened]:find("http://localhost:5184/#v=1&doc=", 1, true) == 1, "configured backend and URL are used")
  vim.cmd("Mdw preview invalid")
  truthy(notices[#notices]:find("obsidian, browser, or live", 1, true), "unknown preview backend explains usage")
  vim.ui.open = function() return nil, "browser launch failed" end
  vim.cmd("Mdw preview browser")
  truthy(notices[#notices]:find("browser launch failed", 1, true), "browser launch errors reach the user")
  vim.bo.modified = false
  vim.cmd.edit(vim.fn.fnameescape(dir .. "/missing.md"))
  local url, err = browser.url()
  eq(url, nil, "missing file cannot preview")
  truthy(err:find(":write", 1, true), "missing file asks to save")
  vim.cmd.enew()
  eq(browser.url(), nil, "unnamed buffer cannot preview")
  local huge = write(dir, "large.md", string.rep("x", 1024 * 1024 + 1))
  vim.cmd.edit(vim.fn.fnameescape(huge))
  url, err = browser.url()
  eq(url, nil, "oversized input is rejected before compression")
  truthy(err:find("1 MiB", 1, true), "oversized note explains the limit")
  eq(pcall(mdw.setup, { preview = { backend = "wrong" } }), false, "invalid default backend is rejected")
  eq(pcall(mdw.setup, { preview = { url = "javascript:alert(1)" } }), false, "preview needs an HTTP URL")
  eq(pcall(mdw.setup, { preview = { url = "https://example.com/#old" } }), false, "preview base URL cannot include a fragment")
  vim.ui.open, vim.notify = saved_open, saved_notify
  mdw.setup({})
end)

add("daily search and obsidian templates", function()
  local dir = tmp()
  local mdw = require("mdw")
  local create = require("mdw.create")
  local daily = require("mdw.daily")
  local path, template, backend = create.parse_args('made note.md template="Trip plan" backend=obsidian')
  eq(path, "made note.md", "path keeps spaces")
  eq(template, "Trip plan", "quoted template is an argument")
  eq(backend, "obsidian", "backend is an argument")
  local leading, leading_template = create.parse_args("template=Trip made note.md")
  eq(leading, "made note.md", "a leading template leaves the path")
  eq(leading_template, "Trip", "a leading template is captured")

  local stamp = os.time({ year = 2020, month = 1, day = 2, hour = 15, min = 4, sec = 5 })
  local rendered, warnings = create.render("{{date:YYYY-MM-DD}} {{time:HH:mm}} {{date:dddd}} {{place}}", {
    title = "T",
    _stamp = stamp,
  })
  eq(rendered, "2020-01-02 15:04 {{date:dddd}} {{place}}", "known date tokens are filled")
  eq(#warnings, 2, "unknown fields are reported")

  write(dir, ".obsidian/daily-notes.json", '{ "folder": "Journal", "format": "YYYY-MM-DD", "template": "Trip" }\n')
  write(dir, ".obsidian/templates.json", '{ "folder": "Templates" }\n')
  write(dir, "Templates/Trip.md", "Hello {{title}} {{date:YYYY-MM-DD}}\n")
  write(dir, "Journal/2020-01-02.md", "---\ntitle: Budget\n---\n")
  write(dir, "Journal/2020-01-03.md", "# Other\n")
  write(dir, "Journal/scratch.md", "# Budget\n")
  write(dir, "Journal/nested/2020-01-05.md", "# Budget\n")
  write(dir, "2020-01-04.md", "# Budget\n")
  mdw.setup({ workspace = { root = dir } })
  eq(require("mdw.config").get().create.backend, "local", "a vault does not switch the backend")
  eq(require("mdw.config").get().obsidian.import_daily, true, "daily placement is read by default")
  eq(daily.spec(dir).folder, "Journal", "daily folder comes from the vault")
  local shown
  local pick = require("mdw.pick")
  local saved_show = pick.show
  pick.show = function(title, items)
    shown = { title = title, items = items }
  end
  local results, search_err = daily.search("Budget", { root = dir })
  pick.show = saved_show
  eq(search_err, nil, "daily search accepts the vault folder")
  same(rels(results), { "Journal/2020-01-02.md" }, "daily search keeps dated notes in the daily folder")
  eq(shown.title, "mdw daily notes", "daily search uses the note picker")
  mdw.setup({
    workspace = { root = dir },
    obsidian = { import_daily = false },
  })
  eq(daily.spec(dir).folder, "", "import_daily false ignores the vault folder")
  mdw.setup({
    workspace = { root = dir },
    daily = { folder = "Mine" },
  })
  eq(daily.spec(dir).folder, "Mine", "an explicit daily folder wins")

  mdw.setup({ workspace = { root = dir } })
  local ui = require("mdw.ui")
  local saved_choose = ui.choose
  local chose = 0
  ui.choose = function()
    chose = chose + 1
  end
  local created
  create.start({
    root = dir,
    relpath = "from one.md",
    title = "Paris",
    when = stamp,
    confirm = false,
  }, function(written)
    created = written
  end)
  ui.choose = saved_choose
  eq(chose, 0, "one template skips the picker")
  local one = assert(io.open(created, "rb")):read("*a")
  eq(one, "Hello Paris 2020-01-02\n", "a vault template is rendered locally")

  write(dir, "Templates/Stay.md", "Stay {{title}}\n")
  mdw.setup({
    workspace = { root = dir },
    create = { templates = { Trip = "CONFIG {{title}}\n" } },
  })
  ui.choose = function(_, items)
    for _, item in ipairs(items) do
      if item.text == "Trip" then
        item.choose()
        return
      end
    end
    fail("picker did not offer Trip")
  end
  local picked
  create.start({ root = dir, relpath = "from picker.md", title = "Paris", confirm = false }, function(written)
    picked = written
  end)
  local picked_body = assert(io.open(picked, "rb")):read("*a")
  eq(picked_body, "CONFIG Paris\n", "a configured template replaces the file")
  ui.choose = function(_, items)
    eq(items[#items].text, "(blank)", "the picker offers a blank note")
    items[#items].choose()
  end
  local blank
  create.start({ root = dir, relpath = "from blank.md", confirm = false }, function(written)
    blank = written
  end)
  eq(assert(io.open(blank, "rb")):read("*a"), "", "blank skips the template")
  ui.choose = saved_choose

  local log = dir .. "/obsidian.log"
  local script = dir .. "/obsidian"
  local handle = assert(io.open(script, "wb"))
  handle:write(string.format([=[
#!/bin/sh
printf '%%s\n' "$@" >> %q
for arg in "$@"; do
  if [ "$arg" = "templates" ]; then
    printf '%%s\n' Beta Alpha
    exit 0
  fi
done
vault="$PWD"
path=""
for arg in "$@"; do
  case "$arg" in
    path=*) path=${arg#path=} ;;
  esac
done
if [ -n "$vault" ] && [ -n "$path" ]; then
  mkdir -p "$(dirname "$vault/$path")"
  printf 'from cli\n' > "$vault/$path"
fi
]=], log))
  handle:close()
  vim.uv.fs_chmod(script, 493)
  mdw.setup({
    workspace = { root = dir },
    obsidian = { command = script },
  })
  os.remove(log)
  local local_names = require("mdw.templates").names(dir, "local")
  same(local_names, { "Stay", "Trip" }, "local templates come from the vault folder")
  eq(vim.uv.fs_stat(log), nil, "the local backend does not ask the CLI for templates")
  mdw.setup({
    workspace = { root = dir },
    create = { backend = "obsidian" },
    obsidian = { command = script },
  })
  ui.choose = function(_, items)
    same({ items[1].text, items[2].text }, { "Alpha", "Beta" }, "CLI template names are sorted")
    items[1].choose()
  end
  local cli
  create.start({ root = dir, relpath = "from cli choice.md", confirm = false }, function(written)
    cli = written
  end)
  ui.choose = saved_choose
  truthy(cli ~= nil, "the obsidian backend creates from the chosen template")
  local recorded = assert(io.open(log, "rb")):read("*a")
  truthy(recorded:find("templates\n", 1, true) ~= nil, "template names come from the CLI")
  truthy(recorded:find("template=Alpha", 1, true) ~= nil, "the chosen template is passed to create")
  eq(assert(io.open(cli, "rb")):read("*a"), "from cli\n", "the CLI writes the obsidian note")
  mdw.setup({
    workspace = { root = dir },
    obsidian = { command = script },
  })
  local adhoc
  create.start({
    root = dir,
    relpath = "adhoc.md",
    template = "Travel",
    backend = "obsidian",
    confirm = false,
  }, function(written)
    adhoc = written
  end)
  eq(require("mdw.config").get().create.backend, "local", "one command does not change the backend")
  truthy(adhoc ~= nil, "backend=obsidian creates through the CLI")
  mdw.setup({
    workspace = { root = dir },
    create = { backend = "obsidian" },
    obsidian = { command = dir .. "/missing-obsidian" },
  })
  local missing
  create.start({ root = dir, relpath = "missing cli.md", confirm = false }, function(_, err)
    missing = err
  end)
  truthy(missing ~= nil and missing:find("not found", 1, true) ~= nil, "a missing CLI is reported")
end)

add("lists, images, and formatting", function()
  local dir = tmp()
  local note = write(dir, "note.md", "task\n")
  local mdw = require("mdw")
  local script = dir .. "/rumdl"
  local handle = assert(io.open(script, "wb"))
  handle:write([[
#!/bin/sh
mode="${MDW_RUMDL_MODE:-format}"
if [ "$mode" = "fail" ]; then
  echo 'rumdl failed' >&2
  exit 1
fi
if [ "$mode" = "check" ]; then
  printf '%s\n' '[{"line":2,"column":3,"rule":"MD018","message":"space","severity":"warning"}]'
  exit 1
fi
printf '%s\n' '# Formatted'
]])
  handle:close()
  vim.uv.fs_chmod(script, 493)
  local clip = dir .. "/clip"
  handle = assert(io.open(clip, "wb"))
  handle:write("#!/bin/sh\nprintf 'png-bytes'\n")
  handle:close()
  vim.uv.fs_chmod(clip, 493)
  local clip_fail = dir .. "/clip-fail"
  handle = assert(io.open(clip_fail, "wb"))
  handle:write("#!/bin/sh\necho 'no image' >&2\nexit 1\n")
  handle:close()
  vim.uv.fs_chmod(clip_fail, 493)

  mdw.setup({
    workspace = { root = dir },
    format = { command = script, format_on_save = false },
    edit = { clipboard = { clip } },
  })
  vim.cmd.edit(vim.fn.fnameescape(note))
  eq(vim.fn.maparg("<C-8>", "n"), "", "list keys are unset until configured")
  local lists = require("mdw.lists")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "- alpha" })
  lists.continue({ row = 1, col = 7, insert = true })
  same(vim.api.nvim_buf_get_lines(0, 0, 2, false), { "- alpha", "- " }, "enter continues a bullet")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "- [x] done" })
  lists.continue({ row = 1, col = 10, insert = true })
  eq(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1], "- [ ] ", "a continued checkbox is unchecked")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "1. one", "2. two" })
  lists.continue({ row = 1, col = 6, insert = true })
  same(vim.api.nvim_buf_get_lines(0, 0, 3, false), { "1. one", "2. ", "3. two" }, "enter renumbers the following item")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "- parent", "  - child" })
  lists.continue({ row = 2, col = 10, insert = true })
  eq(vim.api.nvim_buf_get_lines(0, 2, 3, false)[1], "  - ", "a continued nested item stays nested")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "- parent", "  - " })
  vim.api.nvim_win_set_cursor(0, { 2, 4 })
  lists.continue({ row = 2, col = 4, insert = true })
  eq(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1], "- ", "an empty nested item unnests")
  lists.continue({ row = 2, col = 2, insert = true })
  eq(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1], "", "an empty top-level item becomes a blank line")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "- hello" })
  lists.continue({ row = 1, col = 5, insert = true })
  same(vim.api.nvim_buf_get_lines(0, 0, 2, false), { "- hel", "- lo" }, "enter splits the item at the cursor")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "1. a", "2. b", "- c", "* d", "+ e", "plain" })
  lists.nest(2, 2)
  same(vim.api.nvim_buf_get_lines(0, 0, 2, false), { "1. a", "  1. b" }, "nesting an ordered item starts a child at 1")
  lists.unnest(2, 2)
  same(vim.api.nvim_buf_get_lines(0, 0, 2, false), { "1. a", "2. b" }, "unnesting rejoins the numbered list")
  lists.unnest(1, 1)
  eq(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1], "1. a", "a top-level item does not lose its marker")
  lists.nest(3, 5)
  same(vim.api.nvim_buf_get_lines(0, 2, 5, false), { "  - c", "  * d", "  + e" }, "nest keeps the bullet marker")
  vim.api.nvim_win_set_cursor(0, { 6, 0 })
  lists.check(6, 3)
  same(vim.api.nvim_buf_get_lines(0, 2, 6, false), {
    "  - [ ] c",
    "  * [ ] d",
    "  + [ ] e",
    "plain",
  }, "check adds a box on list items and leaves prose")
  lists.check(3, 5)
  same(vim.api.nvim_buf_get_lines(0, 2, 5, false), {
    "  - [x] c",
    "  * [x] d",
    "  + [x] e",
  }, "check marks an empty box")
  lists.check(4, 4)
  eq(vim.api.nvim_buf_get_lines(0, 3, 4, false)[1], "  * [ ] d", "check clears a marked box")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "```", "- [ ] hidden", "```" })
  lists.check(2, 2)
  lists.nest(2, 2)
  eq(vim.api.nvim_buf_get_lines(0, 1, 2, false)[1], "- [ ] hidden", "fenced list text stays unchanged")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "- a", "- [X] b" })
  vim.api.nvim_win_set_cursor(0, { 1, 2 })
  vim.cmd("1,2Mdw list check")
  same(vim.api.nvim_buf_get_lines(0, 0, 2, false), { "- [ ] a", "- [ ] b" }, "the list command toggles a range")
  eq(vim.api.nvim_win_get_cursor(0)[2], 6, "the cursor stays on the item text")

  local edit = require("mdw.edit")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "" })
  local pasted = edit.paste_image()
  truthy(pasted ~= nil, "clipboard image is saved")
  eq(vim.api.nvim_get_current_line(), "![](assets/image.png)", "image link is inserted")
  local first = assert(io.open(dir .. "/assets/image.png", "rb")):read("*a")
  eq(first, "png-bytes", "image bytes are stored")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "" })
  edit.paste_image()
  truthy(vim.uv.fs_stat(dir .. "/assets/image-2.png") ~= nil, "a second paste uses a new name")
  eq(assert(io.open(dir .. "/assets/image.png", "rb")):read("*a"), "png-bytes", "the first image is kept")
  mdw.setup({
    workspace = { root = dir },
    format = { command = script },
    edit = { clipboard = { clip_fail } },
  })
  vim.bo.modified = false
  vim.cmd.edit(vim.fn.fnameescape(note))
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "keep" })
  local failed = edit.paste_image()
  eq(failed, nil, "a clipboard failure pastes nothing")
  eq(vim.api.nvim_get_current_line(), "keep", "a clipboard failure leaves the line")

  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "#Title" })
  local formatted = require("mdw.format").format()
  eq(formatted, true, "format succeeds")
  eq(vim.api.nvim_get_current_line(), "# Formatted", "format replaces the buffer")
  vim.env.MDW_RUMDL_MODE = "fail"
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "#Title" })
  local broken = require("mdw.format").format()
  eq(broken, nil, "format failure is reported")
  eq(vim.api.nvim_get_current_line(), "#Title", "format failure leaves the buffer")
  vim.env.MDW_RUMDL_MODE = nil
  local formatter = require("mdw.format")
  local saved_run = formatter.run
  formatter.run = function()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "edited during format" })
    return { code = 0, stdout = "# Formatted\n", stderr = "" }
  end
  local stale = formatter.format()
  eq(stale, nil, "a newer edit is not overwritten")
  eq(vim.api.nvim_get_current_line(), "edited during format", "the newer text stays")
  formatter.run = function()
    return {
      code = 1,
      stdout = '[{"line":2,"column":3,"rule":"MD018","message":"space","severity":"warning"}]',
      stderr = "",
    }
  end
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { "# Title", "body" })
  eq(formatter.lint(), true, "lint accepts rumdl json")
  local diagnostics = vim.diagnostic.get(0, { namespace = vim.api.nvim_create_namespace("mdw-rumdl") })
  eq(diagnostics[1].lnum, 1, "diagnostic line")
  eq(diagnostics[1].col, 2, "diagnostic column")
  formatter.run = saved_run
  mdw.setup({
    workspace = { root = dir },
    format = { command = script, lint = false },
  })
  vim.bo.modified = false
  vim.cmd.edit(vim.fn.fnameescape(note))
  eq(require("mdw.format").lint(), true, "disabled lint still returns")
  eq(#vim.diagnostic.get(0, { namespace = vim.api.nvim_create_namespace("mdw-rumdl") }), 0, "disabled lint clears diagnostics")

  mdw.setup({ workspace = { root = dir }, lsp = { rename = true } })
  local renamed = require("mdw.refactor").rename(dir, "note.md", "other.md")
  eq(renamed, nil, "lsp-owned rename does not run")
  truthy(vim.uv.fs_stat(note) ~= nil, "lsp-owned rename leaves the file")

  mdw.setup({ workspace = { root = dir }, render = { enabled = true } })
  local health = require("mdw.health").collect()
  eq(health.render, true, "render option is reported")
  eq(health.render_ready, false, "missing render-markdown is not marked ready")
  truthy(pcall(require("mdw.health").check), "health still runs without render-markdown")
end)

add("graph config defaults, validation, and keymap idempotency", function()
  local mdw = require("mdw")
  local config = require("mdw.config")
  local graph = require("mdw.graph")

  local function leader_lhs(suffix)
    return (vim.g.mapleader or "\\") .. suffix
  end
  local function has_nmap(lhs)
    local info = vim.fn.maparg(lhs, "n", false, true)
    return type(info) == "table" and info.lhs ~= nil
  end

  local defaults = config.defaults().graph
  eq(defaults.enabled, false, "graph defaults disabled")
  eq(defaults.command, nil, "graph command defaults nil")
  eq(defaults.maps.open, "<leader>mG", "graph open map default")
  eq(defaults.maps.local_graph, nil, "graph local map default")
  eq(defaults.window.width, 0.9, "graph window width default")
  eq(defaults.window.height, 0.9, "graph window height default")
  eq(defaults.window.border, "rounded", "graph window border default")
  eq(defaults.defaults.depth, 1, "graph defaults depth")
  eq(defaults.install.repo, "lmdevv/mdw.nvim", "graph install repo default")
  eq(defaults.install.tag, nil, "graph install tag default")

  mdw.setup({})
  eq(has_nmap(leader_lhs("mG")), false, "disabled graph maps no keys")

  mdw.setup({ graph = { enabled = true } })
  eq(has_nmap(leader_lhs("mG")), true, "enabled graph maps <leader>mG")
  local first_au = #vim.api.nvim_get_autocmds({ group = "mdw_graph" })
  mdw.setup({ graph = { enabled = true } })
  eq(#vim.api.nvim_get_autocmds({ group = "mdw_graph" }), first_au, "graph setup autocmds are idempotent")
  eq(has_nmap(leader_lhs("mG")), true, "second setup preserves <leader>mG")

  mdw.setup({
    graph = {
      enabled = true,
      maps = { open = false, local_graph = "<leader>ml" },
      window = { width = 80, height = 24, border = { "a", "b", "c", "d", "e", "f", "g", "h" } },
      defaults = { depth = 3, tags = true, orphans = false },
      install = { repo = "example/repo", tag = "v0.2.0" },
    },
  })
  eq(config.get().graph.maps.open, nil, "maps.open = false disables open map")
  eq(config.get().graph.maps.local_graph, "<leader>ml", "maps.local_graph is stored")
  eq(has_nmap(leader_lhs("mG")), false, "disabling open map removes <leader>mG")
  eq(has_nmap(leader_lhs("ml")), true, "local_graph map is installed")
  eq(config.get().graph.window.width, 80, "integer window width is accepted")
  eq(config.get().graph.defaults.depth, 3, "custom default depth is stored")
  eq(config.get().graph.install.tag, "v0.2.0", "custom install tag is stored")

  mdw.setup({ graph = { enabled = false } })
  eq(has_nmap(leader_lhs("ml")), false, "disabling graph cleans up previous keymaps")
  eq(has_nmap(leader_lhs("mG")), false, "disabled graph leaves <leader>mG unmapped")

  mdw.setup({ graph = { enabled = true, maps = { open = "" } } })
  eq(config.get().graph.maps.open, nil, "empty string map disables open map")
  eq(has_nmap(leader_lhs("mG")), false, "empty string map does not bind <leader>mG")

  local bad_configs = {
    { graph = "nope" },
    { graph = { enabled = "yes" } },
    { graph = { command = 42 } },
    { graph = { maps = "bad" } },
    { graph = { maps = { open = 123 } } },
    { graph = { maps = { local_graph = {} } } },
    { graph = { window = { width = 0 } } },
    { graph = { window = { width = 1.5 } } },
    { graph = { window = { width = 9 } } },
    { graph = { window = { width = 12.5 } } },
    { graph = { window = { height = -0.5 } } },
    { graph = { window = { border = 10 } } },
    { graph = { defaults = { depth = 0 } } },
    { graph = { defaults = { depth = 6 } } },
    { graph = { defaults = { depth = 2.5 } } },
    { graph = { defaults = { tags = "true" } } },
    { graph = { defaults = { orphans = 0 } } },
    { graph = { install = { repo = "" } } },
    { graph = { install = { tag = 99 } } },
  }
  for idx, bad in ipairs(bad_configs) do
    eq(pcall(mdw.setup, bad), false, "invalid graph config #" .. idx .. " is rejected")
  end

  eq(graph.platform_target({ sysname = "Linux", machine = "x86_64" }), "x86_64-linux", "linux x86_64 target")
  eq(graph.platform_target({ sysname = "Linux", machine = "aarch64" }), "aarch64-linux", "linux aarch64 target")
  eq(graph.platform_target({ sysname = "Darwin", machine = "arm64" }), "aarch64-darwin", "darwin arm64 target")
  eq(graph.platform_target({ sysname = "Darwin", machine = "x86_64" }), "x86_64-darwin", "darwin x86_64 target")
  eq(graph.platform_target({ sysname = "Windows_NT", machine = "x86_64" }), nil, "unsupported target returns nil")

  mdw.setup({})
end)

add("graph root precedence and argv generation", function()
  local mdw = require("mdw")
  local graph = require("mdw.graph")
  local workspace = require("mdw.workspace")

  local outer = tmp()
  git_init(outer)
  local vault = outer .. "/vault"
  vim.fn.mkdir(vault .. "/.obsidian", "p")
  local vault_note = write(vault, "notes/a.md", "# A\n")
  local outer_note = write(outer, "top.md", "# Top\n")

  mdw.setup({})
  vim.cmd.edit(vim.fn.fnameescape(vault_note))
  eq(graph.root(0), workspace.normalize(vault), "nested .obsidian vault wins over outer git root")

  mdw.setup({ workspace = { root = outer } })
  eq(graph.root(0), workspace.normalize(outer), "pinned workspace.root wins over .obsidian vault")

  mdw.setup({})
  vim.cmd.edit(vim.fn.fnameescape(outer_note))
  eq(graph.root(0), workspace.normalize(outer), "git root is used outside an .obsidian vault")

  mdw.setup({
    notes = { extensions = { "md", "mdx" } },
    graph = {
      defaults = {
        depth = 1,
        tags = true,
        folders = false,
        orphans = false,
        arrows = true,
      },
    },
  })
  same(
    graph.argv("/vault", { bin = "/bin/mdw-graph", ipc = "/tmp/g.sock", relpath = "notes/a.md" }),
    {
      "/bin/mdw-graph",
      "/vault",
      "--ipc",
      "/tmp/g.sock",
      "--extensions",
      "md,mdx",
      "--tags",
      "--no-folders",
      "--no-orphans",
      "--arrows",
      "--select",
      "notes/a.md",
    },
    "global argv includes ipc, extensions, default toggles, and --select"
  )
  same(
    graph.argv("/vault", { bin = "/bin/mdw-graph", ipc = "/tmp/g.sock", scope = "local", relpath = "notes/a.md", depth = 3 }),
    {
      "/bin/mdw-graph",
      "/vault",
      "--ipc",
      "/tmp/g.sock",
      "--extensions",
      "md,mdx",
      "--tags",
      "--no-folders",
      "--no-orphans",
      "--arrows",
      "--local",
      "notes/a.md",
      "--depth",
      "3",
    },
    "local argv includes --local and --depth"
  )

  mdw.setup({})
end)

add("graph unix socket IPC round-trip and session lifecycle", function()
  local mdw = require("mdw")
  local graph = require("mdw.graph")
  local ui = require("mdw.ui")
  local workspace = require("mdw.workspace")

  local dir = tmp()
  local note_a = write(dir, "a.md", "# A\n\n[[b]]\n")
  local note_b = write(dir, "b.md", "line 1\nline 2\nline 3\nline 4\nline 5\n")
  local note_c = write(dir, "sub/c.md", "one\ntwo\nthree\n")

  local argv_log = dir .. "/argv.log"
  local fake_bin = dir .. "/fake-mdw-graph"
  local handle = assert(io.open(fake_bin, "wb"))
  handle:write(string.format([=[#!/bin/sh
printf '%%s\n' "$@" > %q
sleep 30
]=], argv_log))
  handle:close()
  vim.uv.fs_chmod(fake_bin, 493)

  mdw.setup({
    workspace = { root = dir },
    graph = {
      enabled = true,
      command = fake_bin,
    },
  })
  vim.cmd("silent! only")
  vim.cmd.edit(vim.fn.fnameescape(note_a))
  local origin_win = vim.api.nvim_get_current_win()

  local bin, src = graph.binary()
  eq(bin, workspace.normalize(fake_bin), "configured graph command is resolved")
  eq(src, "config", "configured graph command source")

  local opened, open_err = graph.toggle()
  eq(open_err, nil, "graph.toggle starts cleanly")
  eq(opened, true, "graph.toggle returns true")

  local st = graph.state()
  eq(st.state, "visible", "session enters visible state")
  truthy(st.win and vim.api.nvim_win_is_valid(st.win), "floating window is open")
  eq(vim.api.nvim_win_get_config(st.win).relative, "editor", "graph window is an editor float")
  truthy(st.buf and vim.api.nvim_buf_is_valid(st.buf), "terminal buffer is valid")
  truthy(st.sock_path and vim.uv.fs_stat(st.sock_path) ~= nil, "unix socket file is created")

  local esc_mapped = false
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(st.buf, "t")) do
    if km.lhs == "<Esc>" and km.rhs == "<Esc>" and km.nowait == 1 then
      esc_mapped = true
    end
  end
  eq(esc_mapped, true, "buffer-local <Esc> terminal map forwards Esc to TUI")

  local argv_written = vim.wait(2000, function()
    local stat = vim.uv.fs_stat(argv_log)
    return stat ~= nil and stat.size > 0
  end, 20)
  truthy(argv_written, "fake mdw-graph process ran and recorded argv")
  local argv_text = assert(io.open(argv_log, "rb")):read("*a")
  truthy(argv_text:find("--ipc\n" .. st.sock_path, 1, true) ~= nil, "argv passes --ipc socket path")
  truthy(argv_text:find("--select\na.md", 1, true) ~= nil, "argv selects current note")

  local client = vim.uv.new_pipe(false)
  local connected = false
  local received = {}
  local recv_buf = ""
  client:connect(st.sock_path, function(err)
    if err then
      return
    end
    connected = true
    client:read_start(function(rerr, chunk)
      if rerr or not chunk then
        return
      end
      recv_buf = recv_buf .. chunk
      while true do
        local nl = recv_buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = vim.trim(recv_buf:sub(1, nl - 1))
        recv_buf = recv_buf:sub(nl + 1)
        if line ~= "" then
          local ok, decoded = pcall(vim.json.decode, line)
          if ok and type(decoded) == "table" then
            received[#received + 1] = decoded
          end
        end
      end
    end)
  end)
  truthy(vim.wait(2000, function()
    return connected
  end, 10), "IPC client connects to Neovim unix socket")

  client:write(vim.json.encode({ type = "ready", root = dir, nodes = 3, edges = 1 }) .. "\n")
  truthy(vim.wait(2000, function()
    return graph.state().ready == true
  end, 10), "ready IPC message updates session state")

  client:write(vim.json.encode({ type = "open_note", path = note_b, line = 4, mode = "edit" }) .. "\n")
  truthy(vim.wait(2000, function()
    return graph.state().state == "hidden"
      and workspace.normalize(vim.api.nvim_buf_get_name(0)) == workspace.normalize(note_b)
  end, 10), "open_note hides float and opens target note in origin window")
  eq(vim.api.nvim_get_current_win(), origin_win, "open_note edit uses origin window")
  eq(vim.api.nvim_win_get_cursor(0)[1], 4, "open_note jumps to requested line")

  local first_job = st.job_id
  local first_buf = st.buf
  eq(graph.toggle(), true, "re-toggling hidden graph reopens float")
  eq(graph.state().state, "visible", "session becomes visible again")
  eq(graph.state().job_id, first_job, "re-toggle reuses running process")
  eq(graph.state().buf, first_buf, "re-toggle reuses terminal buffer")
  truthy(vim.wait(2000, function()
    return #received >= 1
  end, 10), "re-toggle sends focus command to connected client")
  eq(received[1].type, "focus", "focus command type")
  eq(received[1].path, workspace.normalize(note_b), "focus command targets current note")

  local wins_before = #vim.api.nvim_tabpage_list_wins(0)
  client:write(vim.json.encode({ type = "open_note", path = note_c, line = 2, mode = "vsplit" }) .. "\n")
  truthy(vim.wait(2000, function()
    return graph.state().state == "hidden"
      and workspace.normalize(vim.api.nvim_buf_get_name(0)) == workspace.normalize(note_c)
  end, 10), "open_note vsplit opens target note")
  eq(#vim.api.nvim_tabpage_list_wins(0), wins_before, "vsplit adds one normal window as float closes")
  eq(vim.api.nvim_win_get_cursor(0)[1], 2, "open_note vsplit jumps to requested line")

  eq(graph.open_local(2), true, "open_local reopens graph in local mode")
  eq(graph.state().state, "visible", "open_local shows float")
  eq(graph.state().job_id, first_job, "open_local reuses running process")
  truthy(vim.wait(2000, function()
    return #received >= 2
  end, 10), "open_local sends local command to connected client")
  eq(received[2].type, "local", "local command type")
  eq(received[2].path, workspace.normalize(note_c), "local command targets current note")
  eq(received[2].depth, 2, "local command includes depth")

  local saved_confirm = ui.confirm
  ui.confirm = function()
    return true
  end
  client:write(
    vim.json.encode({
      type = "open_unresolved",
      key = "unresolved:fresh note",
      title = "Fresh Note",
      source = "sub/c.md",
      mode = "edit",
    }) .. "\n"
  )
  local created_path = workspace.normalize(dir .. "/sub/Fresh Note.md")
  truthy(vim.wait(2000, function()
    return vim.uv.fs_stat(created_path) ~= nil
      and workspace.normalize(vim.api.nvim_buf_get_name(0)) == created_path
  end, 10), "open_unresolved creates and opens the proposed note")
  ui.confirm = saved_confirm
  truthy(vim.wait(2000, function()
    return #received >= 3 and received[3].type == "rescan"
  end, 10), "creating an unresolved note sends rescan to graph")

  local sock_path = st.sock_path
  vim.cmd("Mdw graph close")
  eq(graph.state().state, "stopped", ":Mdw graph close stops session")
  eq(vim.api.nvim_buf_is_valid(first_buf), false, "closing graph wipes terminal buffer")
  eq(vim.uv.fs_stat(sock_path), nil, "closing graph unlinks socket file")
  pcall(function()
    if not client:is_closing() then
      client:close()
    end
  end)

  vim.cmd("silent! only")
  mdw.setup({})
end)

add("health check reports graph status", function()
  local mdw = require("mdw")
  local health = require("mdw.health")

  local dir = tmp()
  write(dir, "note.md", "# Note\n")
  local fake_bin = dir .. "/mdw-graph"
  local handle = assert(io.open(fake_bin, "wb"))
  handle:write("#!/bin/sh\nexit 0\n")
  handle:close()
  vim.uv.fs_chmod(fake_bin, 493)

  local function capture_health()
    local events = {}
    local saved = {
      start = vim.health.start,
      ok = vim.health.ok,
      warn = vim.health.warn,
      error = vim.health.error,
      info = vim.health.info,
    }
    for kind, _ in pairs(saved) do
      vim.health[kind] = function(msg)
        events[#events + 1] = { kind = kind, msg = msg }
      end
    end
    local report = health.check()
    for kind, fn in pairs(saved) do
      vim.health[kind] = fn
    end
    return report, events
  end

  local function has_event(events, kind, needle)
    for _, ev in ipairs(events) do
      if ev.kind == kind and type(ev.msg) == "string" and ev.msg:find(needle, 1, true) then
        return true
      end
    end
    return false
  end

  mdw.setup({ workspace = { root = dir }, graph = { enabled = false, command = dir .. "/missing-graph" } })
  local r1, e1 = capture_health()
  eq(r1.graph_enabled, false, "health collects graph_enabled=false")
  eq(r1.graph_binary, nil, "health collects missing graph_binary")
  truthy(has_event(e1, "info", "graph view is off"), "disabled + missing logs info")

  mdw.setup({ workspace = { root = dir }, graph = { enabled = false, command = fake_bin } })
  local r2, e2 = capture_health()
  eq(r2.graph_enabled, false, "health collects graph_enabled=false with binary")
  truthy(r2.graph_binary ~= nil, "health collects graph_binary when present")
  eq(r2.graph_source, "config", "health collects graph_source")
  truthy(has_event(e2, "info", "graph.enabled is off"), "disabled + available logs info")

  mdw.setup({ workspace = { root = dir }, graph = { enabled = true, command = dir .. "/missing-graph" } })
  local r3, e3 = capture_health()
  eq(r3.graph_enabled, true, "health collects graph_enabled=true")
  eq(r3.graph_binary, nil, "health collects missing binary when enabled")
  truthy(has_event(e3, "warn", ":mdw graph install"), "enabled + missing logs warn")

  mdw.setup({ workspace = { root = dir }, graph = { enabled = true, command = fake_bin } })
  local r4, e4 = capture_health()
  eq(r4.graph_enabled, true, "health collects enabled + available")
  truthy(r4.graph_binary ~= nil, "health collects available binary")
  truthy(has_event(e4, "ok", "mdw-graph is available"), "enabled + available logs ok")

  mdw.setup({})
end)

add("graph workspace eligibility blocks codebases and allows vaults", function()
  local mdw = require("mdw")
  local config = require("mdw.config")
  local graph = require("mdw.graph")

  eq(config.defaults().graph.workspaces, "vault", "graph.workspaces defaults to vault")
  local bad_ok = pcall(mdw.setup, { graph = { workspaces = "nope" } })
  eq(bad_ok, false, "invalid graph.workspaces is rejected")

  mdw.setup({ graph = { enabled = true } })

  -- 1. Pure Markdown vault is eligible.
  local md_vault = tmp()
  write(md_vault, "Welcome.md", "# Welcome\n\n[[Notes]]\n")
  write(md_vault, "Notes.md", "# Notes\n")
  write(md_vault, "assets/pic.png", "png")
  local ok_md, err_md, kind_md = graph.eligible(md_vault)
  eq(ok_md, true, "pure markdown vault is eligible")
  eq(err_md, nil, "no error for pure markdown vault")
  eq(kind_md, "markdown", "pure markdown vault kind")

  -- 2. Obsidian vault is always eligible, even with codebase markers present.
  local obs_vault = tmp()
  vim.fn.mkdir(obs_vault .. "/.obsidian", "p")
  write(obs_vault, "flake.nix", "{}\n")
  write(obs_vault, "Index.md", "# Index\n")
  local ok_obs, err_obs, kind_obs = graph.eligible(obs_vault)
  eq(ok_obs, true, "obsidian vault is eligible even with flake.nix")
  eq(err_obs, nil, "no error for obsidian vault")
  eq(kind_obs, "obsidian", "obsidian vault kind")

  -- 3. Codebase with marker (Cargo.toml / flake.nix) is rejected.
  local rust_repo = tmp()
  write(rust_repo, "Cargo.toml", "[package]\nname = 'app'\n")
  write(rust_repo, "README.md", "# App\n")
  local ok_code, err_code, kind_code = graph.eligible(rust_repo)
  eq(ok_code, false, "codebase with Cargo.toml is rejected")
  truthy(err_code and err_code:find("Cargo.toml", 1, true) ~= nil, "rejection names marker")
  eq(kind_code, "codebase", "codebase kind")

  -- Force override and policy="any" both allow opening on a codebase.
  local ok_force, err_force, kind_force = graph.eligible(rust_repo, { force = true })
  eq(ok_force, true, "force override allows codebase")
  eq(err_force, nil, "no error with force")
  eq(kind_force, "any", "force kind")

  -- 4. Codebase without marker files but with source files is rejected.
  local lua_dir = tmp()
  write(lua_dir, "README.md", "# Scripts\n")
  write(lua_dir, "src/init.lua", "return {}\n")
  write(lua_dir, "src/util.lua", "return {}\n")
  local ok_src, _, kind_src = graph.eligible(lua_dir)
  eq(ok_src, false, "source code directory is rejected")
  eq(kind_src, "codebase", "mixed code dir kind")

  -- 5. Empty directory with no notes is rejected.
  local empty_dir = tmp()
  local ok_empty, _, kind_empty = graph.eligible(empty_dir)
  eq(ok_empty, false, "empty directory is rejected")
  eq(kind_empty, "no-notes", "empty dir kind")

  -- 6. Strict obsidian policy rejects plain Markdown folder, allows .obsidian.
  mdw.setup({ graph = { enabled = true, workspaces = "obsidian" } })
  local ok_plain_strict, _, kind_plain_strict = graph.eligible(md_vault)
  eq(ok_plain_strict, false, "obsidian policy rejects plain markdown folder")
  eq(kind_plain_strict, "not-obsidian", "not-obsidian kind")
  local ok_obs_strict = graph.eligible(obs_vault)
  eq(ok_obs_strict, true, "obsidian policy allows .obsidian vault")

  -- 7. graph.open() rejects codebase before spawning any process.
  mdw.setup({ graph = { enabled = true, workspaces = "vault", command = rust_repo .. "/missing" } })
  local opened, open_err = graph.open({ root = rust_repo, no_prompt = true })
  eq(opened, nil, "graph.open refuses codebase")
  truthy(open_err and open_err:find("Cargo.toml", 1, true) ~= nil, "graph.open reports codebase marker")

  mdw.setup({})
end)

add("live preview config defaults, validation, and completion", function()
  local mdw = require("mdw")
  local config = require("mdw.config")
  mdw.setup({})
  local cfg = config.get()
  eq(cfg.preview.backend, "live", "default preview backend is live")
  eq(cfg.preview.live.host, "127.0.0.1", "default live host is loopback")
  eq(cfg.preview.live.port, 0, "default live port is ephemeral 0")
  eq(cfg.preview.live.open, true, "default live open is true")
  eq(cfg.preview.live.sync_scroll, true, "default live sync_scroll is true")
  eq(cfg.preview.live.follow_buffer, true, "default live follow_buffer is true")
  eq(cfg.preview.live.debounce_ms, 40, "default live debounce_ms is 40")
  eq(cfg.preview.live.theme, "auto", "default live theme is auto")

  mdw.setup({
    preview = {
      backend = "live",
      live = {
        host = "127.0.0.1",
        port = 8123,
        open = false,
        sync_scroll = false,
        follow_buffer = false,
        debounce_ms = 15,
        theme = "dark",
      },
    },
  })
  cfg = config.get()
  eq(cfg.preview.backend, "live", "live backend is accepted")
  eq(cfg.preview.live.port, 8123, "custom live port is stored")
  eq(cfg.preview.live.open, false, "custom live open is stored")
  eq(cfg.preview.live.sync_scroll, false, "custom live sync_scroll is stored")
  eq(cfg.preview.live.follow_buffer, false, "custom live follow_buffer is stored")
  eq(cfg.preview.live.debounce_ms, 15, "custom live debounce_ms is stored")
  eq(cfg.preview.live.theme, "dark", "custom live theme is stored")

  eq(pcall(mdw.setup, { preview = { live = "bad" } }), false, "preview.live must be a table")
  eq(pcall(mdw.setup, { preview = { live = { host = "" } } }), false, "preview.live.host cannot be empty")
  eq(pcall(mdw.setup, { preview = { live = { host = "0.0.0.0" } } }), false, "non-loopback host rejected")
  eq(pcall(mdw.setup, { preview = { live = { host = "localhost" } } }), true, "localhost host accepted")
  eq(pcall(mdw.setup, { preview = { live = { host = "::1" } } }), true, "IPv6 loopback host accepted")
  eq(pcall(mdw.setup, { preview = { live = { port = -1 } } }), false, "negative port rejected")
  eq(pcall(mdw.setup, { preview = { live = { port = 70000 } } }), false, "port > 65535 rejected")
  eq(pcall(mdw.setup, { preview = { live = { port = 12.5 } } }), false, "non-integer port rejected")
  eq(pcall(mdw.setup, { preview = { live = { open = "yes" } } }), false, "non-boolean open rejected")
  eq(pcall(mdw.setup, { preview = { live = { sync_scroll = 1 } } }), false, "non-boolean sync_scroll rejected")
  eq(pcall(mdw.setup, { preview = { live = { follow_buffer = 0 } } }), false, "non-boolean follow_buffer rejected")
  eq(pcall(mdw.setup, { preview = { live = { debounce_ms = -5 } } }), false, "negative debounce_ms rejected")
  eq(pcall(mdw.setup, { preview = { live = { theme = "solarized" } } }), false, "invalid theme rejected")

  same(vim.fn.getcompletion("Mdw preview l", "cmdline"), { "live" }, "live backend completes")
  same(vim.fn.getcompletion("Mdw preview s", "cmdline"), { "stop" }, "preview stop completes")
  same(
    vim.fn.getcompletion("Mdw preview live ", "cmdline"),
    { "stop", "toggle", "url" },
    "preview live subcommands complete"
  )
  mdw.setup({})
end)

add("live_http parses requests, formats responses, SSE, URL decode, and MIME", function()
  local http = require("mdw.live_http")

  eq(http.parse_request("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n").status, "incomplete", "missing CRLFCRLF is incomplete")

  local get_req = http.parse_request("GET /api/state?foo=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Test: val\r\n\r\n")
  eq(get_req.status, "ok", "valid GET parses")
  eq(get_req.method, "GET", "method parsed")
  eq(get_req.path, "/api/state", "path split from query")
  eq(get_req.query, "foo=1", "query parsed")
  eq(get_req.headers["host"], "127.0.0.1", "headers lowercased")
  eq(get_req.headers["x-test"], "val", "custom header lowercased")
  eq(get_req.body, "", "GET body empty")

  local body = '{"line":12}'
  local partial_post = "POST /api/jump HTTP/1.1\r\nContent-Length: " .. #body .. "\r\n\r\n" .. body:sub(1, 5)
  eq(http.parse_request(partial_post).status, "incomplete", "partial POST body is incomplete")
  local full_post = partial_post .. body:sub(6) .. "EXTRA"
  local parsed_post = http.parse_request(full_post)
  eq(parsed_post.status, "ok", "full POST body parses")
  eq(parsed_post.body, body, "POST body matches Content-Length")
  eq(parsed_post.consumed, #full_post - 5, "consumed tracks exact request length")

  local bad_line = http.parse_request("BADREQUEST\r\n\r\n")
  eq(bad_line.status, "error", "malformed request line errors")
  eq(bad_line.code, 400, "malformed request returns 400")

  local huge = http.parse_request(string.rep("A", 1024 * 1024 + 10))
  eq(huge.status, "error", "oversized request errors")
  eq(huge.code, 413, "oversized request returns 413")

  local chunked = http.parse_request("POST /api/jump HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n")
  eq(chunked.status, "error", "chunked transfer encoding rejected")
  eq(chunked.code, 501, "chunked transfer encoding returns 501")

  local dup_cl = http.parse_request("POST /api/jump HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\nhello")
  eq(dup_cl.status, "error", "conflicting Content-Length rejected")
  eq(dup_cl.code, 400, "conflicting Content-Length returns 400")

  local resp = http.format_response(200, "OK", { ["Content-Type"] = "text/plain" }, "hello")
  truthy(resp:find("HTTP/1.1 200 OK\r\n", 1, true) == 1, "response status line")
  truthy(resp:find("Content-Length: 5\r\n", 1, true) ~= nil, "response sets Content-Length")
  truthy(resp:find("Connection: close\r\n", 1, true) ~= nil, "response defaults Connection: close")
  truthy(resp:sub(-9) == "\r\n\r\nhello", "response separates headers and body")

  local sse_hdrs = http.format_sse_headers()
  truthy(sse_hdrs:find("text/event-stream; charset=utf-8", 1, true) ~= nil, "SSE content-type")
  truthy(sse_hdrs:find("Cache-Control: no-cache", 1, true) ~= nil, "SSE cache-control")
  truthy(sse_hdrs:find("Connection: keep-alive", 1, true) ~= nil, "SSE keep-alive")
  truthy(sse_hdrs:find("X-Accel-Buffering: no", 1, true) ~= nil, "SSE X-Accel-Buffering")

  local frame = http.format_sse("update", "line1\nline2")
  eq(frame, "event: update\ndata: line1\ndata: line2\n\n", "multi-line SSE frame formatted safely")

  eq(http.url_decode("assets/my%20pic%2B1.png"), "assets/my pic+1.png", "url_decode decodes percent sequences")
  eq(http.mime_type("assets/a.PNG"), "image/png", "case-insensitive png MIME")
  eq(http.mime_type("icon.svg"), "image/svg+xml", "svg MIME")
  eq(http.mime_type("data.json"), "application/json; charset=utf-8", "json MIME")
  eq(http.mime_type("blob.unknown"), "application/octet-stream", "unknown MIME fallback")
end)

add("live_render maps source lines, Markdown features, assets, wikilinks, and XSS", function()
  local render = require("mdw.live_render")
  local dir = tmp()
  write(dir, "assets/welcome.png", "PNGDATA")

  local md = [=[
---
title: "Live <Demo>"
tags: [one, two]
---

# Intro

## Intro

Paragraph with **bold**, *italic*, ~~strike~~, ==mark==, `<code>`, and #my/tag. ^p1

> [!TIP] Pro Tip
> Inside callout with [[Known|Custom Label]] and [[MissingNote]] and [ext](https://example.com) and [bad](javascript:alert(1)).

> Plain quote

- parent item
  - [x] done child
  - [ ] todo child
1. ordered one

| Col A | Col B |
| :--- | ---: |
| left | right |

```lua
local x = "<script>alert(1)</script>"
```

---

![Logo](assets/welcome.png) and ![[welcome.png]] and ![Ext](https://example.com/a.png)

Raw <script>alert(1)</script> text and [internal](Other.md#Sec).
]=]
  local lines = vim.split(md, "\n", { plain = true })
  local doc = render.render({
    lines = lines,
    relpath = "Welcome.md",
    root = dir,
    resolve_link = function(link)
      if link.target == "MissingNote" then
        return { kind = "missing-note", matches = {} }
      end
      return { kind = "resolved", matches = { { relpath = "Known.md" } } }
    end,
  })

  eq(doc.title, "Live <Demo>", "frontmatter title wins")
  eq(doc.line_count, #lines, "line_count matches input lines")
  eq(#doc.headings, 2, "collects both ATX headings")
  eq(doc.headings[1].id, "intro", "first heading slug")
  eq(doc.headings[2].id, "intro-2", "duplicate heading slug deduplicated")
  eq(doc.headings[1].line, 6, "first heading source line")

  truthy(doc.html:find('<section class="frontmatter" data-line-start="1" data-line-end="4">', 1, true) ~= nil, "frontmatter card line range")
  truthy(doc.html:find("Live &lt;Demo&gt;", 1, true) ~= nil, "frontmatter escapes HTML")
  truthy(doc.html:find('<h1 id="intro" data-line-start="6" data-line-end="6">Intro</h1>', 1, true) ~= nil, "heading line mapping")
  truthy(doc.html:find('id="block-p1"', 1, true) ~= nil, "block ID mapped to element id")
  truthy(doc.html:find("<strong>bold</strong>", 1, true) ~= nil, "bold rendered")
  truthy(doc.html:find("<em>italic</em>", 1, true) ~= nil, "italic rendered")
  truthy(doc.html:find("<del>strike</del>", 1, true) ~= nil, "strikethrough rendered")
  truthy(doc.html:find("<mark>mark</mark>", 1, true) ~= nil, "highlight rendered")
  truthy(doc.html:find("<code>&lt;code&gt;</code>", 1, true) ~= nil, "inline code escaped")
  truthy(doc.html:find('<span class="mdw-tag">#my/tag</span>', 1, true) ~= nil, "inline tag rendered")
  truthy(doc.html:find('class="callout callout-tip"', 1, true) ~= nil, "Obsidian callout rendered")
  truthy(doc.html:find('class="mdw-wikilink" data-link-syntax="wikilink" data-link-target="Known">Custom Label</a>', 1, true) ~= nil, "resolved wikilink rendered")
  truthy(doc.html:find('class="mdw-wikilink is-missing" data-link-syntax="wikilink" data-link-target="MissingNote">MissingNote</a>', 1, true) ~= nil, "missing wikilink flagged")
  truthy(doc.html:find('href="https://example.com" target="_blank" rel="noopener noreferrer"', 1, true) ~= nil, "external link opens safely in new tab")
  truthy(doc.html:find("javascript:", 1, true) == nil, "javascript URL neutralized")
  truthy(doc.html:find("<blockquote data-line-start=", 1, true) ~= nil, "normal blockquote rendered")
  truthy(doc.html:find('class="task-item is-checked"', 1, true) ~= nil, "checked task item rendered")
  truthy(doc.html:find('<input type="checkbox" disabled> todo child', 1, true) ~= nil, "unchecked task item rendered")
  truthy(doc.html:find('<td style="text-align:right">right</td>', 1, true) ~= nil, "table column alignment")
  truthy(doc.html:find('<div class="code-block" data-lang="lua"', 1, true) ~= nil, "fenced code block with lang")
  truthy(doc.html:find("<script>", 1, true) == nil, "raw script tags escaped everywhere")
  truthy(doc.html:find('<hr data-line-start=', 1, true) ~= nil, "horizontal rule line-mapped")
  truthy(doc.html:find('src="/asset/assets/welcome.png" alt="Logo"', 1, true) ~= nil, "markdown image rewritten to /asset/")
  truthy(doc.html:find('src="/asset/assets/welcome.png" alt="welcome.png"', 1, true) ~= nil, "obsidian image embed resolved in workspace")
  truthy(doc.html:find('src="https://example.com/a.png"', 1, true) ~= nil, "external image kept intact")
  truthy(
    doc.html:find('class="mdw-link" data-link-syntax="markdown" data-link-target="Other.md" data-link-heading="Sec"', 1, true) ~= nil,
    "internal markdown link attributes"
  )

  -- Fenced code block containing YAML list dashes inside a Markdown list must not corrupt later content
  local list_fence_md = [=[
- Step one
  ```yaml
  items:
    - alpha
    - beta
  ```
- Step two

## After List
]=]
  local lf_doc = render.render({ lines = vim.split(list_fence_md, "\n", { plain = true }) })
  truthy(lf_doc.html:find('<div class="code-block" data-lang="yaml"', 1, true) ~= nil, "fenced code inside list renders as code-block")
  truthy(lf_doc.html:find("- alpha", 1, true) ~= nil, "YAML list dashes inside code fence stay literal")
  truthy(lf_doc.html:find('<h2 id="after-list"', 1, true) ~= nil, "heading after list-nested fence still renders as heading")
  eq(#lf_doc.headings, 1, "heading after list-nested fence collected in outline")
end)

add("live preview TCP server end-to-end: SSE, unsaved edits, scroll sync, assets, jump, open, stop, health", function()
  local mdw = require("mdw")
  local live = require("mdw.live")
  local health = require("mdw.health")
  local workspace = require("mdw.workspace")

  local parent = tmp()
  local dir = parent .. "/vault"
  vim.fn.mkdir(dir, "p")
  git_init(dir)
  write(parent, "secret.txt", "TOP_SECRET")

  local png_bytes = "\137PNG\r\n\26\nFAKEPNG"
  write(dir, "assets/welcome.png", png_bytes)
  write(dir, "assets/evil.html", "<script>alert(1)</script>")
  write(dir, ".env", "API_KEY=secret")
  local unrelated = write(dir, "Makefile", "all:\n\techo hi\n\techo 2\n\techo 3\n\techo 4\n\techo 5\n")

  local note_a_lines = {
    "---",
    "title: Note Alpha",
    "---",
    "",
    "# Alpha Top",
    "",
    "See [[NoteB#Section]] and ![](assets/welcome.png).",
  }
  for idx = 1, 60 do
    note_a_lines[#note_a_lines + 1] = ""
    note_a_lines[#note_a_lines + 1] = "Paragraph line " .. idx
  end
  local note_a = write(dir, "NoteA.md", table.concat(note_a_lines, "\n") .. "\n")
  local note_b = write(dir, "NoteB.md", "# Note Beta\n\nIntro\n\n## Section\n\nTarget body\n")

  local saved_open = vim.ui.open
  local saved_notify = vim.notify
  local opened_urls = {}
  local notices = {}
  vim.ui.open = function(u)
    opened_urls[#opened_urls + 1] = u
    return {}
  end
  vim.notify = function(msg)
    notices[#notices + 1] = msg
  end

  local function http_request(host, port, raw_req, half_close)
    local client = vim.uv.new_tcp()
    local response = ""
    local done = false
    client:connect(host, port, function(err)
      if err then
        done = true
        return
      end
      client:read_start(function(rerr, chunk)
        if rerr or not chunk then
          done = true
          if not client:is_closing() then
            client:close()
          end
          return
        end
        response = response .. chunk
      end)
      client:write(raw_req, function()
        if half_close and not client:is_closing() then
          pcall(client.shutdown, client)
        end
      end)
    end)
    truthy(vim.wait(3000, function()
      return done
    end, 10), "HTTP request completes")
    if not client:is_closing() then
      client:close()
    end
    local hdr_end = response:find("\r\n\r\n", 1, true)
    local head = hdr_end and response:sub(1, hdr_end - 1) or response
    local body = hdr_end and response:sub(hdr_end + 4) or ""
    local code = tonumber(head:match("^HTTP/%d+%.%d+%s+(%d+)"))
    return code, head, body
  end

  mdw.setup({
    workspace = { root = dir },
    preview = { live = { debounce_ms = 25, open = true } },
    format = { enabled = false },
  })
  vim.cmd.edit(vim.fn.fnameescape(note_a))
  local buf_a = vim.api.nvim_get_current_buf()

  vim.cmd("Mdw")
  local st = live.status()
  local host_hdr = st.host .. ":" .. st.port
  eq(st.running, true, "bare :Mdw with default preview.backend starts live server")
  eq(st.host, "127.0.0.1", "server binds loopback")
  truthy(type(st.port) == "number" and st.port > 0, "server binds ephemeral port")
  eq(#opened_urls, 1, "browser opened once")
  eq(opened_urls[1], st.url, "opened URL matches live server URL")

  vim.cmd("Mdw preview live url")
  truthy(notices[#notices]:find(st.url, 1, true) ~= nil, ":Mdw preview live url prints active URL")

  local code, head, body = http_request(st.host, st.port, "GET / HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n", true)
  eq(code, 200, "GET / returns 200 even with immediate client half-close")
  truthy(head:find("text/html", 1, true) ~= nil, "GET / returns HTML")
  truthy(body:find('EventSource("/events")', 1, true) ~= nil, "UI connects to SSE /events")
  truthy(body:find("id=\"doc-content\"", 1, true) ~= nil, "UI contains document container")
  local token = body:match('data%-token="([A-Za-z0-9_%-]+)"')
  truthy(token ~= nil and #token >= 16, "GET / embeds per-session token")

  -- Security: bad Host / bad Origin rejected
  local bad_host_code = http_request(st.host, st.port, "GET / HTTP/1.1\r\nHost: evil.example:1234\r\n\r\n")
  eq(bad_host_code, 403, "non-loopback Host header rejected with 403")
  local bad_origin_code = http_request(
    st.host,
    st.port,
    "GET /api/state HTTP/1.1\r\nHost: " .. host_hdr .. "\r\nOrigin: https://evil.example\r\n\r\n"
  )
  eq(bad_origin_code, 403, "cross-origin Origin header rejected with 403")

  local scode, _, sbody = http_request(st.host, st.port, "GET /api/state HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n")
  eq(scode, 200, "GET /api/state returns 200")
  local state_json = vim.json.decode(sbody)
  eq(state_json.doc.title, "Note Alpha", "/api/state returns current note title")
  eq(state_json.scroll.cursor_line, 1, "/api/state returns initial cursor line")
  truthy(
    state_json.scroll.bottom_line < state_json.scroll.total_lines,
    "bottom_line reflects visible viewport rather than full file length"
  )

  local acode, ahead, abody = http_request(
    st.host,
    st.port,
    "GET /asset/assets/welcome.png HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n"
  )
  eq(acode, 200, "GET /asset/assets/welcome.png returns 200")
  truthy(ahead:find("image/png", 1, true) ~= nil, "asset serves image/png MIME type")
  truthy(ahead:find("X-Content-Type-Options: nosniff", 1, true) ~= nil, "asset sets nosniff")
  truthy(ahead:find("Content-Security-Policy: default-src 'none'; sandbox", 1, true) ~= nil, "asset sets sandbox CSP")
  eq(abody, png_bytes, "asset returns exact file bytes")

  local tcode = http_request(st.host, st.port, "GET /asset/../secret.txt HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n")
  eq(tcode, 403, "path traversal outside workspace is blocked with 403")

  local html_asset_code = http_request(
    st.host,
    st.port,
    "GET /asset/assets/evil.html HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n"
  )
  eq(html_asset_code, 403, "non-image HTML file is blocked by asset allowlist")

  local dot_asset_code = http_request(
    st.host,
    st.port,
    "GET /asset/.env HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n"
  )
  eq(dot_asset_code, 403, "hidden dotfile is blocked by asset server")

  local mcode = http_request(st.host, st.port, "GET /asset/missing.png HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n")
  eq(mcode, 404, "missing asset returns 404")

  local ncode = http_request(st.host, st.port, "GET /nope HTTP/1.1\r\nHost: " .. host_hdr .. "\r\n\r\n")
  eq(ncode, 404, "unknown route returns 404")

  -- Connect a real persistent SSE client
  local sse_sock = vim.uv.new_tcp()
  local sse_raw = ""
  local sse_events = {}
  local sse_headers_done = false
  local sse_closed = false

  local function drain_sse()
    if not sse_headers_done then
      local idx = sse_raw:find("\r\n\r\n", 1, true)
      if not idx then
        return
      end
      sse_headers_done = true
      sse_raw = sse_raw:sub(idx + 4)
    end
    while true do
      local sep = sse_raw:find("\n\n", 1, true)
      if not sep then
        break
      end
      local block = sse_raw:sub(1, sep - 1)
      sse_raw = sse_raw:sub(sep + 2)
      local ev_name = block:match("event:%s*([^\n]+)")
      local data_lines = {}
      for dline in block:gmatch("data:%s*([^\n]*)") do
        data_lines[#data_lines + 1] = dline
      end
      sse_events[#sse_events + 1] = {
        event = ev_name,
        data = table.concat(data_lines, "\n"),
      }
    end
  end

  sse_sock:connect(st.host, st.port, function(err)
    if err then
      return
    end
    sse_sock:read_start(function(rerr, chunk)
      if rerr or not chunk then
        sse_closed = true
        return
      end
      sse_raw = sse_raw .. chunk
      drain_sse()
    end)
    sse_sock:write("GET /events HTTP/1.1\r\nHost: " .. host_hdr .. "\r\nAccept: text/event-stream\r\n\r\n")
  end)

  local function count_events(name)
    local c = 0
    for _, ev in ipairs(sse_events) do
      if ev.event == name then
        c = c + 1
      end
    end
    return c
  end

  local function last_event(name)
    for idx = #sse_events, 1, -1 do
      if sse_events[idx].event == name then
        return sse_events[idx]
      end
    end
    return nil
  end

  truthy(vim.wait(3000, function()
    return count_events("update") >= 1 and count_events("scroll") >= 1
  end, 10), "SSE client receives initial update and scroll events")

  local h_running = health.collect()
  eq(h_running.live_running, true, "health reports live preview running")
  eq(h_running.live_url, st.url, "health reports live preview URL")
  eq(h_running.live_clients, 1, "health counts connected SSE client")

  -- Unsaved buffer edit pushes live update
  local updates_before = count_events("update")
  vim.api.nvim_buf_set_lines(buf_a, 4, 5, false, { "# Alpha Live Unsaved Edit" })
  truthy(vim.bo[buf_a].modified, "buffer has unsaved edits")
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf_a })
  truthy(vim.wait(3000, function()
    return count_events("update") > updates_before
  end, 10), "unsaved edit pushes SSE update event")
  local edited_doc = vim.json.decode(last_event("update").data)
  truthy(edited_doc.html:find("Alpha Live Unsaved Edit", 1, true) ~= nil, "SSE update contains unsaved buffer text")

  -- Cursor movement pushes live scroll event
  local scrolls_before = count_events("scroll")
  vim.api.nvim_win_set_cursor(0, { 20, 0 })
  vim.api.nvim_exec_autocmds("CursorMoved", { buffer = buf_a })
  truthy(vim.wait(3000, function()
    return count_events("scroll") > scrolls_before
  end, 10), "cursor move pushes SSE scroll event")
  local moved_scroll = vim.json.decode(last_event("scroll").data)
  eq(moved_scroll.cursor_line, 20, "SSE scroll reflects moved cursor line")

  -- POST /api/jump requires token and JSON content-type
  local jump_body = '{"line":5}'
  local no_tok_code = http_request(
    st.host,
    st.port,
    "POST /api/jump HTTP/1.1\r\nHost: "
      .. host_hdr
      .. "\r\nContent-Type: application/json\r\nContent-Length: "
      .. #jump_body
      .. "\r\n\r\n"
      .. jump_body
  )
  eq(no_tok_code, 403, "POST /api/jump without session token returns 403")

  local bad_ct_code = http_request(
    st.host,
    st.port,
    "POST /api/jump HTTP/1.1\r\nHost: "
      .. host_hdr
      .. "\r\nX-Mdw-Token: "
      .. token
      .. "\r\nContent-Type: text/plain\r\nContent-Length: "
      .. #jump_body
      .. "\r\n\r\n"
      .. jump_body
  )
  eq(bad_ct_code, 415, "POST /api/jump with non-JSON Content-Type returns 415")

  -- Authorized POST /api/jump moves Neovim cursor
  local jcode = http_request(
    st.host,
    st.port,
    "POST /api/jump HTTP/1.1\r\nHost: "
      .. host_hdr
      .. "\r\nX-Mdw-Token: "
      .. token
      .. "\r\nContent-Type: application/json\r\nContent-Length: "
      .. #jump_body
      .. "\r\n\r\n"
      .. jump_body
  )
  eq(jcode, 200, "POST /api/jump returns 200")
  eq(vim.api.nvim_win_get_cursor(0)[1], 5, "POST /api/jump moves Neovim cursor to requested line")

  -- Debounced render in A must not revert preview after immediately switching to B
  vim.bo[buf_a].modified = false
  vim.api.nvim_exec_autocmds("TextChanged", { buffer = buf_a })
  local updates_before_race = count_events("update")
  vim.cmd.edit(vim.fn.fnameescape(note_b))
  truthy(vim.wait(3000, function()
    return count_events("update") > updates_before_race
  end, 10), "BufEnter switches to NoteB immediately")
  vim.wait(80, function()
    return false
  end, 10)
  eq(vim.json.decode(last_event("update").data).title, "Note Beta", "stale debounce timer from NoteA does not revert NoteB")

  -- Return to NoteA and test POST /api/open with token
  vim.cmd.edit(vim.fn.fnameescape(note_a))
  local updates_before_open = count_events("update")
  local open_body = '{"syntax":"wikilink","target":"NoteB","heading":"Section"}'
  local ocode, _, obody = http_request(
    st.host,
    st.port,
    "POST /api/open HTTP/1.1\r\nHost: "
      .. host_hdr
      .. "\r\nX-Mdw-Token: "
      .. token
      .. "\r\nContent-Type: application/json\r\nContent-Length: "
      .. #open_body
      .. "\r\n\r\n"
      .. open_body
  )
  eq(ocode, 200, "POST /api/open returns 200")
  eq(vim.json.decode(obody).ok, true, "POST /api/open resolves target")
  eq(workspace.normalize(vim.api.nvim_buf_get_name(0)), workspace.normalize(note_b), "Neovim opened NoteB")
  eq(vim.api.nvim_win_get_cursor(0)[1], 5, "Neovim jumped to # Section line")
  truthy(vim.wait(3000, function()
    return count_events("update") > updates_before_open
  end, 10), "POST /api/open updates live preview to new note")
  eq(vim.json.decode(last_event("update").data).title, "Note Beta", "live preview follows opened note")

  -- Wiping the previewed note buffer prevents POST /api/jump from moving an unrelated buffer
  local buf_b = vim.api.nvim_get_current_buf()
  vim.cmd.edit(vim.fn.fnameescape(unrelated))
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  vim.cmd("bwipeout! " .. buf_b)
  local stale_jcode = http_request(
    st.host,
    st.port,
    "POST /api/jump HTTP/1.1\r\nHost: "
      .. host_hdr
      .. "\r\nX-Mdw-Token: "
      .. token
      .. "\r\nContent-Type: application/json\r\nContent-Length: "
      .. #jump_body
      .. "\r\n\r\n"
      .. jump_body
  )
  eq(stale_jcode, 409, "POST /api/jump returns 409 after active note buffer is wiped")
  eq(vim.api.nvim_win_get_cursor(0)[1], 1, "unrelated Makefile cursor is untouched")

  -- Switching buffer via BufEnter updates live preview automatically
  local updates_before_switch = count_events("update")
  vim.cmd.edit(vim.fn.fnameescape(note_a))
  truthy(vim.wait(3000, function()
    return count_events("update") > updates_before_switch
  end, 10), "BufEnter switches live preview to entered note")
  eq(vim.json.decode(last_event("update").data).title, "Note Alpha", "BufEnter synced back to NoteA")

  -- Stopping server broadcasts SSE close and is idempotent
  vim.cmd("Mdw preview live stop")
  eq(live.status().running, false, ":Mdw preview live stop stops server")
  eq(live.stop(), false, "repeated live.stop() is idempotent")
  truthy(vim.wait(3000, function()
    return count_events("close") >= 1 or sse_closed
  end, 10), "stopping server sends SSE close event")
  truthy(count_events("close") >= 1, "SSE client received explicit close event")

  local h_stopped = health.collect()
  eq(h_stopped.live_running, false, "health reports live preview stopped after stop")
  eq(h_stopped.live_clients, 0, "health reports zero clients after stop")

  -- localhost host normalizes to 127.0.0.1 cleanly without error
  local loc_url, loc_err = live.start({ host = "localhost", port = 0, open = false })
  truthy(loc_url ~= nil and loc_err == nil, "localhost host binds cleanly")
  eq(live.status().host, "127.0.0.1", "localhost normalizes to 127.0.0.1")
  live.stop()

  -- Toggle starts and stops cleanly
  vim.cmd("Mdw preview live toggle")
  eq(live.status().running, true, ":Mdw preview live toggle starts server")
  vim.cmd("Mdw preview live toggle")
  eq(live.status().running, false, ":Mdw preview live toggle stops server")

  if not sse_sock:is_closing() then
    sse_sock:close()
  end
  vim.ui.open = saved_open
  vim.notify = saved_notify
  mdw.setup({})
end)

local function finish()
  vim.cmd.cd(saved_cwd)
  for _, dir in ipairs(temps) do
    vim.fn.delete(dir, "rf")
  end
end

for _, case in ipairs(tests) do
  local before = failures
  local ok, err = pcall(case.fn)
  if not ok then
    fail(case.name .. " crashed: " .. tostring(err))
  elseif failures == before then
    io.stderr:write("ok " .. case.name .. "\n")
  end
end

finish()
io.stderr:flush()

if failures > 0 then
  io.stderr:write(string.format("%d failed, %d checks\n", failures, checks))
  vim.cmd("cquit 1")
else
  io.stderr:write(string.format("%d checks passed\n", checks))
  vim.cmd("cquit 0")
end
