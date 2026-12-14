local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault()

local function loaded_modules()
  return child.lua [[
local loaded = {}
for name in pairs(package.loaded) do
  if name:match("^obsidian%.bases") or name == "obsidian.index.files" then
    loaded[#loaded + 1] = name
  end
end
return loaded
]]
end

T["setup, ordinary definitions and disabled standalone files leave Bases unloaded"] = function()
  eq({}, loaded_modules())
  local files = h.child_mock_vault_contents(child, {
    ["Plain.md"] = "no links here",
    ["Plain.base"] = "views: []",
  })
  child.cmd("edit " .. vim.fn.fnameescape(files["Plain.md"]))
  local locations = child.lua [[
local locations
require("obsidian.lsp.handlers.definition")({
  textDocument = { uri = vim.uri_from_bufnr(0) },
  position = { line = 0, character = 0 },
}, function(_, result) locations = result end)
return locations
]]
  eq({}, locations)
  eq({}, loaded_modules())
  child.cmd("edit " .. vim.fn.fnameescape(files["Plain.base"]))
  eq({}, loaded_modules())
end

T["completion and failed opens do not load renderers or the evaluator"] = function()
  child.lua [[
local bases = require "obsidian.bases"
bases.complete("")
assert(not bases.open("Missing.base"))
]]
  local loaded = loaded_modules()
  for _, module in ipairs { "workspace", "inline", "worker" } do
    eq(false, vim.list_contains(loaded, "obsidian.bases." .. module))
  end
end

return T
