local h = require "tests.helpers"

local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

T["opens standalone Base files as a current-window workspace and provides a raw escape"] = function()
  local definition = [[views:
  - type: table
    name: Standalone
    order: [file.name]
]]
  local files = h.child_mock_vault_contents(child, {
    ["Standalone.base"] = definition,
    ["One.md"] = "body",
  })
  child.lua [[
Obsidian.opts.bases.standalone.auto_open = true
vim.cmd.runtime "plugin/obsidian.lua"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Standalone.base"]))
  h.child_wait(
    child,
    [[
local state = require("obsidian.bases.workspace").get(0)
return state and state.spec.path:match("Standalone%.base$") ~= nil
]],
    { timeout = 5000, desc = "automatic standalone Base workspace" }
  )
  eq("obsidian-bases", child.bo.filetype)
  eq(1, #child.api.nvim_list_wins())
  local workspace_buf = child.api.nvim_get_current_buf()
  eq(true, child.lua_get [[require("obsidian.bases.workspace").get(0).raw_buf ~= nil]])

  child.cmd "Obsidian bases --raw"
  eq(vim.fs.normalize(files["Standalone.base"]), vim.fs.normalize(child.api.nvim_buf_get_name(0)))
  eq(true, child.b.obsidian_bases_raw)
  local expected = vim.split(definition, "\n", { plain = true, trimempty = true })
  local expected_buffer = vim.deepcopy(expected)
  expected_buffer[#expected_buffer + 1] = ""
  eq(expected_buffer, child.api.nvim_buf_get_lines(0, 0, -1, false))
  eq(expected_buffer, vim.fn.readfile(files["Standalone.base"]))
  eq(false, child.api.nvim_buf_is_valid(workspace_buf))

  child.cmd("edit! " .. vim.fn.fnameescape(files["Standalone.base"]))
  vim.wait(100, function()
    return false
  end)
  eq(vim.fs.normalize(files["Standalone.base"]), vim.fs.normalize(child.api.nvim_buf_get_name(0)))
  eq(vim.NIL, child.lua_get [[require("obsidian.bases.workspace").get(0)]])
end

T["lands on a result in narrow windows and keeps the selected note across refreshes"] = function()
  local files = h.child_mock_vault_contents(child, {
    ["Notes.base"] = [[filters: 'file.ext == "md"'
views:
  - type: table
    name: Notes
    order: [file.name, file.path]
    sort:
      - property: file.name
        direction: ASC
]],
    ["First.md"] = "body",
    ["Second.md"] = "body",
  })
  child.lua [[
Obsidian.opts.bases.standalone.auto_open = true
vim.cmd.runtime "plugin/obsidian.lua"
vim.cmd "set wrap columns=45 lines=16"
]]
  child.cmd("edit " .. vim.fn.fnameescape(files["Notes.base"]))
  h.child_wait(
    child,
    [[
state = require("obsidian.bases.workspace").get(0)
return state and state.result and state.result.status == "ready"
]],
    { timeout = 5000, desc = "standalone note rows" }
  )
  eq(false, child.wo.wrap)
  eq(files["First.md"], child.lua_get "state.line_paths[vim.fn.line('.')]")
  child.type_keys "j"
  eq(files["Second.md"], child.lua_get "state.line_paths[vim.fn.line('.')]")
  child.lua [[tick = vim.b.changedtick; previous = state.result]]
  child.type_keys "r"
  h.child_wait(child, [[return state.result ~= previous and state.result.status == "ready"]], { desc = "same results" })
  eq(true, child.lua_get "tick == vim.b.changedtick")
  h.write("body", child.Obsidian.dir / "Before.md")
  child.type_keys "r"
  h.child_wait(child, [[return #state.result.rows == 3]], { desc = "new row above selection" })
  eq(files["Second.md"], child.lua_get "state.line_paths[vim.fn.line('.')]")
  local definition = table.concat(vim.fn.readfile(files["Notes.base"]), "\n")
  h.write(definition:gsub("direction: ASC", "direction: DESC"), files["Notes.base"])
  child.type_keys "r"
  h.child_wait(
    child,
    [[
return state.result.status == "ready" and state.result.rows[1].file.path == "Second.md"
]],
    { desc = "replaced query with reverse sort" }
  )
  eq(files["Second.md"], child.lua_get "state.line_paths[vim.fn.line('.')]")
  child.type_keys "<CR>"
  h.child_wait_for_buf_name(child, files["Second.md"])
  eq(true, child.wo.wrap)
end

for _, enabled in ipairs { true, false } do
  T["uses the target vault's standalone auto_open=" .. tostring(enabled)] = function()
    local files = h.child_mock_vault_contents(child, {
      ["Source.md"] = "body",
      ["Target/.obsidian/types.json"] = "{}",
      ["Target/Standalone.base"] = "views:\n  - type: table",
    })
    child.lua(
      [[
local enabled = ...
Obsidian.opts.bases.standalone.auto_open = not enabled
local target = require("obsidian.workspace").new {
  path = tostring(Obsidian.dir / "Target"),
  overrides = { bases = { standalone = { auto_open = enabled } } },
}
table.insert(Obsidian.workspaces, target)
vim.cmd.runtime "plugin/obsidian.lua"
]],
      { enabled }
    )
    child.cmd("edit " .. vim.fn.fnameescape(files["Source.md"]))
    child.cmd("edit " .. vim.fn.fnameescape(files["Target/Standalone.base"]))
    -- Drain the scheduled BufReadPost callback, including when it declines.
    h.child_await(child, "vim.schedule(function() done(true) end)")
    if enabled then
      eq(
        tostring(child.Obsidian.dir / "Target"),
        child.lua_get [[require("obsidian.bases.workspace").get(0).scope.vault]]
      )
    else
      eq(files["Target/Standalone.base"], child.api.nvim_buf_get_name(0))
      eq(false, child.lua_get [[package.loaded["obsidian.bases.standalone"] ~= nil]])
    end
  end
end

T["does not auto-open outside-vault Base files"] = function()
  local outside = vim.fn.tempname() .. ".base"
  vim.fn.writefile({ "views:", "  - type: table" }, outside)
  child.lua [[Obsidian.opts.bases.standalone.auto_open = true; vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd("edit " .. vim.fn.fnameescape(outside))
  vim.wait(100, function()
    return false
  end)
  eq(vim.uv.fs_realpath(outside), vim.uv.fs_realpath(child.api.nvim_buf_get_name(0)))
  eq(vim.NIL, child.lua_get [[require("obsidian.bases.workspace").get(0)]])
  vim.fn.delete(outside)
end

return T
