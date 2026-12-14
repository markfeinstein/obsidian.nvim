local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

local function ready()
  h.child_wait(child, [[return ws.result and ws.result.status == "ready"]], { desc = "workbench result" })
end

local function open(first_note)
  local paths = h.child_mock_vault_contents(child, {
    ["Notes.base"] = [[filters: 'file.ext == "md"'
formulas:
  points: 'hours * 2'
views:
  - type: table
    name: Focus
    order: [file.name, hours]
    limit: 1
  - type: table
    name: All
    order: [file.name]
]],
    ["A.md"] = first_note or "---\nhours: 1\nstate: planned\n---\nFirst note",
    ["B.md"] = "---\nhours: 5\nstate: active\n---\nSecond note\n[[A]]",
  })
  child.lua [[vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd "Obsidian bases Notes.base"
  child.lua [[
    ws = assert(require("obsidian.bases.workspace").get(0))
    vim.ui.select = function(items, opts, cb)
      local label = table.remove(answers, 1)
      for i, item in ipairs(items) do
        if (opts.format_item and opts.format_item(item) or item) == label then
          return cb(item, i)
        end
      end
      error("choice missing: " .. label)
    end
    vim.ui.input = function(_, cb) cb(table.remove(answers, 1)) end
  ]]
  ready()
  return paths
end

local function choose(key, ...)
  child.lua("answers = ...", { { ... } })
  child.type_keys(key)
  ready()
  eq(0, child.lua_get "#answers")
end

T["column changes preserve the source and reset on view switch"] = function()
  local paths = open()
  local source = vim.fn.readfile(paths["Notes.base"])
  choose("c", "Hide hours")
  eq({ "A" }, child.lua_get "ws.result.rows[1].cells")
  choose("c", "Show formula.points")
  choose("c", "Show file.backlinks")
  eq({ "A", "2", "B.md" }, child.lua_get "ws.result.rows[1].cells")
  choose("c", "Show state")
  eq("planned", child.lua_get "ws.result.rows[1].cells[4]")
  local initial = child.lua_get "ws.column_spans[1].finish"
  child.type_keys "+"
  eq(initial + 4, child.lua_get "ws.column_spans[1].finish")
  child.type_keys "-"
  eq(initial, child.lua_get "ws.column_spans[1].finish")
  child.type_keys "+"
  child.type_keys "="
  eq(initial, child.lua_get "ws.column_spans[1].finish")
  choose "r"
  eq(4, child.lua_get "#ws.result.columns")
  choose("c", "Reset columns and widths")
  eq({ "A", "1" }, child.lua_get "ws.result.rows[1].cells")
  choose("c", "Show state")
  choose("v", "All")
  eq(1, child.lua_get "#ws.result.columns")
  eq(source, vim.fn.readfile(paths["Notes.base"]))
end

T["hiding the temporary backlinks column does not change its active sort"] = function()
  open()
  choose("c", "Show file.backlinks")
  choose("s", "file.backlinks · ASC")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("c", "Hide file.backlinks")
  eq({ "B", "5" }, child.lua_get "ws.result.rows[1].cells")
end

T["builds all or any filters on hidden fields before the saved limit"] = function()
  local paths = open()
  local source = vim.fn.readfile(paths["Notes.base"])
  choose("f", "formula.points", ">=", "10")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("f", "state", "contains", "Plan")
  eq(0, child.lua_get "#ws.result.rows")
  choose("f", "Match any rule")
  eq(2, child.lua_get "ws.result.matched_count")
  choose("f", "Remove: state contains Plan")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("f", "Clear rules")
  eq("A", child.lua_get "ws.result.rows[1].cells[1]")
  choose("f", "file.backlinks", "is empty")
  eq("B", child.lua_get "ws.result.rows[1].cells[1]")
  choose("v", "All")
  eq(2, child.lua_get "#ws.result.rows")
  eq(source, vim.fn.readfile(paths["Notes.base"]))
end

T["previews never expose frontmatter longer than the read bound"] = function()
  open("---\n" .. string.rep("# metadata\n", 128) .. "---\nBody")
  child.type_keys "p"
  eq({ "(no body in first 128 lines)" }, child.lua_get "vim.api.nvim_buf_get_lines(ws.preview.buf, 0, -1, false)")
end

T["skips frontmatter with a BOM or whitespace after delimiters"] = function()
  open "\239\187\191--- \nhours: 2\n---\t\nVisible"
  child.type_keys "p"
  eq("Visible", child.lua_get "vim.api.nvim_buf_get_lines(ws.preview.buf, 0, 1, false)[1]")
end

T["previews unsaved notes in place and follows the selected row"] = function()
  local paths = open()
  local workspace = child.api.nvim_get_current_buf()
  child.lua(
    [[
    local b = vim.fn.bufadd(...)
    vim.fn.bufload(b)
    vim.api.nvim_buf_set_lines(b, 4, 5, false, { "Edited first note" })
  ]],
    { paths["A.md"] }
  )
  choose("v", "All")
  local function preview(expected)
    h.child_wait(
      child,
      ([[return ws.preview and vim.api.nvim_buf_get_lines(ws.preview.buf, 0, 1, false)[1] == %q]]):format(expected),
      { desc = "preview of " .. expected }
    )
    eq(workspace, child.api.nvim_get_current_buf())
    eq(false, child.lua_get "vim.bo[ws.preview.buf].modifiable")
  end
  child.type_keys "p"
  preview "Edited first note"
  child.type_keys "j"
  preview "Second note"
  local buf = child.lua_get "ws.preview.buf"
  child.type_keys "p"
  eq(false, child.api.nvim_buf_is_valid(buf))
  child.type_keys "p"
  preview "Second note"
  buf = child.lua_get "ws.preview.buf"
  child.type_keys "<CR>"
  h.child_wait_for_buf_name(child, paths["B.md"])
  eq(false, child.api.nvim_buf_is_valid(buf))
  eq("First note", vim.fn.readfile(paths["A.md"])[5])
end

T["saves a named copy with working filter, sort and columns without rewriting the source"] = function()
  local paths = open()
  local path = paths["Notes.base"]
  local original = vim.fn.readfile(path)
  choose("c", "Show state")
  choose("s", "hours · DESC")
  choose("f", "state", "contains", "CTIV")
  choose("f", "formula.points", ">=", "10")
  choose("/", "B.md")
  local before = child.lua_get "ws.result.rows[1].cells"
  choose("S", "Another view")
  h.child_wait_for_buf_name(child, path)
  eq(true, child.lua_get "vim.bo.modified")
  eq(original, vim.fn.readfile(path))
  eq(original, child.api.nvim_buf_get_lines(0, 0, #original, false))
  child.cmd "write"
  child.cmd "close"
  choose("v", "Another view")
  eq("Another view", child.lua_get "ws.result.view_name")
  eq(before, child.lua_get "ws.result.rows[1].cells")
  eq(1, child.lua_get "ws.result.matched_count")
  eq("DESC", child.lua_get "ws.definition.view.sort[1].direction")
  eq(true, child.lua_get "ws.filter == nil and ws.properties == nil and ws.sort == nil")
end

T["does not save over an existing name or a changed definition"] = function()
  local paths = open()
  local path = paths["Notes.base"]
  local original = vim.fn.readfile(path)
  choose("S", "Focus")
  eq(2, child.lua_get "#ws.spec.load().views")
  child.lua [[vim.ui.input = function(_, cb) later = cb end]]
  child.type_keys "S"
  table.insert(original, "# external edit")
  vim.fn.writefile(original, path)
  child.lua [[later("New name")]]
  eq(2, child.lua_get "#ws.spec.load().views")
  eq(original, vim.fn.readfile(path))
end

return T
