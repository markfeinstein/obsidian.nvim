local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  pre_case = [[vim.cmd.runtime "plugin/obsidian.lua"]],
  post_case = [[
local workspace = package.loaded["obsidian.bases.workspace"]
if workspace then workspace.close_all() end
]],
}

local function complete(arg)
  return child.fn.getcompletion("Obsidian bases " .. arg, "cmdline")
end

T["escaped path and named view completions round-trip through the command"] = function()
  local files = h.child_mock_vault_contents(child, {
    ["My Bases/Active Tasks.base"] = [[views:
  - type: table
    name: To Do
  - type: list
    name: Done
  - type: table
  - type: table
    name: Done]],
  })
  local path = [[My\ Bases/Active\ Tasks.base]]
  eq({ path }, complete [[my\ ba]])
  eq({ path .. "#Done", path .. [[#To\ Do]] }, complete(path .. "#"))
  local targets = complete(path .. [[#to\ d]])
  eq({ path .. [[#To\ Do]] }, targets)
  eq(false, child.lua_get [[package.loaded["obsidian.bases.workspace"] ~= nil]])
  child.cmd("Obsidian bases " .. targets[1])
  eq("To Do", child.lua_get [[require("obsidian.bases.workspace").get(0).spec.view]])
  eq(files["My Bases/Active Tasks.base"], child.lua_get [[require("obsidian.bases.workspace").get(0).spec.path]])
end

T["views use unsaved definitions and do not guess ambiguous or invalid targets"] = function()
  local definition = "views:\n  - name: Saved"
  local files = h.child_mock_vault_contents(child, {
    ["A/Tasks.base"] = definition,
    ["B/Tasks.base"] = definition,
    ["Invalid.base"] = "views: []",
  })
  eq({}, complete "Tasks.base#")
  eq({}, complete "Invalid.base#")
  eq({}, complete "Missing.base#")
  child.cmd("edit " .. vim.fn.fnameescape(files["A/Tasks.base"]))
  child.api.nvim_buf_set_lines(0, 1, -1, false, { "  - name: New Name" })
  eq({ [[Tasks#New\ Name]] }, complete "Tasks#")
end

T["file and view completions skip ignored, internal and out-of-vault paths"] = function()
  local definition = "views:\n  - name: Secret"
  h.child_mock_vault_contents(child, {
    [".git/Secret.base"] = definition,
    [".meta/Secret.base"] = definition,
    ["private/Secret.base"] = definition,
    ["Visible.base"] = definition,
  })
  child.lua [[
Obsidian.opts.sync.config_dir = ".meta"
Obsidian.opts.file.ignore_filters = { "private/**" }
assert(vim.uv.fs_symlink(vim.fs.joinpath(vim.uv.cwd(), "package.json"), tostring(Obsidian.dir / "Escape.base")))
]]
  eq({ "Visible.base" }, complete ".base")
  for _, prefix in ipairs { ".git/Secret", ".meta/Secret", "private/Secret", "Escape" } do
    eq({}, complete(prefix .. ".base#"))
  end
  child.lua [[vim.api.nvim_buf_set_name(0, vim.fs.joinpath(vim.uv.cwd(), "outside.md"))]]
  eq({}, complete ".base")
  eq({}, complete "Visible.base#")
end

T["the cap counts eligible matches rather than the first 200 files"] = function()
  local contents = { ["nested/Last.base"] = "" }
  for i = 1, 201 do
    contents["Other" .. i .. ".base"] = ""
  end
  h.child_mock_vault_contents(child, contents)
  eq(200, #complete ".base")
  eq({ "nested/Last.base" }, complete "last")
  child.lua [[Obsidian.opts.file.ignore_filters = { "Other*.base" }]]
  eq({ "nested/Last.base" }, complete ".base")
end

T["bases-inline includes collapse, expand and reset alongside existing actions"] = function()
  local actions = child.fn.getcompletion("Obsidian bases-inline ", "cmdline")
  table.sort(actions)
  eq({ "collapse", "disable", "enable", "expand", "focus", "refresh", "reset", "toggle" }, actions)
  eq({ "reset" }, child.fn.getcompletion("Obsidian bases-inline res", "cmdline"))
end

return T
