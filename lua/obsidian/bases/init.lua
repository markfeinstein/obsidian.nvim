local resolver = require "obsidian.bases.resolver"
local vault_scope = require "obsidian.bases.scope"

local M = {}

---@param spec table
---@return integer
function M.open_spec(spec)
  return require("obsidian.bases.workspace").open(spec)
end

---@param target string|nil
---@param opts { source_path: string? }|?
---@return integer|nil
---@return string|nil
function M.open(target, opts)
  local spec, err = resolver.resolve(target, opts)
  if not spec then
    return nil, err
  end
  return M.open_spec(spec), nil
end

local MAX_COMPLETIONS = 200

local function complete_views(path, query)
  if path == "" then
    return {}
  end
  local spec = resolver.resolve(path)
  local definition = spec and spec.load()
  if not definition then
    return {}
  end
  local values, seen = {}, {}
  for _, view in ipairs(definition.views) do
    local name = type(view) == "table" and view.name
    if type(name) == "string" and name ~= "" and not seen[name] and name:lower():find(query, 1, true) then
      values[#values + 1] = path .. "#" .. name
      seen[name] = true
      if #values == MAX_COMPLETIONS then
        break
      end
    end
  end
  return values
end

local function complete_paths(query)
  local source = vim.api.nvim_buf_get_name(0)
  local scope = vault_scope.capture(source)
  if not scope then
    return {}
  end
  if
    source ~= ""
    and not source:match "^%a[%w+.-]*://"
    and not vault_scope.contains(scope, source, { allow_missing = true })
  then
    return {}
  end

  local included = require("obsidian.index.files").path_filter(vault_scope.index_opts(scope))
  local values = {}
  for relative, kind in
    vim.fs.dir(scope.vault, {
      depth = 2147483647,
      skip = function(directory)
        return included(vim.fs.joinpath(scope.vault, directory))
      end,
    })
  do
    local lower = relative:lower()
    if (kind == "file" or kind == "link") and vim.endswith(lower, ".base") and lower:find(query, 1, true) then
      local path = vim.fs.joinpath(scope.vault, relative)
      local stat = vim.uv.fs_stat(path)
      if stat and stat.type == "file" and included(path) then
        values[#values + 1] = relative
        if #values == MAX_COMPLETIONS then
          break
        end
      end
    end
  end
  return values
end

---@param query string|nil
---@return string[]
function M.complete(query)
  query = (query or ""):gsub("\\([ \t])", "%1")
  local path, view = resolver.split_target(query)
  local values = path ~= query and complete_views(path, (view or ""):lower()) or complete_paths(query:lower())
  table.sort(values)
  return vim.tbl_map(function(value)
    return vim.fn.escape(value, " \t")
  end, values)
end

return M
