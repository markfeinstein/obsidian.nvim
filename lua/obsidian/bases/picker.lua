local paths = require "obsidian.bases.paths"
local resolver = require "obsidian.bases.resolver"
local scope = require "obsidian.bases.scope"

local M = {}

-- Items contain plain data only: the native picker copies them for fuzzy
-- matching. Resolve again on preview and confirm, not just when enumerating.
local function spec_for(item, vault)
  local path = vim.fs.joinpath(vault.vault, item.path)
  if not require("obsidian.index.files").path_filter(vault)(path) or not scope.contains(vault, path) then
    return nil, "Base is no longer available in this vault"
  end
  return {
    path = path,
    context_path = path,
    scope = vault,
    view = item.view,
    load = function(selection)
      return resolver.load(path, selection or item.view, vault)
    end,
  }
end

local function show(items, vault)
  local preview = vim.api.nvim_create_buf(false, true)
  vim.bo[preview].bufhidden = "hide"
  local timer, query
  local function cancel()
    if timer then
      timer:stop()
      timer:close()
      timer = nil
    end
    if query then
      query:dispose()
      query = nil
    end
  end
  local function display(lines)
    if not vim.api.nvim_buf_is_valid(preview) then
      return
    end
    vim.bo[preview].modifiable = true
    vim.api.nvim_buf_set_lines(preview, 0, -1, false, vim.tbl_map(require("obsidian.bases.layout").single_line, lines))
    vim.bo[preview].modifiable = false
  end
  local function update(item)
    cancel()
    display { "Loading " .. item.path .. "…" }
    timer = vim.defer_fn(function()
      timer = nil
      if not vim.api.nvim_buf_is_valid(preview) then
        return
      end
      local spec, err = spec_for(item, vault)
      if not spec then
        return display { err }
      end
      local def, message = spec.load()
      if not def then
        return display { message }
      end
      local context = scope.index_opts(vault)
      context.partial_formulas = vault.partial_formulas
      context.path, context.date_format, context.view_only = spec.path, vault.date_format, true
      query = require("obsidian.bases.query").new(def, context, function(result)
        if result.status == "refreshing" then
          return
        end
        local lines = { ("%s · %d matched"):format(result.view_name, result.matched_count) }
        if result.diagnostics[1] then
          lines[#lines + 1] = "! " .. result.diagnostics[1]
        end
        local groups = result.groups or { { rows = result.rows } }
        for _, group in ipairs(groups) do
          for _, row in ipairs(group.rows) do
            lines[#lines + 1] = table.concat(row.cells, " · ")
            if #lines >= 11 then
              break
            end
          end
          if #lines >= 11 then
            break
          end
        end
        display(lines)
      end)
      query:refresh()
    end, 80)
    return { buf = preview }
  end
  require("obsidian.picker.ui").select(items, {
    prompt = "Bases and views",
    format_item = function(item)
      return item.path .. (item.view and (" # " .. item.view) or "")
    end,
    preview_item = update,
  }, function(choices)
    cancel()
    if vim.api.nvim_buf_is_valid(preview) then
      vim.api.nvim_buf_delete(preview, { force = true })
    end
    if choices[1] then
      local spec, err = spec_for(choices[1], vault)
      if spec then
        require("obsidian.bases").open_spec(spec)
      else
        vim.notify(err, vim.log.levels.WARN)
      end
    end
  end)
end

function M.open()
  local origin = vim.api.nvim_get_current_buf()
  local state = require("obsidian.bases.workspace").get(origin)
  local vault = state and state.scope or scope.capture(vim.api.nvim_buf_get_name(origin))
  if not vault then
    return
  end
  local names = paths.complete(vault, "", math.huge)
  if #names == 0 then
    vim.notify "No Base files found in this vault"
    return
  end
  -- Yield between batches rather than reading every definition in one frame.
  local items, index = {}, 1
  local function batch()
    if vim.api.nvim_get_current_buf() ~= origin then
      return
    end
    local start = vim.uv.hrtime()
    while names[index] do
      local path = names[index]
      index = index + 1
      local item = { path = path }
      items[#items + 1] = item
      local def = resolver.load(vim.fs.joinpath(vault.vault, path), nil, vault)
      for _, view in ipairs(def and def.views or {}) do
        if type(view) == "table" and type(view.name) == "string" and view.name ~= "" then
          items[#items + 1] = { path = path, view = view.name }
        end
      end
      if vim.uv.hrtime() - start > 5000000 then
        return vim.schedule(batch)
      end
    end
    show(items, vault)
  end
  batch()
end

return M
