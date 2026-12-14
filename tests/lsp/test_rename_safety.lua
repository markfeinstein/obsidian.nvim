local eq = MiniTest.expect.equality
local h = dofile "tests/helpers.lua"
local T, child = h.child_vault()

local function open(files, name)
  h.child_mock_vault_contents(child, files)
  child.cmd("edit " .. tostring(child.Obsidian.dir / name))
end

local function wait_for_error()
  h.child_wait(child, "return _G.failure ~= nil", { desc = "refused rename" })
end

local function capture_errors()
  child.lua [[require('obsidian.log').err = function(msg) _G.failure = msg end]]
end

T["Obsidian rename pins the buffer and patches only the live ID"] = function()
  local root = child.Obsidian.dir
  local other = "views:\n  - type: table\n    name: Active"
  open({
    ["First.md"] = "---\nid: First # keep\n# a\n# b\n# c\n---\n# Real heading\nBody",
    ["Other.base"] = other,
  }, "First.md")
  local original = child.api.nvim_get_current_buf()
  eq(original, child.lua_get [[require('obsidian.note').from_buffer(0).bufnr]])
  child.lua [[
    vim.cmd 'Obsidian rename Renamed'
    vim.cmd.edit(tostring(Obsidian.dir / 'Other.base'))
  ]]
  h.child_wait_for_path(child, root / "Renamed.md")
  eq(tostring(root / "Other.base"), child.api.nvim_buf_get_name(0))
  eq(tostring(root / "Renamed.md"), child.api.nvim_buf_get_name(original))
  eq(other, table.concat(h.read(root / "Other.base"), "\n"))
  eq({ "---", "id: Renamed # keep", "# a", "# b", "# c", "---", "# Real heading", "Body" }, h.read(root / "Renamed.md"))
end

T["Note.save_to_buffer uses the live frontmatter span after it shrinks"] = function()
  open({ ["First.md"] = "---\nid: First\n# stale\n# span\n---\n# Body\nLast line" }, "First.md")
  child.lua [[
    local note = require('obsidian.note').from_buffer(0)
    vim.api.nvim_buf_set_lines(note.bufnr, 2, 4, false, {})
    note.id = 'Renamed'
    note:save_to_buffer()
  ]]
  eq({ "# Body", "Last line" }, child.api.nvim_buf_get_lines(0, -3, -1, false))
end

T["Obsidian rename inserts only one frontmatter block and keeps the last byte"] = function()
  local root = child.Obsidian.dir
  vim.fn.writefile({ "# Plain", "No newline" }, tostring(root / "Plain.md"), "b")
  child.cmd("edit " .. tostring(root / "Plain.md"))
  child.cmd "Obsidian rename Fresh"
  h.child_wait_for_path(child, root / "Fresh.md")
  eq(
    { "---", "id: Fresh", "aliases: []", "tags: []", "---", "# Plain", "No newline" },
    vim.fn.readfile(tostring(root / "Fresh.md"), "b")
  )
end

T["Obsidian rename leaves a hidden draft unsaved on no-op, failure and success"] = function()
  local root = child.Obsidian.dir
  open({ ["Draft.txt"] = "original", ["First.md"] = "body", ["Backlink.md"] = "[[First]]" }, "Draft.txt")
  local draft = child.api.nvim_get_current_buf()
  child.api.nvim_buf_set_lines(draft, 0, -1, false, { "unsaved" })
  child.cmd("edit " .. tostring(root / "First.md"))
  child.cmd "Obsidian rename First"
  child.cmd "Obsidian rename Backlink"
  child.cmd "Obsidian rename Fresh"
  h.child_wait_for_path(child, root / "Fresh.md")
  eq(true, child.api.nvim_get_option_value("modified", { buf = draft }))
  eq({ "original" }, h.read(root / "Draft.txt"))
  eq("[[Fresh]]", h.read(root / "Backlink.md")[#h.read(root / "Backlink.md")])
end

for name, change in pairs {
  ["a changed buffer revision"] = [[vim.api.nvim_buf_set_lines(0, -1, -1, false, { 'new' }); vim.bo.modified = false]],
  ["a repurposed buffer"] = [[vim.api.nvim_buf_set_name(0, tostring(Obsidian.dir / 'Second.md'))]],
  ["a deleted buffer"] = [[vim.api.nvim_buf_delete(0, {force = true})]],
  ["a changed source on disk"] = [[vim.fn.writefile({'new'}, tostring(Obsidian.dir / 'First.md'))]],
  ["a destination created during search"] = [[vim.fn.writefile({'taken'}, tostring(Obsidian.dir / 'Fresh.md'))]],
  ["a loaded destination"] = [[vim.fn.bufload(vim.fn.bufadd(tostring(Obsidian.dir / 'Fresh.md')))]],
} do
  T["Obsidian rename refuses " .. name .. " before editing backlinks"] = function()
    local root = child.Obsidian.dir
    open({ ["First.md"] = "body", ["Backlink.md"] = "[[First]]" }, "First.md")
    capture_errors()
    child.lua("vim.cmd 'Obsidian rename Fresh'\n" .. change)
    wait_for_error()
    eq(true, (root / "First.md"):exists())
    eq({ "[[First]]" }, h.read(root / "Backlink.md"))
    if (root / "Fresh.md"):exists() then
      eq({ "taken" }, h.read(root / "Fresh.md"))
    end
  end
end

for _, content in ipairs { "[[First]]", "No links" } do
  T["Obsidian rename refuses unsaved backlinks with disk contents: " .. content] = function()
    local root = child.Obsidian.dir
    open({ ["First.md"] = "body", ["Backlink.md"] = content }, "Backlink.md")
    local dirty = child.api.nvim_get_current_buf()
    child.api.nvim_buf_set_lines(dirty, 0, -1, false, { content == "No links" and "[[First]]" or "removed" })
    child.cmd("edit " .. tostring(root / "First.md"))
    child.api.nvim_set_option_value("buflisted", false, { buf = dirty })
    capture_errors()
    child.cmd "Obsidian rename Fresh"
    wait_for_error()
    eq(true, child.api.nvim_get_option_value("modified", { buf = dirty }))
    eq(false, (root / "Fresh.md"):exists())
    eq({ content }, h.read(root / "Backlink.md"))
  end
end

T["Obsidian rename refuses a modified source even with clean references"] = function()
  local root = child.Obsidian.dir
  open({ ["First.md"] = "body", ["Link.md"] = "[[First]]" }, "First.md")
  child.api.nvim_buf_set_lines(0, -1, -1, false, { "unsaved" })
  capture_errors()
  child.cmd "Obsidian rename Fresh"
  wait_for_error()
  eq(true, child.lua_get "vim.bo.modified")
  eq({ "body" }, h.read(root / "First.md"))
  eq({ "[[First]]" }, h.read(root / "Link.md"))
end

T["Obsidian rename refuses ambiguous IDs before applying edits"] = function()
  local root = child.Obsidian.dir
  open({ ["First.md"] = "---\nid: First\nid: duplicate\n---\nBody", ["Link.md"] = "[[First]]" }, "First.md")
  capture_errors()
  child.cmd "Obsidian rename Fresh"
  wait_for_error()
  eq(false, (root / "Fresh.md"):exists())
  eq({ "[[First]]" }, h.read(root / "Link.md"))
end

T["LSP rename returns an ID patch, never saves unrelated edits and does not patch again"] = function()
  local root = child.Obsidian.dir
  open(
    { ["Draft.txt"] = "original", ["First.md"] = "---\nid: First # keep\n---\nBody", ["Link.md"] = "[[First]]" },
    "Draft.txt"
  )
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  child.cmd("edit " .. tostring(root / "Link.md"))
  h.child_await(
    child,
    [[
    local server = require('obsidian.lsp.server')({})
    server.request('textDocument/rename', {newName = 'Fresh'}, function(err, edit)
      assert(not err and edit)
      vim.lsp.util.apply_workspace_edit(edit, 'utf-8')
      assert(vim.fn.readfile(tostring(Obsidian.dir / 'Fresh.md'))[2] == 'id: Fresh # keep')
      vim.fn.writefile({'replaced'}, tostring(Obsidian.dir / 'Fresh.md'))
      vim.schedule(function() done(true) end)
    end)
  ]]
  )
  eq({ "original" }, h.read(root / "Draft.txt"))
  eq({ "replaced" }, h.read(root / "Fresh.md"))
  eq({ "[[First]]" }, h.read(root / "Link.md"))
  eq({ "[[Fresh]]" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
end

T["LSP rename publishes verified cache moves, never a preview"] = function()
  open({ ["Original.md"] = "# Title", ["Link.md"] = "[[Original]]" }, "Link.md")
  child.lua [[
    cache = require("obsidian.cache")
    cache.setup {enabled = true, backend = "memory"}
    old, new = tostring(Obsidian.dir / "Original.md"), tostring(Obsidian.dir / "Moved.md")
    moves = 0
    require("obsidian.lsp.watchfiles").register_handler(function(events)
      for _, ev in ipairs(events) do
        if ev.type == "renamed" and ev.old_path == old and ev.new_path == new then moves = moves + 1 end
      end
    end)
  ]]
  h.child_wait(child, [[return cache.is_ready() and cache.notes.find(old) ~= nil]])
  for _, apply in ipairs { false, true } do
    local result = h.child_await(
      child,
      ([[
      require("obsidian.lsp.server")({}).request("textDocument/rename", {newName = "Moved"}, function(err, edit)
        assert(not err and edit)
        if %s then vim.lsp.util.apply_workspace_edit(edit, "utf-8") end
        vim.schedule(function() done({moves, cache.notes.find(old) ~= nil, cache.notes.find(new) ~= nil}) end)
      end)
    ]]):format(tostring(apply))
    )
    eq(apply and { 1, false, true } or { 0, true, false }, result)
  end
end

T["scheduled LSP rename rechecks the destination before handing off edits"] = function()
  local root = child.Obsidian.dir
  open({ ["First.md"] = "body", ["Link.md"] = "[[First]]" }, "Link.md")
  capture_errors()
  eq(
    false,
    h.child_await(
      child,
      [[
    local handlers = require 'obsidian.lsp.handlers'
    local rename = handlers['textDocument/rename']
    handlers['textDocument/rename'] = function(params, deliver)
      rename(params, function(...)
        deliver(...)
        vim.fn.writefile({'taken'}, tostring(Obsidian.dir / 'Fresh.md'))
      end)
    end
    require('obsidian.lsp.server')({}).request('textDocument/rename', {newName = 'Fresh'}, function(_, edit)
      done(edit ~= nil)
    end)
  ]]
    )
  )
  eq({ "taken" }, h.read(root / "Fresh.md"))
  eq({ "body" }, h.read(root / "First.md"))
end

T["attachment rename writes only matching clean references and leaves hidden drafts alone"] = function()
  local root = child.Obsidian.dir
  open(
    { ["Draft.txt"] = "original", ["old.png"] = "image", ["Link.md"] = "---\nid: Link # keep\n---\n![[old.png]]" },
    "Draft.txt"
  )
  local draft = child.api.nvim_get_current_buf()
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  child.cmd("edit " .. tostring(root / "Link.md"))
  eq(
    true,
    h.child_await(
      child,
      [[
    require('obsidian.attachment').rename('old.png', 'fresh', {}, function(err) done(err or true) end)
  ]]
    )
  )
  eq(true, child.api.nvim_get_option_value("modified", { buf = draft }))
  eq({ "image" }, h.read(root / "fresh.png"))
  eq({ "---", "id: Link # keep", "---", "![[fresh.png]]" }, h.read(root / "Link.md"))
  eq({ "original" }, h.read(root / "Draft.txt"))
end

T["attachment rename refuses modified references and does not write unrelated files"] = function()
  local root = child.Obsidian.dir
  open({ ["Draft.txt"] = "original", ["old.png"] = "image", ["Link.md"] = "![[old.png]]" }, "Draft.txt")
  child.api.nvim_buf_set_lines(0, 0, -1, false, { "unsaved" })
  child.cmd("edit " .. tostring(root / "Link.md"))
  child.api.nvim_buf_set_lines(0, -1, -1, false, { "unsaved" })
  capture_errors()
  eq(
    true,
    h.child_await(
      child,
      [[
    require('obsidian.attachment').rename('old.png', 'fresh', {}, function(err) done(err ~= nil) end)
  ]]
    )
  )
  eq({ "image" }, h.read(root / "old.png"))
  eq({ "![[old.png]]" }, h.read(root / "Link.md"))
  eq({ "original" }, h.read(root / "Draft.txt"))
end

return T
