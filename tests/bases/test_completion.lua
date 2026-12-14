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

local function warm_files()
  h.child_await(child, [[require("obsidian.index.files").get(function(rows, err) assert(rows, err); done() end)]])
end

for _, warm in ipairs { true, false } do
  T["shortest embeds and completion share filename discovery with a " .. (warm and "warm" or "cold") .. " vault"] = function()
    h.child_mock_vault_contents(child, {
      ["A/One.base"] = "views:\n  - name: Active",
      ["B/Two.base"] = "views:\n  - name: Active",
      ["A/Note.md"] = "body",
    })
    if warm then
      warm_files()
    end
    child.lua [=[
local dir = vim.fs.dir
walks = 0
vim.fs.dir = function(path, ...)
  if path == tostring(Obsidian.dir) then walks = walks + 1 end
  return dir(path, ...)
end
vim.api.nvim_buf_set_name(0, tostring(Obsidian.dir / "Dashboard.md"))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "![[One.base]]", "![[Two.base]]", "![[Missing.base]]" })
for i = 1, 2 do
  vim.api.nvim_buf_set_lines(0, 3, -1, false, { "body " .. i })
  local found = require("obsidian.bases.embed").discover(0)
  assert(#found == 3 and found[1].spec and found[2].spec and not found[3].spec)
  require("obsidian.lsp.watchfiles").handle { { type = "changed", path = tostring(Obsidian.dir / "A/Note.md") } }
end
]=]
    eq({ "A/One.base", "B/Two.base" }, complete ".base")
    eq({ "One#Active" }, complete "One#")
    eq(warm and 0 or 1, child.lua_get "walks")
    eq(warm, child.lua_get [[require("obsidian.index.files").peek() ~= nil]])
  end
end

T["completion sees newly written nested Bases without a file watcher"] = function()
  child.lua [[require("obsidian.lsp.watchfiles").handle = function() return {} end]]
  eq({}, complete ".base")
  local path = tostring(child.Obsidian.dir / "templates/Later.base")
  child.cmd("edit " .. vim.fn.fnameescape(path))
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "views:", "  - name: New" })
  child.cmd "silent write"
  eq({ "templates/Later.base" }, complete ".base")
end

T["warm names follow watched creation, ambiguity, rename and deletion"] = function()
  local definition = "views:\n  - name: Active"
  local files = h.child_mock_vault_contents(child, { ["A/Tasks.base"] = definition })
  warm_files()
  eq({ "Tasks#Active" }, complete "Tasks#")
  local added = h.child_mock_vault_contents(child, { ["B/Tasks.base"] = definition })["B/Tasks.base"]
  local function notify(event)
    child.lua([[require("obsidian.lsp.watchfiles").handle { ... }]], { event })
  end
  notify { type = "created", path = added }
  eq({}, complete "Tasks#")
  eq({ "A/Tasks.base", "B/Tasks.base" }, complete "tasks")
  local renamed = tostring(child.Obsidian.dir / "B/Other.base")
  eq(0, vim.fn.rename(added, renamed))
  notify { type = "renamed", old_path = added, new_path = renamed }
  eq({ "Tasks#Active" }, complete "Tasks#")
  eq({ "Other#Active" }, complete "Other#")
  eq(0, vim.fn.delete(files["A/Tasks.base"]))
  notify { type = "deleted", path = files["A/Tasks.base"] }
  eq({ "B/Other.base" }, complete ".base")
  eq({}, complete "Tasks#")
end

T["bases-inline includes collapse, expand and reset alongside existing actions"] = function()
  local actions = child.fn.getcompletion("Obsidian bases-inline ", "cmdline")
  table.sort(actions)
  eq({ "collapse", "disable", "enable", "expand", "focus", "refresh", "reset", "toggle" }, actions)
  eq({ "reset" }, child.fn.getcompletion("Obsidian bases-inline res", "cmdline"))
end

T["first path lookup includes Bases saved after the property index warmed"] = function()
  child.lua [[require("obsidian.lsp.watchfiles").handle = function() return {} end]]
  local path = tostring(child.Obsidian.dir / "templates/Projects.base")
  child.cmd("edit " .. vim.fn.fnameescape(path))
  child.type_keys "i"
  h.child_wait(child, [[return require("obsidian.index.files").peek() ~= nil]], { desc = "raw property index" })
  child.type_keys "<Esc>"
  eq(false, child.lua_get [[package.loaded["obsidian.bases.paths"] ~= nil]])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "views:", "  - name: Active" })
  child.cmd "silent write"
  child.cmd "enew"
  eq({ "templates/Projects.base" }, complete "Projects")
  eq({ "Projects#Active" }, complete "Projects#")
end

return T
