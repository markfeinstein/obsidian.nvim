local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  pre_case = [[
function diagnostics()
  return vim.diagnostic.get(0, { namespace = vim.api.nvim_get_namespaces()["obsidian.bases.editor"] })
end
]],
}

local function edit(contents)
  local files = h.child_mock_vault_contents(child, { ["Notes.base"] = contents })
  child.cmd("edit " .. vim.fn.fnameescape(files["Notes.base"]))
end

T["raw and new Bases use YAML syntax without replacing a custom filetype"] = function()
  edit "views: []"
  eq("yaml", child.bo.filetype)
  eq("yaml", child.b.current_syntax)
  eq(false, child.bo.modified)
  child.cmd("edit " .. vim.fn.fnameescape(tostring(child.Obsidian.dir / "New.base")))
  eq("yaml", child.bo.filetype)
  child.lua [[vim.filetype.add { extension = { base = "custom" } }]]
  child.cmd("edit " .. vim.fn.fnameescape(tostring(child.Obsidian.dir / "Custom.base")))
  eq("custom", child.bo.filetype)
end

T["all views, formulas and nested filters report errors at their own scalars"] = function()
  edit [[formulas:
  bad: 'status =='
  good: 'note.hours + 1'
filters:
  and:
    - file.tags.contains(
    - or:
        - file.ext == "md"
        - not: 'status =='
views:
  - type: table
  - type: custom
    filters: 'status =='
    sort:
      - property: file.name
        direction: sideways]]
  h.child_wait(child, [[return #diagnostics() == 5]], { desc = "Node expression and schema diagnostics" })
  local items = child.lua_get "diagnostics()"
  local expected = {
    [1] = "formulas.bad",
    [5] = "filters.and[1]",
    [8] = "filters.and[2].or[2].not",
    [12] = "views[2].filters",
    [15] = "views[2].sort[1].direction",
  }
  for _, item in ipairs(items) do
    eq("Obsidian Bases", item.source)
    eq(vim.diagnostic.severity.ERROR, item.severity)
    eq(true, vim.startswith(item.message, expected[item.lnum] .. ": "))
    eq(true, item.col > 0 and item.end_col > item.col)
    expected[item.lnum] = nil
  end
  eq({}, expected)
  eq(
    true,
    child.lua_get [[package.loaded["obsidian.bases.worker"] == nil and package.loaded["obsidian.index.files"] == nil]]
  )
end

T["diagnostics refresh on unsaved edits, leaving other namespaces untouched"] = function()
  edit "views:\n  - type: table\n    order: {bad"
  h.child_wait(child, [[return #diagnostics() == 1]], { desc = "malformed YAML" })
  eq(2, child.lua_get "diagnostics()[1].lnum")
  eq(true, child.lua_get [[diagnostics()[1].message:find("YAML:", 1, true) ~= nil]])
  child.lua [[
local ns = vim.api.nvim_create_namespace "other"
vim.diagnostic.set(ns, 0, { { lnum = 0, col = 0, message = "keep me" } })
vim.api.nvim_buf_set_lines(0, 2, -1, false, { "    order: [file.name]" })
vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 })
]]
  h.child_wait(child, [[return #diagnostics() == 0]], { desc = "clearing fixed diagnostics" })
  eq("keep me", child.lua_get "vim.diagnostic.get(0)[1].message")
  eq(true, child.bo.modified)
end

T["debounces repeated changes and rejects stale and detached compiler results"] = function()
  child.lua [[
checks = {}
require("obsidian.bases.validation").check = function(_, publish)
  checks[#checks + 1] = publish
  return { kill = function() kills = (kills or 0) + 1 end }
end
]]
  edit "views: []"
  child.lua [[
for _ = 1, 5 do vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 }) end
]]
  h.child_wait(child, [[return #checks == 1]], { desc = "first debounced check" })
  child.lua [[
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "views: [bad]" })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0 })
]]
  h.child_wait(child, [[return #checks == 2]], { desc = "replacement check" })
  child.lua [[
checks[1]({ { lnum = 0, col = 0, message = "stale" } })
assert(#diagnostics() == 0)
vim.cmd.file "Renamed.txt"
checks[2]({ { lnum = 0, col = 0, message = "detached" } })
]]
  eq(2, child.lua_get "kills")
  eq(0, child.lua_get "#diagnostics()")
end

T["missing Node leaves schema checks active with one actionable warning"] = function()
  child.lua [[vim.env.PATH = ""]]
  edit "filters: 'bad ('\nviews: []"
  h.child_wait(child, [[return #diagnostics() == 2]], { desc = "degraded checks" })
  local items = child.lua_get "diagnostics()"
  eq(1, items[1].lnum)
  eq(true, vim.startswith(items[1].message, "views:"))
  eq(vim.diagnostic.severity.WARN, items[2].severity)
  eq(true, items[2].message:find(":checkhealth obsidian", 1, true) ~= nil)
end

return T
