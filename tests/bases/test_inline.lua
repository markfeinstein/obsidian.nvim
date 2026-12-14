local h = require "tests.helpers"

local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[
local inline = package.loaded["obsidian.bases.inline"]
if inline then inline.stop() end
local query = package.loaded["obsidian.bases.query"]
if query and _G.bases_inline_original_query_new then
  query.new = _G.bases_inline_original_query_new
  _G.bases_inline_original_query_new = nil
end
require("obsidian.bases.worker")._set_paths(nil)
]],
}

local function use_real_worker()
  child.lua(
    [[
require("obsidian.bases.worker")._set_paths {
  dependency = ...,
}
]],
    { vim.fs.joinpath(vim.uv.cwd(), "node_modules", "obsidian-bases-expression", "package.json") }
  )
end

local function rendered_text(buf)
  return child.lua_get(([[
(function()
  local state = require("obsidian.bases.inline").get(%d)
  local text = {}
  local anchors = vim.tbl_keys(state and state.panels or {})
  table.sort(anchors)
  for _, anchor in ipairs(anchors) do
    local panel = state.panels[anchor]
    vim.list_extend(text, vim.api.nvim_buf_get_lines(panel.buf, 0, -1, false))
  end
  return table.concat(text, "\n")
end)()
]]):format(buf))
end

T["automatically renders linked named and fenced Bases without modifying the note"] = function()
  use_real_worker()
  local source = [=[![[Context.base#Named]]

```base
filters: 'file.folder == this.file.folder && file.ext == "md"'
views:
  - type: table
    name: Inline
    order: [file.path]
```]=]
  local files = h.child_mock_vault_contents(child, {
    ["Context.base"] = [[filters: 'file.folder == this.file.folder && file.ext == "md"'
views:
  - type: table
    name: Default
    order: [file.path]
  - type: list
    name: Named
    order: [file.path]
]],
    ["A/Daily.md"] = source,
    ["B/Daily.md"] = "![[Context.base#Named]]",
    ["A/Other.md"] = "body",
    ["B/Other.md"] = "body",
  })
  child.lua [[
Obsidian.opts.bases.inline.enabled = true
vim.cmd.runtime "plugin/obsidian.lua"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["A/Daily.md"]))
  local first = child.api.nvim_get_current_buf()
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.inline").get(0)
if not state or vim.tbl_count(state.items) ~= 2 then return false end
for _, item in pairs(state.items) do
  if not item.result or item.result.status ~= "ready" then return false end
end
return true
]],
    { timeout = 5000, desc = "two inline Base results" }
  )
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.inline").get(0)
if not state or vim.tbl_count(state.panels) ~= 2 then return false end
for _, panel in pairs(state.panels) do
  if #vim.fn.win_findbuf(panel.buf) == 0 then return false end
end
return true
]],
    { desc = "focusable inline Base panels" }
  )
  eq(false, child.bo.modified)
  eq(vim.split(source, "\n", { plain = true }), child.api.nvim_buf_get_lines(first, 0, -1, false))
  eq(vim.split(source, "\n", { plain = true }), vim.fn.readfile(files["A/Daily.md"]))
  eq(
    true,
    child.lua [[
local state = require("obsidian.bases.inline").get(0)
for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, require("obsidian.bases.inline")._namespace, 0, -1, { details = true })) do
  for _, line in ipairs(mark[4].virt_lines or {}) do
    for _, chunk in ipairs(line) do
      if chunk[1] ~= "" then return false end
    end
  end
end
return true
]]
  )
  local text = rendered_text(first)
  eq(true, text:find("Base · Named · ready/current", 1, true) ~= nil)
  eq(true, text:find("Base · Inline · ready/current", 1, true) ~= nil)
  eq(true, text:find("A/Daily.md", 1, true) ~= nil)
  eq(false, text:find("B/Daily.md", 1, true) ~= nil)

  h.child_wait_for_lsp_client(child, "obsidian-ls")
  child.lua [[
local state = require("obsidian.bases.inline").get(0)
for _, panel in pairs(state.panels) do
  for line, row in pairs(panel.line_rows) do
    if row.file.path == "A/Other.md" then
      local _, float = next(panel.floats)
      vim.api.nvim_set_current_win(float)
      vim.api.nvim_win_set_cursor(float, { line, 0 })
      return
    end
  end
end
error("inline result row not found")
]]
  eq("obsidian-bases-inline", child.bo.filetype)
  child.type_keys "V"
  eq("V", child.fn.mode())
  child.type_keys "<Esc>"
  child.lua "vim.lsp.buf.definition()"
  h.child_wait_for_buf_name(child, files["A/Other.md"])
  eq(false, child.wo.winfixbuf)
  eq(false, child.lua_get [[vim.v.errmsg:find("E1513", 1, true) ~= nil]])
  eq("", child.lua_get "vim.api.nvim_win_get_config(0).relative")
  eq(
    true,
    child.lua(([[
local state = require("obsidian.bases.inline").get(%d)
for _, panel in pairs(state.panels) do
  if next(panel.floats) then return false end
end
return true
]]):format(first))
  )

  child.cmd("edit " .. vim.fn.fnameescape(files["B/Daily.md"]))
  local second = child.api.nvim_get_current_buf()
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.inline").get(0)
local item = state and vim.tbl_values(state.items)[1]
return item and item.result and item.result.status == "ready"
]],
    { timeout = 5000, desc = "second daily-note context" }
  )
  local second_text = rendered_text(second)
  eq(true, second_text:find("B/Daily.md", 1, true) ~= nil)
  eq(false, second_text:find("A/Daily.md", 1, true) ~= nil)
end

local function open_queue(note, extra)
  use_real_worker()
  local files = h.child_mock_vault_contents(child, {
    ["Queue.base"] = [[filters: 'status != null'
views:
  - type: table
    name: Queue
    order: [file.name, status]
    groupBy:
      property: status
      direction: ASC
]] .. (extra or ""),
    ["Dashboard.md"] = note,
    ["A.md"] = "---\nstatus: new\n---",
    ["A much longer name.md"] = "---\nstatus: waiting\n---",
  })
  child.lua [[
Obsidian.opts.bases.inline.enabled = true
vim.cmd.runtime "plugin/obsidian.lua"
vim.cmd "set number columns=55 lines=22 mouse=a"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Dashboard.md"]))
  h.child_wait(
    child,
    [[
inline = require "obsidian.bases.inline"
state = inline.get(0)
if not state then return false end
for _, item in pairs(state.items) do
  if not item.result or item.result.status ~= "ready" then return false end
end
source = vim.api.nvim_get_current_win()
panel = state.panels[0]
return panel and panel.floats[source] ~= nil
]],
    { timeout = 5000, desc = "visible Queue results" }
  )
  return files
end

T["a reused linked query evaluates the latest definition with an identical revision"] = function()
  local files = open_queue "![[Queue.base]]"
  local path = files["Queue.base"]
  local function replace(direction)
    vim.fn.writefile({
      "filters: 'status != null'",
      "views:",
      "  - type: table",
      "    name: Queue",
      "    order: [file.name, status]",
      "    sort: [{property: status, direction: " .. direction .. "}]",
    }, path)
    assert(vim.uv.fs_utime(path, 1700000000, 1700000000))
    child.lua [[item = inline.at_cursor(); inline.refresh(0)]]
    h.child_wait(child, [[return not item.refreshing and item.result.status == "ready"]])
    return child.lua_get "item.result.rows[1].file.path"
  end
  eq("A.md", replace "ASC ")
  local revision = child.lua_get "item.query.definition.revision"
  eq("A much longer name.md", replace "DESC")
  eq(revision, child.lua_get "item.query.definition.revision")
end

T["clips panels to their own screen rows while scrolling past other embeds"] = function()
  open_queue("![[Queue.base]]\nafter\n" .. string.rep("other\n", 28) .. "![[Queue.base]]\nlast")
  local function check_visible(anchor, text)
    h.child_wait(
      child,
      ([[
vim.cmd.redraw()
local float = state.panels[%d].floats[source]
if not float then return false end
local p = vim.api.nvim_win_get_position(float)
local info = vim.fn.getwininfo(source)[1]
return p[1] == vim.fn.screenpos(source, %d, 1).row and p[2] == info.textoff
  and p[2] + vim.api.nvim_win_get_width(float) <= info.width
  and p[1] + vim.api.nvim_win_get_height(float) <= info.height
]]):format(anchor, anchor + 1),
      { desc = "panel inside note window" }
    )
    local screen = vim.tbl_map(table.concat, child.get_screenshot().text)
    eq(true, table.concat(screen, "\n"):find(text, 1, true) ~= nil)
    eq(1, child.lua_get [[#vim.fn.win_findbuf(state.panels[0].buf) + #vim.fn.win_findbuf(state.panels[30].buf)]])
  end
  check_visible(0, "after")
  child.type_keys "G"
  check_visible(30, "last")
  child.type_keys "gg"
  check_visible(0, "after")
end

T["moves the next panel when folding hides a Base without moving the cursor"] = function()
  open_queue "![[Queue.base]]\n# Heading\n![[Queue.base]]\nbody\n![[Queue.base]]\nafter"
  child.cmd "setlocal foldmethod=manual"
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  child.cmd "2,4fold"
  h.child_wait(
    child,
    [[
vim.cmd.redraw()
local win = state.panels[4].floats[source]
return not state.panels[2].floats[source] and win
  and vim.api.nvim_win_get_position(win)[1] == vim.fn.screenpos(source, 5, 1).row
]],
    { desc = "folded Base hidden and next Base realigned" }
  )
  child.type_keys "zo"
  h.child_wait(child, [[return state.panels[2].floats[source] ~= nil]], { desc = "unfolded Base" })
end

T["clicks the correct result in a partially scrolled panel"] = function()
  local files = open_queue("![[Queue.base]]\nafter\n" .. string.rep("other\n", 28))
  child.type_keys("<C-e>", "<C-e>", "<C-e>")
  h.child_wait(
    child,
    [[
vim.cmd.redraw()
local pos = vim.fn.screenpos(source, 2, 1)
return pos.row > 1 and vim.fn.screenstring(pos.row - 1, pos.col) == "A"
]],
    { desc = "clipped panel ends above the next line" }
  )
  child.lua [[
local pos = vim.fn.screenpos(source, 2, 1)
vim.api.nvim_input_mouse("left", "press", "", 0, pos.row - 2, pos.col - 1)
vim.api.nvim_input_mouse("left", "release", "", 0, pos.row - 2, pos.col - 1)
]]
  h.child_wait(child, [[return vim.api.nvim_get_current_buf() == panel.buf]], { desc = "clicked panel" })
  child.type_keys "<CR>"
  h.child_wait_for_buf_name(child, files["A much longer name.md"])
end

T["keeps grouped columns aligned and leaves identical results untouched across refresh"] = function()
  open_queue "![[Queue.base]]"
  eq(
    true,
    child.lua [[
local headers = {}
for _, line in ipairs(vim.api.nvim_buf_get_lines(panel.buf, 0, -1, false)) do
  if line:find("file.name", 1, true) then headers[#headers + 1] = line end
end
return #headers == 2 and headers[1] == headers[2]
]]
  )
  child.lua [[
local item = vim.tbl_values(state.items)[1]
previous = item.query.current
tick = vim.api.nvim_buf_get_changedtick(panel.buf)
marks = vim.api.nvim_buf_get_extmarks(state.buf, inline._namespace, 0, -1, {})
inline.refresh(0)
]]
  h.child_wait(child, [[return vim.tbl_values(state.items)[1].query.current ~= previous]], { desc = "fresh query" })
  eq(true, child.lua_get "tick == vim.api.nvim_buf_get_changedtick(panel.buf)")
  eq(
    true,
    child.lua_get "vim.deep_equal(marks, vim.api.nvim_buf_get_extmarks(state.buf, inline._namespace, 0, -1, {}))"
  )
end

T["does not count rows hidden by groupOrder as expandable"] = function()
  child.lua [[Obsidian.opts.bases.inline.max_rows = 1]]
  open_queue("![[Queue.base]]", "    groupOrder: [new]")
  eq(2, child.lua_get "#inline.at_cursor().result.rows")
  eq(1, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(false, rendered_text(child.api.nvim_get_current_buf()):find("more rows", 1, true) ~= nil)
  child.cmd "Obsidian bases-inline expand"
  eq(1, child.lua_get "vim.tbl_count(panel.line_rows)")
end

T["renders one aligned non-navigable table summary below bounded grouped results"] = function()
  child.lua [[Obsidian.opts.bases.inline.max_rows = 1]]
  open_queue("![[Queue.base]]", "    summaries: {file.name: Unique, status: Filled}")
  eq(1, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(true, child.lua_get [[panel.text[panel.height]:find("Unique: 2 │ Filled: 2", 1, true) == 1]])
  eq(true, child.lua_get [[panel.text[panel.height - 2]:find("more rows", 1, true) ~= nil]])
  eq(true, child.lua_get [[inline.definition_path(panel.buf, { line = panel.height - 1, character = 0 }) == nil]])
  child.type_keys("<CR>", "G", "zA")
  eq(2, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(true, child.lua_get [[panel.text[panel.height]:find("^Unique: 2 +│ Filled: 2") == 1]])
  eq(true, child.lua_get "panel.line_rows[panel.height] == nil")
  child.type_keys "q"
end

T["shows an empty table's summary but never adds a footer to list views"] = function()
  open_queue "![[Queue.base]]"
  child.lua [[
item = inline.at_cursor()
empty = { status = "ready", freshness = "current", view_type = "table", rows = {},
  columns = { { label = "status" } }, summary_cells = { "Filled: 0" } }
item.query.callback(empty)
]]
  eq(true, child.lua_get [[panel.text[2] == "No results" and panel.text[panel.height] == "Filled: 0"]])
  eq(0, child.lua_get "vim.tbl_count(panel.line_rows)")
  child.lua [[item.query.callback(vim.tbl_extend("force", empty, { view_type = "list" }))]]
  eq(2, child.lua_get "panel.height")
end

T["Enter focuses the first result, q returns to the embed, and Enter opens the selected file"] = function()
  local files = open_queue "![[Queue.base]]\nafter"
  child.type_keys "<CR>"
  eq("obsidian-bases-inline", child.bo.filetype)
  eq("A.md", child.lua_get "panel.line_rows[vim.fn.line('.')].file.path")
  child.type_keys "q"
  eq(true, child.lua_get "source == vim.api.nvim_get_current_win()")
  child.type_keys("<CR>", "G", "<CR>")
  h.child_wait_for_buf_name(child, files["A much longer name.md"])
  eq(true, child.lua_get "source == vim.api.nvim_get_current_win()")
end

T["commands in a focused panel inherit the vault pinned by its source"] = function()
  open_queue "![[Queue.base]]"
  child.type_keys "<CR>"
  eq("obsidian-bases-inline", child.bo.filetype)
  eq(true, child.lua_get [[require("obsidian.bases.scope").current() == panel.scope]])
  child.lua [[
    local pending = require("obsidian.bases.pending")
    local old = pending.show
    pending.show = function(vault) pending_scope = vault end
    vim.cmd "Obsidian bases --pending"
    pending.show = old
  ]]
  eq(true, child.lua_get "pending_scope == panel.scope")
end

T["e edits the selected grouped table cell in the note buffer only"] = function()
  local files = open_queue "![[Queue.base]]"
  local base = vim.fn.readfile(files["Queue.base"])
  child.lua [[
item = inline.at_cursor()
vim.ui.input = function(opts, submit)
  default = opts.default
  submit("done")
end
]]
  child.type_keys("<CR>", "e")
  eq(vim.NIL, child.lua_get "default")
  child.type_keys("$", "e")
  eq("new", child.lua_get "default")
  h.child_wait(child, [[return item.result.groups[1].label == "done"]], { desc = "modified note overlay" })
  eq(true, child.lua_get "vim.api.nvim_get_current_buf() == panel.buf and not vim.bo[state.buf].modified")
  local target = child.fn.bufnr(files["A.md"])
  eq(true, child.api.nvim_get_option_value("modified", { buf = target }))
  eq({ "---", "status: done", "---" }, child.api.nvim_buf_get_lines(target, 0, -1, false))
  eq({ "---", "status: new", "---" }, vim.fn.readfile(files["A.md"]))
  eq(base, vim.fn.readfile(files["Queue.base"]))
  eq({ "![[Queue.base]]" }, vim.fn.readfile(files["Dashboard.md"]))
end

T["a native e prompt adds a missing numeric property from a fenced table"] = function()
  local files = open_queue [=[![[Queue.base]]
```base
filters: 'file.name == "A"'
views:
  - type: table
    order: [score, file.name]
```]=]
  child.lua [[
vim.api.nvim_win_set_cursor(0, { 2, 0 })
item = inline.at_cursor()
]]
  child.cmd "Obsidian bases-inline focus"
  child.type_keys("e", "12<CR>")
  h.child_wait(child, [[return item.result.rows[1].note.score == 12]], { desc = "added numeric property" })
  eq("obsidian-bases-inline", child.bo.filetype)
  eq(false, child.lua_get "vim.bo[state.buf].modified")
  eq({ "---", "status: new", "---" }, vim.fn.readfile(files["A.md"]))
end

T["e does not patch the embedding note even when it appears in its fenced table"] = function()
  open_queue [=[![[Queue.base]]
```base
filters: 'file.path == this.file.path'
views:
  - type: table
    order: [status, file.name]
```]=]
  child.lua [[
vim.api.nvim_win_set_cursor(0, { 2, 0 })
panel = state.panels[inline.at_cursor().anchor_row]
vim.ui.input = function(_, submit) prompted = true; submit("changed") end
]]
  child.cmd "Obsidian bases-inline focus"
  eq("Dashboard.md", child.lua_get "panel.line_rows[vim.fn.line('.')].file.path")
  child.type_keys "e"
  eq(vim.NIL, child.lua_get "prompted")
  eq(false, child.lua_get "vim.bo[state.buf].modified")
end

T["e refuses a replacement overlay with the same path, property and changedtick"] = function()
  local files = open_queue "![[Queue.base]]"
  child.lua(
    [[
    item = inline.at_cursor()
    path = ...
    function overlay(body)
      local buf = vim.fn.bufadd(path)
      vim.fn.bufload(buf)
      vim.api.nvim_buf_set_lines(buf, -1, -1, false, {body})
      return buf
    end
    first = overlay("first unsaved body")
    vim.ui.input = function(_, submit) pending = submit end
    inline.refresh(0)
  ]],
    { files["A.md"] }
  )
  h.child_wait(
    child,
    [[return not item.refreshing and vim.tbl_contains(item.result.rows, function(row)
    return row.file.path == "A.md" and row.revision.kind == "buffer"
  end, {predicate = true})]]
  )
  child.type_keys("<CR>", "$", "e")
  child.lua [[
    local tick = vim.api.nvim_buf_get_changedtick(first)
    vim.api.nvim_buf_delete(first, {force = true})
    second = overlay("replacement body")
    assert(second ~= first and vim.api.nvim_buf_get_changedtick(second) == tick)
    pending("changed")
  ]]
  eq(
    { "---", "status: new", "---", "replacement body" },
    child.lua_get "vim.api.nvim_buf_get_lines(second, 0, -1, false)"
  )
end

T["e refuses a stale prompt after an unreported definition edit or newer target buffer edit"] = function()
  local files = open_queue "![[Queue.base]]"
  child.lua(
    [[
item = inline.at_cursor()
base = vim.fn.bufadd(...)
vim.fn.bufload(base)
target = vim.fn.bufadd(vim.fs.joinpath(tostring(Obsidian.dir), "A.md"))
vim.fn.bufload(target)
vim.ui.input = function(_, submit) pending = submit end
inline.refresh(0)
]],
    { files["Queue.base"] }
  )
  h.child_wait(child, [[return not inline.at_cursor().refreshing]], { desc = "loaded target" })
  child.type_keys("<CR>", "$", "e")
  child.lua [[
vim.api.nvim_buf_set_lines(target, -1, -1, false, { "body" })
pending("changed")
pending = nil
inline.refresh(state.buf)
]]
  eq("status: new", child.lua_get "vim.api.nvim_buf_get_lines(target, 1, 2, false)[1]")
  h.child_wait(child, [[return not item.refreshing]], { desc = "newer target overlay" })
  child.type_keys "e"
  child.lua [[
vim.api.nvim_buf_set_lines(base, 0, 1, false, { "filters: 'false'" })
pending("changed")
]]
  eq("status: new", child.lua_get "vim.api.nvim_buf_get_lines(target, 1, 2, false)[1]")
end

T["temporary controls affect only the focused embed before the saved limit and clear from empty results"] = function()
  local files = open_queue("![[Queue.base]] ![[Queue.base]]", "    sort: [{property: status}]\n    limit: 1")
  local base = vim.fn.readfile(files["Queue.base"])
  child.lua [[
item = inline.at_cursor()
vim.api.nvim_win_set_cursor(0, { 1, 19 })
other = inline.at_cursor()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.ui.select = function(items, opts, submit)
  if opts.prompt == "Sort by:" then
    submit(items[reset and 1 or 5])
  elseif opts.prompt == "Filter by property:" then
    submit(items[reset and 1 or 2])
  else
    submit("equals")
  end
end
vim.ui.input = function(_, submit) submit(input) end
]]
  local function check(key, name)
    child.type_keys(key)
    h.child_wait(child, [[return not item.refreshing]], { desc = "applied " .. key })
    eq(name, child.lua_get [[item.result.rows[1] and item.result.rows[1].file.name or "empty"]])
    eq(true, child.lua_get "panel.line_items[vim.fn.line('.')] == item")
    eq("A", child.lua_get "other.result.rows[1].file.name")
  end
  child.type_keys "<CR>"
  check("s", "A much longer name")
  child.lua [[input = "nEW"]]
  check("/", "A")
  child.lua [[input = "waiting"]]
  check("f", "empty")
  eq(true, child.lua_get [[panel.text[2]:find("Temporary: sort status DESC", 1, true) == 1]])
  child.lua [[inline.refresh(state.buf)]]
  h.child_wait(child, [[return not item.refreshing and #item.result.rows == 0]], { desc = "saved controls" })
  child.lua [[input = ""; reset = true]]
  check("/", "A much longer name")
  check("f", "A much longer name")
  check("s", "A")
  eq(true, child.lua_get "not item.sort and not item.search and not item.filter and not vim.bo[state.buf].modified")
  eq(base, vim.fn.readfile(files["Queue.base"]))
end

T["keeps the previous frame readable but not editable while a refresh is in flight"] = function()
  open_queue "![[Queue.base]]"
  child.lua [[
item = inline.at_cursor()
vim.ui.input = function() prompted = true end
item.query.callback(require("obsidian.bases.model").stale(item.result, "refreshing"))
]]
  child.type_keys("<CR>", "$", "e")
  eq(2, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(vim.NIL, child.lua_get "prompted")
end

T["ignores delayed actions after a refresh, source edit or leaving the panel"] = function()
  local files = open_queue "![[Queue.base]]"
  child.lua [[
item = inline.at_cursor()
vim.ui.input = function(_, submit) pending = submit end
]]
  child.type_keys("<CR>", "/")
  child.lua [[inline.refresh(state.buf)]]
  h.child_wait(child, [[return not item.refreshing]], { desc = "newer result" })
  child.lua [[pending("new"); pending = nil]]
  eq(vim.NIL, child.lua_get "item.search")
  child.type_keys("$", "e", "q")
  child.lua [[pending("changed"); pending = nil]]
  child.type_keys("<CR>", "$", "e")
  child.lua [[
vim.api.nvim_buf_set_lines(state.buf, 0, 1, false, { "removed" })
pending("changed")
]]
  eq(-1, child.fn.bufnr(files["A.md"]))
end

T["p previews unsaved note bodies without stealing focus and closes on refresh or return"] = function()
  local files = open_queue "![[Queue.base]]"
  child.lua(
    [[
local target = vim.fn.bufadd(...)
vim.fn.bufload(target)
vim.api.nvim_buf_set_lines(target, -1, -1, false, { "Unsaved body" })
item = inline.at_cursor()
inline.refresh(0)
]],
    { files["A.md"] }
  )
  h.child_wait(child, [[return not item.refreshing]], { desc = "body overlay" })
  child.type_keys("<CR>", "p")
  eq(true, child.lua_get "vim.api.nvim_get_current_buf() == panel.buf")
  eq("Unsaved body", child.lua_get "vim.api.nvim_buf_get_lines(panel.preview.buf, 0, -1, false)[1]")
  child.type_keys "G"
  eq(files["A much longer name.md"], child.lua_get "panel.preview.path")
  child.lua [[inline.refresh(state.buf)]]
  eq(vim.NIL, child.lua_get "panel.preview")
  h.child_wait(child, [[return not item.refreshing]], { desc = "preview refreshed" })
  child.type_keys "p"
  eq(true, child.lua_get "panel.preview ~= nil")
  child.type_keys "q"
  eq(vim.NIL, child.lua_get "panel.preview")
  eq(false, child.bo.modified)
end

T["za and zA affect only the focused embed and keep its selection when rows disappear"] = function()
  child.lua [[Obsidian.opts.bases.inline.max_rows = 1]]
  open_queue "![[Queue.base]] ![[Queue.base]]"
  child.type_keys "$"
  child.lua [[
second = inline.at_cursor()
serial = second.query.serial
position = vim.api.nvim_win_get_cursor(source)
]]
  local function check_selection(count, path)
    eq(count, child.lua_get "vim.tbl_count(panel.line_rows)")
    eq(true, child.lua_get "panel.line_items[vim.fn.line('.')] == second")
    if path then
      eq(path, child.lua_get "panel.line_rows[vim.fn.line('.')].file.path")
    else
      eq(true, child.lua_get [[vim.api.nvim_get_current_line():find("collapsed", 1, true) ~= nil]])
    end
  end
  child.type_keys "<CR>"
  check_selection(2, "A.md")
  child.type_keys "za"
  check_selection(1)
  child.type_keys "za"
  check_selection(2, "A.md")
  child.type_keys("zA", "G")
  check_selection(3, "A much longer name.md")
  child.type_keys "za"
  check_selection(1)
  child.type_keys "za"
  check_selection(3, "A.md")
  child.type_keys("G", "zA")
  check_selection(2, "A.md")
  child.type_keys "q"
  eq(true, child.lua_get "vim.deep_equal(position, vim.api.nvim_win_get_cursor(0))")
  eq(true, child.lua_get "second.query.serial == serial")
  eq(false, child.bo.modified)
end

T["source commands collapse, expand and reset one fenced embed across refreshes"] = function()
  child.lua [[Obsidian.opts.bases.inline.max_rows = 1]]
  open_queue [=[![[Queue.base]]
```base
filters: 'status != null'
views:
  - type: list
    name: All
```]=]
  child.api.nvim_win_set_cursor(0, { 4, 2 })
  child.lua [[
item = inline.at_cursor()
fence = state.panels[item.anchor_row]
serial = item.query.serial
]]
  child.cmd "Obsidian bases-inline collapse"
  eq(1, child.lua_get "fence.height")
  eq(0, child.lua_get "vim.tbl_count(fence.line_rows)")
  child.cmd "Obsidian bases-inline focus"
  eq(true, child.lua_get [[vim.api.nvim_get_current_line():find("collapsed", 1, true) ~= nil]])
  child.type_keys "q"
  eq({ 4, 2 }, child.api.nvim_win_get_cursor(0))
  child.cmd "Obsidian bases-inline expand"
  eq(2, child.lua_get "vim.tbl_count(fence.line_rows)")
  eq(true, child.lua_get "item.query.serial == serial")
  child.lua [[previous = item.query.current; inline.refresh(0)]]
  h.child_wait(child, [[return item.query.current ~= previous]], { desc = "expanded embed refreshed" })
  eq(2, child.lua_get "vim.tbl_count(fence.line_rows)")
  child.cmd "Obsidian bases-inline reset"
  eq(1, child.lua_get "vim.tbl_count(fence.line_rows)")
  eq(1, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(false, child.bo.modified)
end

T["retains source display limits when active inline options change"] = function()
  child.lua [[
Obsidian.opts.bases.inline.max_rows = 1
Obsidian.opts.bases.inline.max_width = 30
]]
  open_queue "![[Queue.base]]"
  child.lua [[
Obsidian.opts.bases.inline.max_rows = 4
Obsidian.opts.bases.inline.max_width = 100
item = inline.at_cursor()
previous = item.result
inline.refresh(0)
]]
  h.child_wait(child, [[return item.result ~= previous]], { desc = "refreshed result" })
  eq(1, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(30, child.lua_get "panel.width")
end

T["tracks adjacent linked embeds across insertions but resets on retarget and deletion"] = function()
  open_queue "![[Queue.base]] ![[Queue.base]]"
  child.type_keys "$"
  child.lua [=[
item = inline.at_cursor()
ns = vim.api.nvim_create_namespace "obsidian-bases-links"
function marks() return #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) end
assert(inline.set_display("collapse"))
vim.api.nvim_buf_set_lines(0, 0, 0, false, { "# Title" })
vim.api.nvim_buf_set_text(0, 1, 0, 1, 0, { "![[Queue.base]] " })
inline.refresh(0)
inline.refresh(0)
]=]
  eq(3, child.lua_get "marks()")
  eq(true, child.lua_get "state.items[item.key] == item and item.collapsed and item.anchor_row == 1")
  eq(true, child.lua_get "state.panels[1].line_items[1] ~= item and not state.panels[1].line_items[1].collapsed")
  child.lua [[
local col = item.range.end_col - 2
vim.api.nvim_buf_set_text(0, 1, col, 1, col, { "#Queue" })
inline.refresh(0)
vim.api.nvim_win_set_cursor(0, { 2, col })
other = inline.at_cursor()
assert(not other.collapsed and inline.set_display("collapse"))
]]
  eq(true, child.lua_get "state.items[item.key] == nil and other ~= item")
  child.lua [=[
vim.api.nvim_buf_set_lines(0, 1, -1, false, {})
vim.api.nvim_buf_set_lines(0, 1, -1, false, { "![[Queue.base]] ![[Queue.base]] ![[Queue.base#Queue]]" })
inline.refresh(0)
]=]
  eq(3, child.lua_get "marks()")
  eq(true, child.lua_get "state.items[other.key] == nil")
  child.type_keys "G$"
  eq(true, child.lua_get "not inline.at_cursor().collapsed")
  child.lua [[inline.detach(0)]]
  eq(0, child.lua_get "marks()")
end

T["moves inline display state with its fence and releases only removed markers"] = function()
  open_queue "![[Queue.base]]\n```base\nviews:\n  - name: Original\n```"
  child.lua [[
vim.api.nvim_win_set_cursor(0, { 2, 0 })
item = inline.at_cursor()
ns = vim.api.nvim_create_namespace "obsidian-bases-fences"
function marks() return #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) end
assert(inline.set_display("collapse"))
vim.api.nvim_buf_set_lines(0, 1, 1, false, { "```base", "views:", "  - name: Other", "```" })
inline.refresh(0)
inline.refresh(0)
]]
  eq(2, child.lua_get "marks()")
  eq(true, child.lua_get "state.items[item.key] == item and item.collapsed and item.anchor_row == 8")
  eq(true, child.lua_get "state.panels[4].line_items[1] ~= item and not state.panels[4].line_items[1].collapsed")
  child.lua [[vim.api.nvim_buf_set_lines(0, 5, -1, false, {}); inline.refresh(0)]]
  eq(1, child.lua_get "marks()")
  eq(true, child.lua_get "state.items[item.key] == nil")
  child.lua [[inline.detach(0)]]
  eq(0, child.lua_get "marks()")
end

T["focuses a fenced Base from its body even when its results are below the viewport"] = function()
  open_queue("![[Queue.base]]\n```base\n" .. string.rep("# comment\n", 20) .. [=[
filters: 'status == "waiting"'
views:
  - type: list
    name: Waiting
    order: [file.name]
```]=])
  child.api.nvim_win_set_cursor(0, { 3, 1 })
  child.cmd "Obsidian bases-inline focus"
  eq("obsidian-bases-inline", child.bo.filetype)
  eq(
    "A much longer name.md",
    child.lua_get "inline._panels[vim.api.nvim_get_current_buf()].line_rows[vim.fn.line('.')].file.path"
  )
  child.type_keys "q"
  eq({ 3, 1 }, child.api.nvim_win_get_cursor(0))
end

T["keeps the selection in the same Base when two embeds share a line and result path"] = function()
  open_queue "![[Queue.base]] ![[Queue.base]]"
  child.type_keys("$", "<CR>")
  eq("obsidian-bases-inline", child.bo.filetype)
  eq("A.md", child.lua_get "panel.line_rows[vim.fn.line('.')].file.path")
  h.write("---\nstatus: new\n---", child.Obsidian.dir / "B.md")
  child.lua [[inline.refresh(state.buf, { rescan = true })]]
  h.child_wait(child, [[return vim.tbl_count(panel.line_rows) == 6]], { desc = "both Bases refreshed" })
  eq("A.md", child.lua_get "panel.line_rows[vim.fn.line('.')].file.path")
  eq(true, child.lua_get "vim.fn.line('.') > vim.fn.line('$') / 2")
end

for _, hide in ipairs { "edit", "tabedit" } do
  T["defers hidden inline work and refreshes once with the pinned context after " .. hide] = function()
    local files = open_queue "![[Queue.base]]"
    child.lua [[
Obsidian.opts.bases.inline.debounce_ms = 30
item = inline.at_cursor()
serial = item.query.serial
]]
    child.cmd(hide .. " " .. vim.fn.fnameescape(files["A.md"]))
    child.lua [[
vim.api.nvim_buf_set_lines(0, 1, 2, false, { "status: changed" })
for _ = 1, 3 do vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 }) end
vim.api.nvim_buf_set_lines(state.buf, -1, -1, false, { "new context" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = state.buf })
vim.wait(120)
]]
    eq(true, child.lua_get "state.dirty and not state.timer and item.query.serial == serial")
    child.cmd(hide == "edit" and "buffer #" or "tabprevious")
    h.child_wait(
      child,
      [[
return item.result.groups[1].label == "changed" and panel.floats[source] ~= nil
]],
      { desc = "current result after returning to dashboard" }
    )
    eq(files["Dashboard.md"], child.lua_get "item.query.context.path")
    eq(true, child.lua_get "item.query.context.revision == vim.api.nvim_buf_get_changedtick(state.buf)")
    child.type_keys("<CR>", "q")
    child.lua [[vim.wait(120)]]
    eq(true, child.lua_get "item.query.serial == serial + 1 and not state.dirty")
  end
end

for _, event in ipairs { "created", "renamed" } do
  T["retries an unresolved embed on a matching " .. event .. " event"] = function()
    use_real_worker()
    local files = h.child_mock_vault_contents(child, { ["Note.md"] = "![[Later.base#New]]" })
    child.lua [[Obsidian.opts.bases.inline.enabled = true; vim.cmd.runtime "plugin/obsidian.lua"]]
    child.cmd("edit " .. vim.fn.fnameescape(files["Note.md"]))
    child.lua [[
inline = require "obsidian.bases.inline"
state = inline.get(0)
item = inline.at_cursor()
assert(item.error:find("Base not found", 1, true))
watch = require "obsidian.lsp.watchfiles"
watch.handle { { type = "created", path = tostring(Obsidian.dir / "Other.base") } }
assert(not state.timer)
]]
    local target = child.Obsidian.dir / "Later.base"
    h.write("views:\n  - type: table\n    name: New", target)
    child.lua(
      [[
local kind, path = ...
watch.handle { kind == "created" and { type = kind, path = path }
  or { type = kind, old_path = path .. ".old", new_path = path } }
]],
      { event, tostring(target) }
    )
    h.child_wait(child, [[return item.result and item.result.status == "ready"]], { desc = "newly resolved Base" })
    eq("New", child.lua_get "item.result.view_name")
    eq(true, child.lua_get [[#vim.lsp.get_clients({ name = "obsidian-ls", bufnr = state.panels[0].buf }) > 0]])
  end
end

T["refreshes from unsaved vault data and distinguishes empty and unsupported results"] = function()
  use_real_worker()
  local files = h.child_mock_vault_contents(child, {
    ["Status.base"] = [[filters: 'status == "active"'
views:
  - type: table
    name: Status
    order: [file.name, status]
]],
    ["Empty.base"] = [[filters: 'false'
views:
  - type: table
    name: Empty
]],
    ["Broken.base"] = [[filters: '!nonexistentFunction()'
views:
  - type: table
    name: Broken
]],
    ["Dashboard.md"] = "![[Status.base]]\n![[Empty.base]]\n![[Broken.base]]",
    ["One.md"] = "---\nstatus: active\n---",
    ["Two.md"] = "---\nstatus: done\n---",
  })
  child.lua [[Obsidian.opts.bases.inline.enabled = true; vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Dashboard.md"]))
  local dashboard = child.api.nvim_get_current_buf()
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.inline").get(0)
if not state or vim.tbl_count(state.items) ~= 3 then return false end
local statuses = {}
for _, item in pairs(state.items) do
  if not item.result then return false end
  statuses[item.result.view_name] = item.result.status
end
return statuses.Status == "ready" and statuses.Empty == "ready" and statuses.Broken == "unsupported"
]],
    { timeout = 5000, desc = "inline empty and unsupported states" }
  )
  local text = rendered_text(dashboard)
  eq(true, text:find("No results", 1, true) ~= nil)
  eq(true, text:find("nonexistentFunction", 1, true) ~= nil)

  child.cmd("split " .. vim.fn.fnameescape(files["Status.base"]))
  local definition_buf = child.api.nvim_get_current_buf()
  child.api.nvim_buf_set_lines(definition_buf, 0, 1, false, { [[filters: 'status == "done"']] })
  child.api.nvim_exec_autocmds("TextChanged", { buffer = definition_buf })
  h.child_wait(
    child,
    ([=[
local state = require("obsidian.bases.inline").get(%d)
for _, item in pairs(state.items) do
  if item.result and item.result.view_name == "Status" and item.result.status == "ready" then
    return #item.result.rows == 1 and item.result.rows[1].file.name == "Two"
  end
end
return false
]=]):format(dashboard),
    { timeout = 5000, desc = "unsaved definition refresh" }
  )
  child.api.nvim_buf_set_lines(definition_buf, 0, 1, false, { [[filters: 'status == "active"']] })
  child.api.nvim_exec_autocmds("TextChanged", { buffer = definition_buf })

  child.cmd("edit " .. vim.fn.fnameescape(files["Two.md"]))
  local data_buf = child.api.nvim_get_current_buf()
  child.api.nvim_buf_set_lines(data_buf, 1, 2, false, { "status: active" })
  child.api.nvim_exec_autocmds("TextChanged", { buffer = data_buf })
  h.child_wait(
    child,
    ([=[
local state = require("obsidian.bases.inline").get(%d)
for _, item in pairs(state.items) do
  if item.result and item.result.view_name == "Status" then
    return item.result.status == "ready" and #item.result.rows == 2
  end
end
return false
]=]):format(dashboard),
    { timeout = 5000, desc = "unsaved data refresh" }
  )
  eq({ "---", "status: done", "---" }, vim.fn.readfile(files["Two.md"]))
end

T["keeps verified rows stale only while the same linked definition is invalid"] = function()
  local files = open_queue "![[Queue.base]]"
  child.lua(
    [[
item = inline.at_cursor()
base = vim.fn.bufadd(...)
vim.fn.bufload(base)
original = vim.api.nvim_buf_get_lines(base, 0, -1, false)
vim.api.nvim_buf_set_lines(base, 0, -1, false, { "views: []" })
inline.refresh(0)
inline.refresh(0)
]],
    { files["Queue.base"] }
  )
  eq("invalid", child.lua_get "item.result.status")
  eq("stale", child.lua_get "item.result.freshness")
  eq(2, child.lua_get "vim.tbl_count(panel.line_rows)")
  local text = rendered_text(child.api.nvim_get_current_buf())
  eq(true, text:find("Showing stale results", 1, true) ~= nil)
  eq(true, text:find("invalid Base definition: views", 1, true) ~= nil)
  eq(1, child.lua_get "#item.result.diagnostics")
  child.lua [[
vim.api.nvim_buf_set_lines(base, 0, -1, false, original)
inline.refresh(0)
]]
  h.child_wait(child, [[return item.result.status == "ready"]], { desc = "repaired definition" })
  child.lua [=[
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "![[Missing.base]]" })
inline.refresh(0)
]=]
  eq(0, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(vim.NIL, child.lua_get "inline.at_cursor().result")
end

T["clears rows when the definition cannot be read rather than parsed"] = function()
  open_queue "![[Queue.base]]"
  child.lua [[
local resolver = require "obsidian.bases.resolver"
local load = resolver.load
resolver.load = function() return nil, "invalid Base definition: could not read file" end
inline.refresh(0)
resolver.load = load
]]
  eq(0, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(vim.NIL, child.lua_get "inline.at_cursor().result")
end

T["retains a stale fenced Base through invalid YAML but not removal"] = function()
  open_queue "![[Queue.base]]\n```base\nviews:\n  - type: table\n```"
  child.lua [[
vim.api.nvim_win_set_cursor(0, { 3, 0 })
vim.api.nvim_buf_set_lines(0, 2, 4, false, { "views: []" })
inline.refresh(0)
]]
  eq("stale", child.lua_get "inline.at_cursor().result.freshness")
  eq(true, child.lua_get "next(state.panels[3].line_rows) ~= nil")
  child.lua [[
vim.api.nvim_buf_set_lines(0, 1, -1, false, {})
inline.refresh(0)
]]
  eq(1, child.lua_get "vim.tbl_count(state.panels)")
end

T["does not carry verified rows to a different file reached by the same shortest-path link"] = function()
  local files = open_queue "![[Queue.base]]"
  h.child_mock_vault_contents(child, { ["Nested/Queue.base"] = "views: []" })
  vim.fn.delete(files["Queue.base"])
  child.lua [[inline.refresh(0)]]
  eq(0, child.lua_get "vim.tbl_count(panel.line_rows)")
  eq(vim.NIL, child.lua_get "inline.at_cursor().result")
  eq(true, child.lua_get [[inline.at_cursor().error:find("invalid Base definition", 1, true) ~= nil]])
end

T["manual refresh rediscovers short paths before evaluating even if all were missing"] = function()
  local files = h.child_mock_vault_contents(child, { ["Note.md"] = "![[Later.base]]" })
  child.lua [[
Obsidian.opts.bases.inline.enabled = true
require("obsidian.lsp.watchfiles").handle = function() return {} end
vim.cmd.runtime "plugin/obsidian.lua"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Note.md"]))
  child.lua [[inline = require "obsidian.bases.inline"]]
  eq(true, child.lua_get [[inline.at_cursor().error:find("not found", 1, true) ~= nil]])
  local definition = "views:\n  - name: Added"
  h.child_mock_vault_contents(child, { ["Nested/Later.base"] = definition })
  child.cmd "Obsidian bases-inline refresh"
  h.child_wait(child, [[local r = inline.at_cursor().result; return r and r.status == "ready"]], { desc = "new Base" })
  h.child_mock_vault_contents(child, { ["Other/Later.base"] = definition })
  child.cmd "Obsidian bases-inline refresh"
  eq(true, child.lua_get [[inline.at_cursor().error:find("ambiguous", 1, true) ~= nil]])
  eq(vim.NIL, child.lua_get "inline.at_cursor().result")
end

T["renders missing evaluator backends as diagnostics instead of empty results"] = function()
  local files = h.child_mock_vault_contents(child, {
    ["Backend.base"] = "views:\n  - type: table\n    name: Backend",
    ["Note.md"] = "![[Backend.base]]",
  })
  child.lua [[
require("obsidian.bases.worker")._set_paths { dependency = "/definitely/missing/package.json" }
Obsidian.opts.bases.inline.enabled = true
vim.cmd.runtime "plugin/obsidian.lua"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Note.md"]))
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.inline").get(0)
local item = state and vim.tbl_values(state.items)[1]
return item and item.result and item.result.status == "backend_unavailable"
]],
    { desc = "inline missing backend diagnostic" }
  )
  local text = rendered_text(child.api.nvim_get_current_buf())
  eq(true, text:find "obsidian%-bases%-expression@0%.2%.0 is not installed" ~= nil)
  eq(false, text:find("No results", 1, true) ~= nil)
end

local function open_pending(note)
  local files = h.child_mock_vault_contents(child, {
    ["Pending.base"] = "views:\n  - type: table\n    name: Pending",
    ["Note.md"] = note,
  })
  child.lua [[
local query = require "obsidian.bases.query"
_G.bases_inline_original_query_new = query.new
_G.bases_inline_disposed = 0
_G.bases_inline_callbacks = {}
query.new = function(_, _, callback)
  local instance = { current = nil, callback = callback }
  function instance:refresh()
    self.callback({
      status = "refreshing", freshness = "current", completeness = "partial",
      backend = { name = "test", version = "1" }, view_name = "Pending", view_type = "table",
      columns = { { label = "file.name" } }, rows = {}, diagnostics = {}, source_count = 0, matched_count = 0,
    })
    _G.bases_inline_callbacks[#_G.bases_inline_callbacks + 1] = self.callback
  end
  function instance:dispose() _G.bases_inline_disposed = _G.bases_inline_disposed + 1 end
  return instance
end
Obsidian.opts.bases.inline.enabled = true
vim.cmd.runtime "plugin/obsidian.lua"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Note.md"]))
  child.lua [[
inline = require "obsidian.bases.inline"
state = inline.get(0)
panel = state.panels[0]
source = vim.api.nvim_get_current_win()
function finish(item)
  item.query.callback {
    status = "ready", freshness = "current", view_name = "Pending", view_type = "table",
    columns = { { label = "file.name" } }, rows = { { path = "Result.md", cells = { "Result" } } },
  }
end
]]
end

T["follows the requested loading embed as neighboring results arrive first"] = function()
  open_pending "![[Pending.base]] ![[Pending.base]]"
  child.lua [[first = inline.at_cursor()]]
  child.type_keys "$"
  child.lua [[second = inline.at_cursor()]]
  child.cmd "Obsidian bases-inline focus"
  eq(true, child.lua_get "vim.fn.line('.') == second.first_line")
  child.lua [[finish(first)]]
  eq(true, child.lua_get "vim.fn.line('.') == second.first_line")
  child.lua [[finish(second)]]
  eq(true, child.lua_get "panel.line_rows[vim.fn.line('.')] == second.result.rows[1]")
  child.type_keys "q"
  eq(true, child.lua_get "source == vim.api.nvim_get_current_win()")
end

T["does not move the cursor after leaving the loading heading or the panel"] = function()
  open_pending "![[Pending.base]]\n![[Pending.base]]"
  child.lua [[first = inline.at_cursor()]]
  child.type_keys("<CR>", "j")
  eq(2, child.fn.line ".")
  child.lua [[finish(first)]]
  eq(2, child.fn.line ".")
  child.type_keys("q", "j")
  child.lua [[second = inline.at_cursor()]]
  child.type_keys("<CR>", "q")
  child.lua [[finish(second)]]
  eq(true, child.lua_get "source == vim.api.nvim_get_current_win()")
  eq({ 2, 0 }, child.api.nvim_win_get_cursor(0))
end

T["rejects obsolete callbacks and cleans up removed embeds"] = function()
  open_pending "![[Pending.base]]"
  local note = child.api.nvim_get_current_buf()
  eq(1, child.lua_get "#_G.bases_inline_callbacks")
  child.api.nvim_buf_set_lines(note, 0, -1, false, { "embed removed" })
  child.lua [[require("obsidian.bases.inline")._refresh_now(require("obsidian.bases.inline").get(0), false)]]
  child.lua [[
_G.bases_inline_callbacks[1]({
  status = "ready", freshness = "current", completeness = "complete",
  backend = { name = "test", version = "1" }, view_name = "Late", view_type = "table",
  columns = { { label = "file.name" } }, rows = {}, diagnostics = {}, source_count = 0, matched_count = 0,
})
]]
  eq(1, child.lua_get "bases_inline_disposed")
  eq(0, child.lua_get [[vim.tbl_count(require("obsidian.bases.inline").get(0).items)]])
  eq("", rendered_text(note))
  child.api.nvim_buf_delete(note, { force = true })
  eq(vim.NIL, child.lua_get(([[require("obsidian.bases.inline").get(%d)]]):format(note)))
end

T["surfaces ignored and outside-vault resolution failures at the embed"] = function()
  local outside = vim.fn.tempname() .. ".base"
  vim.fn.writefile({ "views:", "  - type: table" }, outside)
  local files = h.child_mock_vault_contents(child, {
    ["Ignored/Hidden.base"] = "views:\n  - type: table",
    ["Note.md"] = "![[Ignored/Hidden.base]]\n![[" .. outside .. "]]",
  })
  child.lua [[
Obsidian.opts.file.ignore_filters = { "Ignored/**" }
Obsidian.opts.bases.inline.enabled = true
vim.cmd.runtime "plugin/obsidian.lua"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Note.md"]))
  local note = child.api.nvim_get_current_buf()
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.inline").get(0)
return state and vim.tbl_count(state.items) == 2
]],
    { desc = "inline resolution diagnostics" }
  )
  local text = rendered_text(note)
  eq(true, text:find("Base not found", 1, true) ~= nil)
  eq(true, text:find("outside the vault", 1, true) ~= nil)
  vim.fn.delete(outside)
end

return T
