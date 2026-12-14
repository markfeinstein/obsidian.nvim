-- Ephemeral workspace choices. Never edit a definition or the Markdown source.
local M = {}

function M.description(state)
  local pieces = {}
  if state.sort then
    local spec = state.sort[1]
    pieces[#pieces + 1] = "sort " .. spec.property .. " " .. spec.direction
  end
  if state.search then
    pieces[#pieces + 1] = "filter " .. state.search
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
          state.sort, state.search = nil, nil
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
