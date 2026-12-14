local controls = require "obsidian.bases.controls"
local edit = require "obsidian.bases.edit"
local preview = require "obsidian.bases.preview"
local query = require "obsidian.bases.query"
local rules = require "obsidian.bases.rules"
local scope = require "obsidian.bases.scope"

local M = {}

local function warn(message)
  vim.notify(message, vim.log.levels.WARN)
end

-- The old frame stays visible during refresh. Reject it and also source
-- changes that have not yet reached the debounced refresh.
local function current(panel, item)
  local state = panel.state
  local win = vim.api.nvim_get_current_win()
  local source = panel.sources[win]
  return item
    and item.query
    and item.result
    and not item.refreshing
    and state.items[item.key] == item
    and state.panels[item.anchor_row] == panel
    and source
    and vim.api.nvim_win_is_valid(source)
    and vim.api.nvim_win_get_buf(source) == state.buf
    and vim.api.nvim_get_current_buf() == panel.buf
    and vim.api.nvim_buf_get_changedtick(state.buf) == state.tick
    and vim.fs.normalize(vim.api.nvim_buf_get_name(state.buf)) == item.spec.context_path
end

local function selected(panel)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local item = panel.line_items[line]
  if current(panel, item) and item.result.status == "ready" and item.result.freshness == "current" then
    return panel.line_rows[line]
  end
end

local function column_at_cursor(item)
  local col = vim.fn.virtcol "."
  for i, span in ipairs(item.column_spans or {}) do
    if span.start <= col and col <= span.finish then
      return item.result.columns[i]
    end
  end
end

local function edit_cell(item, row, valid, refresh)
  local result = item.result
  if result.status ~= "ready" or result.freshness ~= "current" or result.view_type ~= "table" then
    return warn "Bases edits require a current table view"
  end
  local column = column_at_cursor(item)
  if not row or not column then
    return warn "Place the cursor on a result cell"
  end
  local vault = item.spec.scope
  if not edit.note_identity(row.path, row.cache) or not scope.contains(vault, row.path, { allow_missing = true }) then
    return warn "Only supported note rows inside the originating vault are editable"
  end
  local property, err = edit.property_key(column.property)
  if not property then
    return warn(err or "The selected property is not editable")
  end
  local types = item.query.context.property_types_revision
  if not types then
    return warn "Property type metadata revision is unavailable"
  end
  local expected = query.value_at(row, column.property)
  local default = edit.input_default(expected, column.declared_type)
  if default == nil then
    return warn "Nested or unrepresentable properties are read-only"
  end
  local function is_source()
    local target = vim.uv.fs_stat(row.path)
    local source = vim.uv.fs_stat(item.spec.context_path)
    return row.path == item.spec.context_path
      or (target and source and target.dev == source.dev and target.ino == source.ino)
  end
  if is_source() then
    return warn "The embedding note is read-only in its own Base"
  end
  local missing = expected == nil
  local kind = edit.value_kind(expected, column.declared_type)
  local hint = missing and not column.declared_type and "" or (" (" .. kind .. ")")
  vim.ui.input({
    prompt = ("%s %s%s: "):format(missing and "Add" or "Edit", column.label, hint),
    default = default,
  }, function(input)
    if input == nil or (input == default and not missing) or not valid() then
      return
    end
    if is_source() or column_at_cursor(item) ~= column then
      return warn "Bases edit refused: the selected cell changed"
    end
    local patch, failure = edit.apply {
      path = row.path,
      property = property,
      expected = expected,
      revision = row.revision,
      input = input,
      insert_missing = missing,
      declared_type = column.declared_type,
      property_types_revision = types,
      vault = vault.vault,
      config_dir = vault.config_dir,
    }
    if not patch then
      return warn("Bases edit refused: " .. assert(failure, "edit failed without an error message"))
    end
    if patch.changed then
      vim.notify(("Updated %s in buffer; write the note to save it"):format(property), vim.log.levels.INFO)
      refresh(item, true)
    end
  end)
end

local function sort_rows(item, _, valid, refresh)
  local choices = { { label = "Saved order" } }
  for _, column in ipairs(item.result.columns) do
    for _, direction in ipairs { "ASC", "DESC" } do
      choices[#choices + 1] = {
        property = column.property,
        label = column.label .. " · " .. direction,
        direction = direction,
      }
    end
  end
  vim.ui.select(choices, {
    prompt = "Sort by:",
    format_item = function(choice)
      return choice.label
    end,
  }, function(choice)
    if choice and valid() then
      item.sort = choice.property and { choice } or nil
      refresh(item)
    end
  end)
end

local function search_rows(item, _, valid, refresh)
  vim.ui.input({ prompt = "Filter rows (empty clears): ", default = item.search or "" }, function(input)
    if input ~= nil and valid() then
      item.search = input ~= "" and input or nil
      refresh(item)
    end
  end)
end

local function filter_rows(item, _, valid, refresh)
  local properties = {}
  for _, column in ipairs(item.result.columns) do
    properties[#properties + 1] = column.property
  end
  rules.prompt(item.filter, properties, function(filter)
    if valid() then
      item.filter = #filter.rules > 0 and filter or nil
      refresh(item)
    end
  end)
end

---@param panel obsidian.bases.InlinePanel
---@param refresh fun(item: obsidian.bases.InlineItem, changed_note: boolean?)
function M.install(panel, refresh)
  preview.install(panel, selected)
  local function map(key, label, action)
    vim.keymap.set("n", key, function()
      local win = vim.api.nvim_get_current_win()
      local line = vim.api.nvim_win_get_cursor(win)[1]
      local item, row = panel.line_items[line], panel.line_rows[line]
      if not current(panel, item) then
        return warn "Select a current inline Base"
      end
      local token, result, definition = item.token, item.result, item.query.definition
      local function valid()
        local cursor = vim.api.nvim_win_get_cursor(0)[1]
        if
          win ~= vim.api.nvim_get_current_win()
          or not current(panel, item)
          or item.token ~= token
          or item.result ~= result
          or panel.line_items[cursor] ~= item
          or panel.line_rows[cursor] ~= row
          or not controls.definition_current(item, definition)
        then
          warn "Bases action refused: the result changed while the prompt was open"
          return false
        end
        return true
      end
      action(item, row, valid, refresh)
    end, { buffer = panel.buf, desc = "Bases inline: " .. label, silent = true })
  end
  map("e", "edit note property", edit_cell)
  map("s", "sort rows", sort_rows)
  map("/", "filter rows", search_rows)
  map("f", "build property filters", filter_rows)
end

return M
