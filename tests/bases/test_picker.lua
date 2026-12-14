local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

T["searches named views, previews matching results and disposes on selection"] = function()
  h.child_mock_vault_contents(child, {
    ["Notes.base"] = [[views:
  - name: Everything
    type: table
  - name: Outstanding
    type: table
    filters: 'file.name == "Book"'
    order: [file.name, status]
]],
    ["Book.md"] = "---\nstatus: open\n---",
    ["Other.md"] = "# Other",
    [".obsidian/Private.base"] = "views: [{name: Outstanding}]",
  })
  child.lua [[
    vim.cmd.runtime "plugin/obsidian.lua"
    local ui = require "obsidian.picker.ui"
    local select = ui.select
    ui.select = function(...)
      picker = select(...)
      return picker
    end
  ]]
  child.cmd "Obsidian bases --pick"
  h.child_wait(child, [[return picker ~= nil]])
  eq(3, child.lua_get "#picker.items")
  child.type_keys "Outstanding"
  h.child_wait(
    child,
    [[
    if #picker.matches ~= 1 then return false end
    preview = vim.api.nvim_win_get_buf(picker.preview_win)
    local lines = vim.api.nvim_buf_get_lines(preview, 0, -1, false)
    return lines[1] == "Outstanding · 1 matched" and lines[2] == "Book · open"
  ]]
  )
  child.type_keys "<CR>"
  h.child_wait(
    child,
    [[
    local ws = require("obsidian.bases.workspace").get(0)
    return ws and ws.result.status == "ready" and ws.result.view_name == "Outstanding"
  ]]
  )
  eq(false, child.lua_get "vim.api.nvim_buf_is_valid(preview)")
  eq("n", child.fn.mode())
end

return T
