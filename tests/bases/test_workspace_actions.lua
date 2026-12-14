local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

local function ready()
  h.child_wait(
    child,
    [[
    local state = require("obsidian.bases.workspace").get(0)
    return state and state.result and state.result.status == "ready"
  ]],
    { timeout = 5000, desc = "ready workspace" }
  )
end

local function open(files)
  local paths = h.child_mock_vault_contents(child, files)
  child.lua [[vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd("Obsidian bases " .. vim.fn.fnameescape(paths["Tasks.base"]))
  ready()
  return paths
end

for _, kind in ipairs { "unrecognized", "kanban", "table" } do
  T["guards against unsafe edits on " .. kind] = function()
    local value = kind == "table" and "[[a, b], [c]]" or "original"
    local paths = open {
      ["Tasks.base"] = ([[filters: 'file.ext == "md"'
views:
  - type: %s
    order: [items]
]]):format(kind),
      ["One.md"] = "---\nitems: " .. value .. "\n---",
    }
    child.lua [[
      prompts = 0
      vim.ui.input = function(opts, cb) prompts = prompts + 1; cb(opts.default) end
      vim.ui.select = function() prompts = prompts + 1 end
    ]]
    child.type_keys "e"
    if kind ~= "table" then
      child.type_keys "t"
    end
    eq(0, child.lua_get "prompts")
    eq("items: " .. value, vim.fn.readfile(paths["One.md"])[2])
  end
end

return T
