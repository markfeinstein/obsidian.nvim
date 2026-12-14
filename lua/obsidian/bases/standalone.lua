local resolver = require "obsidian.bases.resolver"
local vault_scope = require "obsidian.bases.scope"

local M = {}

---@param buf integer
---@param scope obsidian.bases.VaultScope?
function M.maybe_open(buf, scope)
  scope = scope or require("obsidian")._standalone_bases_scope(buf)
  if not scope then
    return
  end
  local path = vim.api.nvim_buf_get_name(buf)
  local included = require("obsidian.index.files").path_filter(vault_scope.index_opts(scope))
  if not vault_scope.contains(scope, path) or not included(path) then
    return
  end
  local spec, err = resolver.resolve(nil, { source_path = path, scope = scope })
  if not spec then
    require("obsidian.log").err(err or "Could not resolve Base definition")
    return
  end
  require("obsidian.bases.workspace").open(spec, { current = true, raw_buf = buf })
end

---@param path string|nil
---@param workspace_buf integer|nil
---@return integer|nil
function M.open_raw(path, workspace_buf)
  workspace_buf = workspace_buf or vim.api.nvim_get_current_buf()
  local workspace = package.loaded["obsidian.bases.workspace"]
  local state = workspace and workspace.get(workspace_buf)
  path = path or (state and state.spec.path) or vim.api.nvim_buf_get_name(workspace_buf)
  if path == "" or require("obsidian.filetypes").extension(path) ~= "base" then
    require("obsidian.log").err "No standalone .base definition is available"
    return nil
  end
  local buf = state and state.raw_buf or require("obsidian.bases.buffer").find(path)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    buf = vim.fn.bufadd(path)
  end
  vim.fn.bufload(buf)
  vim.b[buf].obsidian_bases_raw = true
  vim.api.nvim_win_set_buf(0, buf)
  if state and vim.api.nvim_buf_is_valid(workspace_buf) then
    vim.api.nvim_buf_delete(workspace_buf, { force = true })
  end
  return buf
end

function M.setup()
  require("obsidian")._setup_standalone_bases()
end

function M.stop()
  pcall(vim.api.nvim_del_augroup_by_name, "obsidian.bases.standalone")
end

return M
