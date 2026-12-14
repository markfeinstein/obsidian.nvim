local eq = MiniTest.expect.equality
local h = dofile "tests/helpers.lua"
local T, child = h.child_vault()

local base = "views:\n  - type: table\n    name: Active"
local function open(files, name)
  h.child_mock_vault_contents(child, files)
  child.cmd("edit " .. tostring(child.Obsidian.dir / name))
end

local function lsp_rename(name)
  return h.child_await(
    child,
    ([[
    require('obsidian.lsp.handlers.rename')({newName = %q}, function(_, edit)
      if edit then vim.lsp.util.apply_workspace_edit(edit, 'utf-8') end
      done(edit ~= nil)
    end)
  ]]):format(name)
  )
end

for _, ext in ipairs { "base", "qmd", "markdown" } do
  T["Obsidian rename preserves ." .. ext .. " and leaves the same-stem Markdown file alone"] = function()
    local root = child.Obsidian.dir
    local name = "Projects." .. ext
    local content = ext == "base" and base or "---\nid: Projects\n# comment\n---\n# Projects\nbody"
    open({
      [name] = content,
      ["Projects.md"] = "unrelated",
      ["Link.md"] = "![[Projects." .. ext .. "#Active|alias]] [[Projects]] [[Projects.md]]",
    }, name)
    local filetype = child.lua_get "vim.bo.filetype"
    child.cmd("Obsidian rename Work." .. ext)
    h.child_wait_for_path(child, root / ("Work." .. ext))
    eq(false, (root / "Work.md"):exists())
    eq(false, (root / name):exists())
    eq(filetype, child.lua_get "vim.bo.filetype")
    eq({ "unrelated" }, h.read(root / "Projects.md"))
    eq(content:gsub("id: Projects", "id: Work"), table.concat(h.read(root / ("Work." .. ext)), "\n"))
    eq({ "![[Work." .. ext .. "#Active|alias]] [[Projects]] [[Projects.md]]" }, h.read(root / "Link.md"))
  end
end

T["Obsidian rename keeps single-quoted YAML scalar links valid"] = function()
  local root = child.Obsidian.dir
  open({
    ["A.md"] = "body",
    ["Nested/Link.md"] = "---\nauthor: '[[../A]]' # [[../A]]\n---\nbody",
  }, "A.md")
  child.lua [[Obsidian.opts.frontmatter.enabled = false]]
  child.lua [[require('obsidian.commands.rename')({ args = "O'Brien" })]]
  h.child_wait_for_path(child, root / "O'Brien.md")
  eq({ "---", "author: '[[../O%27Brien]]' # [[../A]]", "---", "body" }, h.read(root / "Nested/Link.md"))
  child.cmd("edit " .. tostring(root / "Nested/Link.md"))
  eq("[[../O%27Brien]]", child.lua_get [[require("obsidian.note").from_buffer(0).metadata.author]])
end

T["Obsidian rename preserves an empty Base and updates its references"] = function()
  local root = child.Obsidian.dir
  vim.fn.writefile({}, tostring(root / "Empty.base"))
  h.write("[[Empty.base]]", root / "Link.md")
  child.cmd("edit " .. tostring(root / "Empty.base"))
  child.cmd "Obsidian rename Fresh"
  h.child_wait_for_path(child, root / "Fresh.base")
  eq(0, vim.fn.getfsize(tostring(root / "Fresh.base")))
  eq({ "[[Fresh.base]]" }, h.read(root / "Link.md"))
end

T["Obsidian rename patches absent ID without rewriting YAML, CRLF or self links"] = function()
  local root = child.Obsidian.dir
  local lines =
    { "---\r", "title: Original  # keep\r", "---\r", "# Original\r", "[[Original]] [[Original#Heading|display]]" }
  vim.fn.writefile(lines, tostring(root / "Original.qmd"), "b")
  child.cmd("edit " .. tostring(root / "Original.qmd"))
  child.cmd "Obsidian rename Updated"
  h.child_wait_for_path(child, root / "Updated.qmd")
  eq({
    "---\r",
    "id: Updated\r",
    "title: Original  # keep\r",
    "---\r",
    "# Original\r",
    "[[Updated]] [[Updated#Heading|display]]",
  }, vim.fn.readfile(tostring(root / "Updated.qmd"), "b"))
end

T["Base rename checks each link's containing note, prefix, view and encoding"] = function()
  local root = child.Obsidian.dir
  open({
    ["Projects.base"] = base,
    ["Nested/Projects.base"] = "views: []",
    ["Nested/Link.md"] = table.concat({
      "![[Projects.base#Active]] ![[../Projects.base#Active]] [[/Projects.base]]",
      "[root](../Projects.base#Active) [[./Projects.base]]",
      "`[[../Projects.base]]` <!-- [[../Projects.base]] -->",
    }, "\n"),
    ["Link.md"] = "![[Projects.base#Active]] ![[Nested/Projects.base#Active]]",
  }, "Projects.base")
  child.lua [[Obsidian.opts.frontmatter.enabled = false]]
  child.lua [[require('obsidian.commands.rename')({ args = 'New Name' })]]
  h.child_wait_for_path(child, root / "New Name.base")
  eq(base, table.concat(h.read(root / "New Name.base"), "\n"))
  eq({ "views: []" }, h.read(root / "Nested/Projects.base"))
  eq({ "![[New Name.base#Active]] ![[Nested/Projects.base#Active]]" }, h.read(root / "Link.md"))
  eq({
    "![[Projects.base#Active]] ![[../New Name.base#Active]] [[/New Name.base]]",
    "[root](../New%20Name.base#Active) [[./Projects.base]]",
    "`[[../Projects.base]]` <!-- [[../Projects.base]] -->",
  }, h.read(root / "Nested/Link.md"))
end

T["Obsidian rename disambiguates a new short name and preserves a unique extensionless link"] = function()
  local root = child.Obsidian.dir
  open({
    ["Nested/First.qmd"] = "body",
    ["Second.md"] = "another",
    ["Link.md"] = "[[First]] [[First.qmd|alias]] [[Second]]",
  }, "Nested/First.qmd")
  child.lua [[Obsidian.opts.frontmatter.enabled = false]]
  child.cmd "Obsidian rename Second"
  h.child_wait_for_path(child, root / "Nested/Second.qmd")
  eq({ "[[Nested/Second.qmd]] [[Second.qmd|alias]] [[Second]]" }, h.read(root / "Link.md"))
  child.cmd("edit " .. tostring(root / "Link.md"))
  eq(
    tostring(root / "Nested/Second.qmd"),
    child.lua_get [[require("obsidian.link").resolve_link_path("Nested/Second.qmd")]]
  )
end

for _, prefix in ipairs { "", "Notes/", "Daily/" } do
  T["LSP rename follows definition to an exact Markdown path before an alternate extension in " .. prefix .. "A.md"] = function()
    local root = child.Obsidian.dir
    open(
      { [prefix .. "A.md"] = "root", ["Nested/A.qmd"] = "sibling", ["Nested/Link.md"] = "[[A]] [[A.qmd]]" },
      "Nested/Link.md"
    )
    child.lua [[
    Obsidian.opts.frontmatter.enabled = false
    Obsidian.opts.notes_subdir = "Notes"
    Obsidian.opts.daily_notes.folder = "Daily"
  ]]
    eq(
      tostring(root / (prefix .. "A.md")),
      h.child_await(
        child,
        [[
    require("obsidian.lsp.handlers.definition")({
      textDocument = { uri = require("obsidian.compat").uri.from_buf(0) }, position = {line = 0, character = 2},
    }, function(_, locations) done(require("obsidian.compat").uri.to_fname(locations[1].uri)) end)
  ]]
      )
    )
    eq(true, lsp_rename "Next")
    eq({ "root" }, h.read(root / (prefix .. "Next.md")))
    eq({ "sibling" }, h.read(root / "Nested/A.qmd"))
    eq({ "[[Next]] [[A.qmd]]" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
  end
end

T["LSP rename refuses conflicting configured paths without a sibling"] = function()
  local root = child.Obsidian.dir
  open({ ["Notes/A.md"] = "note", ["Daily/A.md"] = "daily", ["Nested/Link.md"] = "[[A]]" }, "Nested/Link.md")
  child.lua [[
    Obsidian.opts.notes_subdir = "Notes"
    Obsidian.opts.daily_notes.folder = "Daily"
    require("obsidian.log").err = function() end
  ]]
  eq(false, lsp_rename "Moved")
  eq({ "note" }, h.read(root / "Notes/A.md"))
  eq({ "daily" }, h.read(root / "Daily/A.md"))
end

T["LSP rename uses a sibling before a root Base and preserves the named view"] = function()
  local root = child.Obsidian.dir
  open({
    ["Projects.base"] = "views: []",
    ["Nested/Projects.base"] = base,
    ["Nested/Link.md"] = "![[Projects.base#Active]] [[Projects]]",
    ["Link.md"] = "[[Projects.base]] [[Nested/Projects.base#Active]]",
  }, "Nested/Link.md")
  child.api.nvim_win_set_cursor(0, { 1, 5 })
  eq(true, lsp_rename "Work")
  eq(base, table.concat(h.read(root / "Nested/Work.base"), "\n"))
  eq({ "views: []" }, h.read(root / "Projects.base"))
  eq({ "![[Work.base#Active]] [[Projects]]" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
  local other = child.fn.bufnr(tostring(root / "Link.md"))
  eq({ "[[Projects.base]] [[Nested/Work.base#Active]]" }, child.api.nvim_buf_get_lines(other, 0, -1, false))
end

T["vim.lsp.buf.rename keeps YAML comments, patches the ID and leaves references pending"] = function()
  local root = child.Obsidian.dir
  open({
    ["First.qmd"] = "---\nid: First # keep\n---\n# Body",
    ["Link.md"] = "[[First.qmd]]",
  }, "Link.md")
  child.api.nvim_win_set_cursor(0, { 1, 4 })
  h.child_wait_for_lsp_client(child, "obsidian-ls")
  child.lua [[vim.lsp.buf.rename('Second', {name = 'obsidian-ls'})]]
  h.child_wait_for_path(child, root / "Second.qmd")
  eq({ "---", "id: Second # keep", "---", "# Body" }, h.read(root / "Second.qmd"))
  eq({ "[[First.qmd]]" }, h.read(root / "Link.md"))
  eq({ "[[Second.qmd]]" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
end

T["didRenameFiles keeps the extension and updates explicit Base links only"] = function()
  local root = child.Obsidian.dir
  open({ ["Projects.base"] = base, ["Link.md"] = "![[Projects.base#Active]] [[Projects]]" }, "Link.md")
  h.child_await(
    child,
    [[
    local uri = require('obsidian.compat').uri
    local old = tostring(Obsidian.dir / 'Projects.base')
    local new = tostring(Obsidian.dir / 'Work.base')
    assert(vim.uv.fs_rename(old, new))
    Obsidian.opts.link.auto_update = true
    require('obsidian.lsp.handlers.did_rename_files')({ files = { {oldUri = uri.from_fname(old), newUri = uri.from_fname(new)} } }, {
      server_request = function(_, params)
        vim.lsp.util.apply_workspace_edit(params.edit, 'utf-8')
        done(true)
      end,
    })
  ]]
  )
  eq(base, table.concat(h.read(root / "Work.base"), "\n"))
  eq({ "![[Work.base#Active]] [[Projects]]" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
end

T["LSP rename refuses ambiguous and fuzzy matches"] = function()
  local root = child.Obsidian.dir
  open({ ["a/One.md"] = "first", ["b/One.md"] = "second", ["Link.md"] = "[[One]]\n[[On]]" }, "Link.md")
  child.lua [[require('obsidian.log').err = function() end]]
  eq(false, lsp_rename "Two")
  child.api.nvim_win_set_cursor(0, { 2, 2 })
  eq(false, lsp_rename "Two")
  eq({ "first" }, h.read(root / "a/One.md"))
  eq({ "second" }, h.read(root / "b/One.md"))
end

T["Obsidian rename refuses extension changes, unsafe names and occupied destinations"] = function()
  local root = child.Obsidian.dir
  open({ ["Projects.base"] = base, ["Taken.base"] = "other", ["Link.md"] = "[[Projects.base]]" }, "Projects.base")
  child.lua [[
    vim.g.obsidian_allow_invalid_names = true
    require('obsidian.log').err = function(msg) _G.failure = msg end
    require('obsidian.log').info = function(msg) _G.failure = msg end
  ]]
  for _, name in ipairs { "Work.md", "Taken", "../Work", "bad#view" } do
    child.lua [[_G.failure = nil]]
    child.cmd("Obsidian rename " .. name)
    eq(true, child.lua_get "_G.failure ~= nil")
  end
  eq(base, table.concat(h.read(root / "Projects.base"), "\n"))
  eq({ "other" }, h.read(root / "Taken.base"))
  eq({ "[[Projects.base]]" }, h.read(root / "Link.md"))
end

T["Note.rename rejects an unsupported source and a conflicting explicit new_path"] = function()
  local root = child.Obsidian.dir
  open({ ["Other.txt"] = "text", ["First.md"] = "body" }, "First.md")
  child.lua [[require('obsidian.log').err = function() end]]
  eq(
    true,
    h.child_await(
      child,
      [[
    local note = require('obsidian.note').from_file(Obsidian.dir / 'Other.txt')
    note:rename('Next', {}, function(err) done(err ~= nil) end)
  ]]
    )
  )
  eq(
    true,
    h.child_await(
      child,
      [[
    local note = require('obsidian.note').from_buffer(0)
    note:rename('Next', {new_path = tostring(Obsidian.dir / 'Next.base')}, function(err) done(err ~= nil) end)
  ]]
    )
  )
  eq(
    true,
    h.child_await(
      child,
      [[
    local note = require('obsidian.note').from_buffer(0)
    local outside = vim.fs.joinpath(vim.fs.dirname(tostring(Obsidian.dir)), 'Next.md')
    note:rename('Next', {apply = false, new_path = outside}, function(err) done(err ~= nil) end)
  ]]
    )
  )
  eq({ "text" }, h.read(root / "Other.txt"))
  eq({ "body" }, h.read(root / "First.md"))
end

return T
