-- Ephemeral workspace choices. Never edit a definition or the Markdown source.
local rules = require "obsidian.bases.rules"
local M = {}

local function selected(state)
  local names = {}
  local order = state.properties or state.definition.view.order
  for _, name in ipairs(type(order) == "table" and order or {}) do
    if type(name) == "string" then
      names[#names + 1] = name
    end
  end
  return #names > 0 and names or { "file.name" }
end

-- Only inspect the materialized index when the user opens a picker. A
-- filtered or empty table must still offer properties of nonmatching notes.
local function available(state)
  local keys = {}
  local function include(name)
    if type(name) == "string" then
      keys[name] = true
    end
  end
  for _, name in ipairs {
    "name",
    "basename",
    "path",
    "ext",
    "folder",
    "size",
    "ctime",
    "mtime",
    "tags",
    "links",
    "backlinks",
    "embeds",
    "properties",
  } do
    include("file." .. name)
  end
  for _, name in ipairs(selected(state)) do
    include(name)
  end
  local saved = state.definition.view.order
  for _, name in ipairs(type(saved) == "table" and saved or {}) do
    include(name)
  end
  for name in pairs(state.definition.properties) do
    include(name)
  end
  for name in pairs(state.definition.formulas) do
    include("formula." .. name)
  end
  local function note_keys(properties)
    for key in pairs(properties or {}) do
      if type(key) == "string" then
        include(keys["note." .. key] and "note." .. key or key)
      end
    end
  end
  for _, row in pairs(require("obsidian.index.files").peek(state.scope) or {}) do
    note_keys(row.properties)
  end
  for _, row in ipairs(state.result.rows) do
    note_keys(row.note)
  end
  local names = vim.tbl_keys(keys)
  table.sort(names)
  return names
end

function M.description(state)
  local pieces = {}
  if state.sort then
    local spec = state.sort[1]
    pieces[#pieces + 1] = "sort " .. spec.property .. " " .. spec.direction
  end
  if state.search then
    pieces[#pieces + 1] = "filter " .. state.search
  end
  if state.filter then
    pieces[#pieces + 1] = rules.description(state.filter)
  end
  if state.properties then
    pieces[#pieces + 1] = "custom columns"
  end
  if #pieces > 0 then
    return "Temporary: " .. table.concat(pieces, " · ")
  end
end

-- A prompt can return before a watched edit reaches the debounced renderer.
-- Re-read the pinned source before changing anything in a different buffer.
function M.definition_current(state, expected)
  local latest = state.spec.load(state.selection)
  return latest ~= nil
    and expected ~= nil
    and latest.identity == expected.identity
    and latest.revision == expected.revision
    and latest.view_index == expected.view_index
    and vim.deep_equal(latest.raw, expected.raw)
end

function M.install(state, refresh)
  local function map(key, label, action)
    vim.keymap.set("n", key, function()
      local previous = state.definition
      -- A missing named view invalidates the selection, not the other views.
      local definition = previous or (key == "v" and state.spec.load(1))
      if not definition then
        return
      end
      local function apply(options)
        if state.definition ~= previous or not vim.api.nvim_buf_is_valid(state.buf) then
          return
        end
        if options.view then
          state.selection = options.view
          state.verified, state.query_key = nil, nil
          state.collapsed = {}
          state.sort, state.search, state.filter = nil, nil, nil
          state.properties, state.widths = nil, {}
        elseif options.filter then
          state.filter = #options.filter.rules > 0 and options.filter or nil
        elseif options.properties then
          state.properties = #options.properties > 0 and options.properties or nil
          if not state.properties then
            state.widths = {}
          end
        elseif options.sort then
          state.sort = options.sort.property and { options.sort } or nil
        else
          state.search = options.search ~= "" and options.search or nil
        end
        refresh(state)
      end
      action(definition, apply)
    end, { buffer = state.buf, desc = "Bases: " .. label, silent = true })
  end

  map("v", "switch view", function(definition, apply)
    local choices = {}
    for i, view in ipairs(definition.views) do
      if type(view) == "table" and not vim.islist(view) then
        local named = type(view.name) == "string" and view.name ~= ""
        choices[#choices + 1] = { view = named and view.name or i, label = named and view.name or "View " .. i }
      end
    end
    vim.ui.select(choices, {
      prompt = "View:",
      format_item = function(item)
        return item.label
      end,
    }, function(item)
      if item then
        apply(item)
      end
    end)
  end)

  map("f", "build property filters", function(_, apply)
    rules.prompt(state.filter, available(state), function(filter)
      apply { filter = filter }
    end)
  end)

  map("c", "choose table columns", function(definition, apply)
    if (definition.view.type or "table") ~= "table" then
      vim.notify("Column visibility requires a table view", vim.log.levels.WARN)
      return
    end
    local names = selected(state)
    local choices = { { label = "Reset columns and widths" } }
    for _, property in ipairs(available(state)) do
      local show = not vim.tbl_contains(names, property)
      choices[#choices + 1] = { label = (show and "Show " or "Hide ") .. property, property = property, show = show }
    end
    vim.ui.select(choices, {
      prompt = "Columns:",
      format_item = function(item)
        return item.label
      end,
    }, function(item)
      if not item then
        return
      elseif not item.property then
        names = {}
      elseif item.show then
        names[#names + 1] = item.property
      else
        names = vim.tbl_filter(function(name)
          return name ~= item.property
        end, names)
        if #names == 0 then
          vim.notify("Keep at least one column visible", vim.log.levels.WARN)
          return
        end
      end
      apply { properties = names }
    end)
  end)

  map("s", "sort rows", function(_, apply)
    local choices = { { label = "Saved order" } }
    for _, column in ipairs(state.result.columns) do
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
      format_item = function(item)
        return item.label
      end,
    }, function(item)
      if item then
        apply { sort = item }
      end
    end)
  end)

  map("/", "filter rows", function(_, apply)
    vim.ui.input({ prompt = "Filter rows (empty clears): ", default = state.search or "" }, function(input)
      if input ~= nil then
        apply { search = input }
      end
    end)
  end)
end

return M
