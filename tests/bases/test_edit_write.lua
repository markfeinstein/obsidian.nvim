local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  pre_case = [[
    vim.cmd "filetype on"
    vim.cmd.runtime "plugin/obsidian.lua"
  ]],
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

local original = { "---", "# preserve order", "status:  # keep", "priority: 2", "---", "Body" }
local patched = vim.list_slice(original)
patched[3] = "status: closed  # keep"

local function edit(key)
  local paths = h.child_mock_vault_contents(child, {
    [".obsidian/types.json"] = [[{"types":{"status":"text"}}]],
    ["One.md"] = table.concat(original, "\n"),
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
]] .. (key == "e" and [[  - type: table
    order: [status, file.name]
]] or [[  - type: kanban
    order: [file.name]
    groupBy: {property: status}
    groupOrder: [null, closed]
]]),
  })
  local path = paths["One.md"]
  if key == "e" then
    child.cmd("edit " .. vim.fn.fnameescape(path))
  end
  child.cmd "Obsidian bases Tasks.base"
  h.child_wait(
    child,
    [[
    local state = require("obsidian.bases.workspace").get(0)
    return state and state.result and state.result.status == "ready"
  ]],
    { timeout = 5000, desc = "ready workspace" }
  )
  child.lua [[
    vim.ui.input = function(_, cb) cb("closed") end
    vim.ui.select = function(items, _, cb) cb(items[1]) end
  ]]
  if key == "m" then
    child.lua [[
      local card = require("obsidian.bases.workspace").get(0).board_cards[1]
      vim.api.nvim_win_set_cursor(0, { card.line, card.col })
    ]]
  end
  child.type_keys(key)
  local buf = child.fn.bufnr(path)
  eq(patched, child.api.nvim_buf_get_lines(buf, 0, -1, false))
  eq(original, vim.fn.readfile(path))
  child.cmd("buffer " .. buf)
  eq(true, child.lua_get "vim.b.obsidian_buffer")
  return path
end

for _, key in ipairs { "e", "m" } do
  T[key .. " patch survives a normal :write and reload with default management"] = function()
    local path = edit(key)
    child.lua [[
      Obsidian.opts.callbacks.pre_write_note = function(note) before = note.metadata.status end
      vim.api.nvim_create_autocmd("User", { pattern = "ObsidianNoteWritePost", callback = function() after = true end })
    ]]
    child.cmd "silent write"
    eq("closed", child.lua_get "before")
    eq(true, child.lua_get "after")
    eq(patched, vim.fn.readfile(path))
    child.cmd "edit!"
    eq(patched, child.api.nvim_buf_get_lines(0, 0, -1, false))
    eq(2, child.lua_get [[require("obsidian.note").from_buffer(0).metadata.priority]])
  end
end

T["an intervening edit restores ordinary frontmatter management"] = function()
  local path = edit "e"
  child.api.nvim_buf_set_lines(0, -1, -1, false, { "New paragraph" })
  child.cmd "silent write"
  eq("id: One", vim.fn.readfile(path)[2])
end

T["a custom frontmatter order still controls the write"] = function()
  local path = edit "e"
  child.lua [[Obsidian.opts.frontmatter.sort = { "priority", "status" }]]
  child.cmd "silent write"
  eq({ "priority: 2", "status: closed" }, vim.list_slice(vim.fn.readfile(path), 2, 3))
end

T["a custom frontmatter function still controls the write"] = function()
  local path = edit "e"
  child.lua [[
    Obsidian.opts.frontmatter.func = function(note)
      return { managed = note.metadata.status }
    end
  ]]
  child.cmd "silent write"
  eq({ "---", "managed: closed", "---", "Body" }, vim.fn.readfile(path))
end

return T
