local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault()

local function open(contents)
  local files = h.child_mock_vault_contents(child, contents)
  child.cmd("edit " .. vim.fn.fnameescape(files["Tasks.base"]))
end

local function complete(lines, lead)
  return child.lua(
    [[
local lines, lead = ...
local row
for i, line in ipairs(lines) do
  local col = line:find("@", 1, true)
  if col then
    row = { i, col - 1 }
    lines[i] = line:gsub("@", " ")
  end
end
vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
vim.api.nvim_win_set_cursor(0, row)
return require("obsidian.bases.completion").complete(0, lead)
]],
    { lines, lead }
  )
end

T["native omni completion inserts file metadata and unsaved formulas"] = function()
  open { ["Tasks.base"] = "views:\n  - type: table" }
  child.type_keys "ggOformulas:<CR><C-u>  estimate: '10'<Esc>"
  child.type_keys("Go<C-u>    order: [file.mt", "<C-x><C-o>", "<C-y>")
  eq("    order: [file.mtime", child.api.nvim_get_current_line())
  child.type_keys(", formula.es", "<C-x><C-o>", "<C-y>", "]<Esc>")
  eq("    order: [file.mtime, formula.estimate]", child.api.nvim_get_current_line())
end

T["suggests scoped declared and indexed properties, excluding ignored notes"] = function()
  child.lua [[
Obsidian.opts.sync.config_dir = ".meta"
Obsidian.opts.file.ignore_filters = { "private/**" }
]]
  open {
    ["Tasks.base"] = "views:\n  - type: table",
    [".meta/types.json"] = '{"types":{"effort":"number", "due date":"date"}}',
    ["Task.md"] = "---\neditor: Chris\n---\n",
    ["private/Secret.md"] = "---\nexcluded: true\n---\n",
    [".meta/Config.md"] = "---\nextra: true\n---\n",
  }
  child.type_keys "i"
  h.child_wait(child, [[return require("obsidian.index.files").peek() ~= nil]], { desc = "insert-time property index" })
  child.type_keys("<Esc>ggOfilters: 'note.du", "<C-x><C-o>", "<C-y>", "'<Esc>")
  eq([[filters: 'note["due date"]']], child.api.nvim_get_current_line())
  eq({ "note.editor", "note.effort" }, complete({ "filters: '@'" }, "note.e"))
  eq({ "file.properties.editor" }, complete({ "filters: '@'" }, "file.properties.ed"))
  eq({ "editor", "effort" }, complete({ "views:", "  - type: table", "    sort:", "      - property: @" }, "e"))
  eq({ "note.due date" }, complete({ "views:", "  - type: table", "    order:", "      - @" }, "note.du"))
  eq({ 'note["due date"]' }, complete({ "formulas:", "  due: '@'" }, "note.du"))
  eq({ "effort" }, complete({ "properties:", "  @", "views: [{type: table}]" }, "eff"))
  eq(false, child.lua_get [[package.loaded["obsidian.bases.worker"] ~= nil]])
end

T["watched frontmatter changes update names without leaking them to non-vault Bases"] = function()
  open { ["Tasks.base"] = "", ["Task.md"] = "---\nprevious: 1\n---" }
  child.type_keys "i"
  h.child_wait(child, [[return require("obsidian.index.files").peek() ~= nil]], { desc = "initial property index" })
  child.type_keys "<Esc>"
  eq({ "previous" }, complete({ "filters: @" }, "pre"))
  child.lua [[
local path = tostring(Obsidian.dir / "Task.md")
vim.fn.writefile({ "---", "priority: 1", "---" }, path)
require("obsidian.lsp.watchfiles").handle { { path = path, type = "changed" } }
]]
  eq({ "priority" }, complete({ "filters: @" }, "pr"))
  child.api.nvim_buf_set_name(0, vim.fn.tempname() .. ".base")
  eq({}, complete({ "filters: @" }, "pr"))
end

T["expression and property contexts exclude string contents and unrelated fields"] = function()
  open { ["Tasks.base"] = "" }
  eq({ "file.name" }, complete({ "filters:", "  and:", "    - '@'" }, "file.n"))
  eq({ "file.name" }, complete({ "views:", "  - type: table", "    summaries:", "      @" }, "file.n"))
  eq({ "file.name" }, complete({ "formulas:", "  title: |", "    @" }, "file.n"))
  eq({ "formula.Total" }, complete({ "formulas: {Total: 1}", "views:", "  - type: table", "    filters: @" }, "form"))
  eq({ "note.cost" }, complete({ "properties:", "  note.cost: {}", "formulas:", "  total: '@'" }, "note.c"))
  eq({}, complete({ "formulas:", "  total: '@'" }, "formula.t"))
  eq({ "file.name" }, complete({ "views:", "  - type: table", "    groupBy:", "      property: @" }, "file.n"))
  eq({}, complete({ "views:", "  - type: table", "    name: @" }, "file.n"))
  eq({}, complete({ "filters: 'status == \"@\"'" }, "file.n"))
  eq({}, complete({ "filters: 'ok' # @" }, "file.n"))
  eq({}, complete({ "properties:", "  status:", "    displayName: @" }, "file.n"))
end

T["existing completion settings win, and detaching undoes only our own setting"] = function()
  child.cmd "setglobal omnifunc=MyOmni"
  open { ["Tasks.base"] = "views: []" }
  eq("MyOmni", child.bo.omnifunc)
  eq(true, child.bo.completefunc:find("obsidian.bases.completion", 1, true) ~= nil)
  child.cmd "file Renamed.txt"
  eq("", child.bo.completefunc)
  child.cmd "setlocal completefunc=MyComplete"
  child.cmd "file Renamed.base"
  eq("MyOmni", child.bo.omnifunc)
  eq("MyComplete", child.bo.completefunc)
  child.cmd "file Again.txt"
  eq("MyComplete", child.bo.completefunc)
end

return T
