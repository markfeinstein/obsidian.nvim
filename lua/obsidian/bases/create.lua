local buffer = require "obsidian.bases.buffer"
local controls = require "obsidian.bases.controls"
local edit = require "obsidian.bases.edit"
local files = require "obsidian.index.files"
local property_types = require "obsidian.properties.types"
local scope = require "obsidian.bases.scope"

local M = {}

-- These tokens are not note properties unless explicitly qualified with note.
local reserved =
  { ["true"] = true, ["false"] = true, null = true, this = true, note = true, file = true, formula = true }

-- Infer only complete, unconditional equalities. Never copy arbitrary data from
-- the selected note or try to invert a formula, OR, NOT or compound expression.
local function defaults(definition, grouping, group_value, types)
  local values, conflict = {}, nil
  local function add(property, value)
    local key = edit.group_key(property)
    if not key or value == nil or value == vim.NIL or type(value) == "table" then
      return
    end
    if values[key] ~= nil and values[key] ~= value then
      conflict = "conflicting defaults for " .. key
    end
    values[key] = value
  end
  local function collect(filter)
    if type(filter) == "table" and type(filter["and"]) == "table" then
      for _, child in ipairs(filter["and"]) do
        collect(child)
      end
    elseif type(filter) == "string" then
      local property, literal = filter:match "^%s*([%a_][%w_.]*)%s*==%s*(.-)%s*$"
      if property and not reserved[property] then
        local ok, value = pcall(vim.json.decode, literal)
        if ok then
          add(property, value)
        end
      end
    end
  end
  collect(definition.filters)
  collect(definition.view.filters)
  if grouping then
    add(grouping.property, group_value)
  end
  if conflict then
    return nil, conflict
  end
  local lines = {}
  if next(values) then
    lines[1] = "---"
    for property, value in vim.spairs(values) do
      local _, declared = property_types.type_for(property, types)
      local line, err = edit.initial_property(property, value, declared)
      if not line then
        return nil, err
      end
      lines[#lines + 1] = line
    end
    vim.list_extend(lines, { "---", "" })
  end
  return lines
end

local function destination(vault, input)
  local name = vim.trim(input)
  if name == "" or name:find "[%c\\:$]" or name:find "^[/~.]" or name:find "/%." or name:find "/$" then
    return nil, "use a vault-relative note path"
  end
  if not edit.supports_note_path(name) then
    name = name .. ".md"
  end
  local path = vim.fs.joinpath(vault.vault, name)
  local eligible = files.path_filter(scope.index_opts(vault))
  if not eligible(path) or vim.fn.isdirectory(vim.fs.dirname(path)) ~= 1 then
    return nil, "choose an existing folder inside the vault"
  elseif vim.uv.fs_lstat(path) or buffer.find(path) then
    return nil, "a file or buffer already exists at this path"
  end
  return path
end

local function refuse(message)
  vim.notify("Bases new note: " .. message, vim.log.levels.WARN)
end

function M.prompt(state, group_value, open)
  local result, definition = state.result, state.definition
  if
    not definition
    or not result
    or result.status ~= "ready"
    or result.freshness ~= "current"
    or not (
      result.view_type == "table"
      or result.view_type == "list"
      or result.view_type == "cards"
      or state.board_mode
    )
  then
    return refuse "requires a current supported view"
  end
  local revision = state.query.context.property_types_revision
  vim.ui.input({ prompt = "New note (vault-relative path): " }, function(input)
    if not input or vim.trim(input) == "" or vim.api.nvim_get_current_buf() ~= state.buf then
      return
    end
    local types = property_types.get(scope.index_opts(state.scope))
    if
      state.result ~= result
      or not controls.definition_current(state, definition)
      or types.status == "invalid"
      or not vim.deep_equal(revision, types.revision)
    then
      return refuse "refresh with a valid definition and property types first"
    end
    local path, err = destination(state.scope, input)
    if not path then
      return refuse(err)
    end
    local lines, reason = defaults(definition, result.grouping, group_value, types)
    if not lines then
      return refuse(reason)
    end
    lines[#lines + 1] = "# " .. vim.fn.fnamemodify(path, ":t:r")
    open(state, path)
    -- BufNewFile handlers may populate or redirect this buffer. Leave them alone.
    if
      vim.api.nvim_buf_get_name(0) ~= path
      or vim.uv.fs_lstat(path)
      or vim.bo.modified
      or vim.bo.readonly
      or not vim.bo.modifiable
      or vim.api.nvim_buf_line_count(0) ~= 1
      or vim.fn.getline(1) ~= ""
    then
      return refuse "the opened buffer is not empty and writable"
    end
    vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
    require("obsidian.bases.pending").mark(vim.api.nvim_get_current_buf())
    vim.api.nvim_win_set_cursor(0, { #lines, 0 })
  end)
end

return M
