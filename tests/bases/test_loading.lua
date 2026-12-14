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

T["setup and ordinary definitions leave Bases unloaded; raw files load only the editor"] = function()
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
  h.child_wait(child, [[return #vim.diagnostic.get(0) > 0]], { desc = "raw Base validation" })
  local loaded = loaded_modules()
  table.sort(loaded)
  eq({ "obsidian.bases.editor", "obsidian.bases.validation" }, loaded)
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

local function bases_health(paths)
  child.lua([[require("obsidian.bases.worker")._set_paths(...)]], { paths })
  child.cmd "checkhealth obsidian"
  h.child_wait(child, [[return vim.fn.search("^\\[Compatibility\\]", "nw") > 0]], { desc = "obsidian health report" })
  local report = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  local section = assert(report:match "%[Bases %(optional%)%](.-)%[Audio recorder%]")
  eq(nil, section:find("ERROR", 1, true))
  return section
end

T["checkhealth reports the installed version rather than the pin and notices manifest changes"] = function()
  local files = h.child_mock_vault_contents(child, { ["package.json"] = '{"version":"9.8.7"}' })
  local path = files["package.json"]
  local health = bases_health { dependency = path }
  eq(true, health:find("runtime/obsidian-bases-worker.mjs", 1, true) ~= nil)
  eq(true, health:find("obsidian-bases-expression: 9.8.7 (expected", 1, true) ~= nil)
  eq(true, health:find("npm install --ignore-scripts", 1, true) ~= nil)
  h.write("invalid manifest", path)
  eq("unknown", child.lua_get [[require("obsidian.bases.worker").status().version]])
end

T["checkhealth gives non-fatal guidance without Node, worker or package"] = function()
  local health = bases_health { node = "", worker = "/missing/worker.mjs", dependency = "/missing/package.json" }
  eq(true, health:find("Node.js not found", 1, true) ~= nil)
  eq(true, health:find("worker not found", 1, true) ~= nil)
  eq(true, health:find("npm install --ignore-scripts", 1, true) ~= nil)
end

return T
