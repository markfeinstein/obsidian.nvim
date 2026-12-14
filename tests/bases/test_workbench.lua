local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

local function ready()
  h.child_wait(child, [[return ws.result and ws.result.status == "ready"]], { desc = "workbench result" })
end

local function open()
  local paths = h.child_mock_vault_contents(child, {
    ["Notes.base"] = [[filters: 'file.ext == "md"'
formulas:
  points: 'hours * 2'
views:
  - type: table
    name: Focus
    order: [file.name, hours]
    limit: 1
  - type: table
    name: All
    order: [file.name]
]],
    ["A.md"] = "---\nhours: 1\nstate: planned\n---\nFirst note",
    ["B.md"] = "---\nhours: 5\nstate: active\n---\nSecond note\n[[A]]",
  })
  child.lua [[vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd "Obsidian bases Notes.base"
  child.lua [[
    ws = assert(require("obsidian.bases.workspace").get(0))
    vim.ui.select = function(items, opts, cb)
      local label = table.remove(answers, 1)
      for i, item in ipairs(items) do
        if (opts.format_item and opts.format_item(item) or item) == label then
          return cb(item, i)
        end
      end
      error("choice missing: " .. label)
    end
    vim.ui.input = function(_, cb) cb(table.remove(answers, 1)) end
  ]]
  ready()
  return paths
end

local function choose(key, ...)
  child.lua("answers = ...", { { ... } })
  child.type_keys(key)
  ready()
  eq(0, child.lua_get "#answers")
end

T["column changes preserve the source and reset on view switch"] = function()
  local paths = open()
  local source = vim.fn.readfile(paths["Notes.base"])
  choose("c", "Hide hours")
  eq({ "A" }, child.lua_get "ws.result.rows[1].cells")
  choose("c", "Show formula.points")
  choose("c", "Show file.backlinks")
  eq({ "A", "2", "B.md" }, child.lua_get "ws.result.rows[1].cells")
  choose("c", "Show state")
  eq("planned", child.lua_get "ws.result.rows[1].cells[4]")
  local initial = child.lua_get "ws.column_spans[1].finish"
  child.type_keys "+"
  eq(initial + 4, child.lua_get "ws.column_spans[1].finish")
  child.type_keys "-"
  eq(initial, child.lua_get "ws.column_spans[1].finish")
  child.type_keys "+"
  child.type_keys "="
  eq(initial, child.lua_get "ws.column_spans[1].finish")
  choose "r"
  eq(4, child.lua_get "#ws.result.columns")
  choose("c", "Reset columns and widths")
  eq({ "A", "1" }, child.lua_get "ws.result.rows[1].cells")
  choose("c", "Show state")
  choose("v", "All")
  eq(1, child.lua_get "#ws.result.columns")
  eq(source, vim.fn.readfile(paths["Notes.base"]))
end

T["hiding the temporary backlinks column does not change its active sort"] = function()
  open()
  choose("c", "Show file.backlinks")
  choose("s", "file.backlinks · ASC")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("c", "Hide file.backlinks")
  eq({ "B", "5" }, child.lua_get "ws.result.rows[1].cells")
end

T["builds all or any filters on hidden fields before the saved limit"] = function()
  local paths = open()
  local source = vim.fn.readfile(paths["Notes.base"])
  choose("f", "formula.points", ">=", "10")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("f", "state", "contains", "Plan")
  eq(0, child.lua_get "#ws.result.rows")
  choose("f", "Match any rule")
  eq(2, child.lua_get "ws.result.matched_count")
  choose("f", "Remove: state contains Plan")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("f", "Clear rules")
  eq("A", child.lua_get "ws.result.rows[1].cells[1]")
  choose("f", "file.backlinks", "is empty")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("v", "All")
  eq(2, child.lua_get "#ws.result.rows")
  eq(source, vim.fn.readfile(paths["Notes.base"]))
end

return T
