local vim_uri = require("obsidian.compat").uri
local buffer = require "obsidian.bases.buffer"
local definition = require "obsidian.bases.definition"
local filetypes = require "obsidian.filetypes"
local Path = require "obsidian.path"
local vault_scope = require "obsidian.bases.scope"

local M = {}

local function split_target(target)
  local path, view = target:match "^(.-)#(.*)$"
  return path or target, view ~= "" and view or nil
end

local function is_base(path)
  return filetypes.extension(path) == "base"
end

local function resolve_shortest(target, scope, included)
  -- Absolute and explicitly relative paths must not silently fall back to a
  -- different file elsewhere. Shortest paths may contain a directory suffix.
  if Path.new(target):is_absolute() then
    return nil
  end
  for component in target:gmatch "[^/\\]+" do
    if component == "." or component == ".." then
      return nil
    end
  end

  return require("obsidian.bases.paths").shortest(scope, target, included)
end

local function resolve_path(target, source_path, scope)
  target = vim.trim(target)
  if target == "" then
    return nil, "Base target is empty"
  end
  target = vim_uri.decode(target)
  if not is_base(target) then
    target = target .. ".base"
  end
  scope = scope or assert(vault_scope.capture(source_path))

  local candidates = {}
  if Path.new(target):is_absolute() then
    candidates[1] = target
  else
    if source_path and source_path ~= "" then
      candidates[#candidates + 1] = vim.fs.joinpath(vim.fs.dirname(source_path), target)
    end
    -- Explicit relative targets have exactly one meaning: relative to the
    -- containing note. Do not redirect a missing ./file to a vault-root file.
    if not target:match "^%.%.?[/\\]" then
      candidates[#candidates + 1] = vim.fs.joinpath(scope.vault, target)
    end
  end

  local outside = false
  local included = require("obsidian.index.files").path_filter(vault_scope.index_opts(scope))
  for _, candidate in ipairs(candidates) do
    candidate = vim.fs.normalize(candidate)
    local stat = vim.uv.fs_stat(candidate)
    if stat then
      if stat.type == "file" and vault_scope.contains(scope, candidate) and included(candidate) then
        return candidate, nil
      elseif not vault_scope.contains(scope, candidate) then
        outside = true
      end
    elseif not vault_scope.contains(scope, candidate, { allow_missing = true }) then
      outside = true
    end
  end
  if outside then
    return nil, "Base target is outside the vault: " .. target
  end
  local shortest, shortest_err = resolve_shortest(target, scope, included)
  if shortest or shortest_err then
    return shortest, shortest_err
  end
  return nil, "Base not found: " .. target
end

local function parse_buffer(bufnr, path, view)
  return definition.parse(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), {
    path = path,
    identity = path,
    revision = vim.api.nvim_buf_get_changedtick(bufnr),
    view = view,
  })
end

-- Only a direct, targetless command may preview a missing leaf. Never
-- resolve a link, a discarded draft or a replacement buffer this way.
local function draft_eligible(buf, path, scope)
  local parent = vim.uv.fs_stat(vim.fs.dirname(path))
  return vim.api.nvim_buf_is_loaded(buf)
    and vim.bo[buf].buftype == ""
    and vim.fs.normalize(vim.api.nvim_buf_get_name(buf)) == path
    and parent
    and parent.type == "directory"
    and not vim.uv.fs_lstat(path)
    and require("obsidian.index.files").path_filter(vault_scope.index_opts(scope))(path)
end

---@param path string
---@param view string|integer|nil
---@param scope obsidian.bases.VaultScope|nil
---@return obsidian.bases.Definition|nil
---@return string|nil
---@return "parse"?
function M.load(path, view, scope)
  path = vim.fs.normalize(path)
  if scope and not vault_scope.contains(scope, path) then
    return nil, "Base target is outside the vault: " .. path
  end
  local bufnr = buffer.find(path)
  if bufnr and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified then
    return parse_buffer(bufnr, path, view)
  end
  return definition.from_file(path, { view = view })
end

---@param target string|nil
---@param opts { source_path: string?, scope: obsidian.bases.VaultScope? }|?
---@return { path: string, view: string|nil, context_path: string, scope: obsidian.bases.VaultScope, load: fun(selection: string|integer?): obsidian.bases.Definition?, string?, "parse"? }|nil
---@return string|nil
function M.resolve(target, opts)
  opts = opts or {}
  local source_path = opts.source_path or vim.api.nvim_buf_get_name(0)
  local scope = opts.scope
  if not scope then
    local scope_err
    scope, scope_err = vault_scope.capture(source_path)
    if not scope then
      return nil, scope_err
    end
  end
  if
    source_path ~= ""
    and not source_path:match "^%a[%w+.-]*://"
    and not vault_scope.contains(scope, source_path, { allow_missing = true })
  then
    return nil, "Base source context is outside the vault: " .. source_path
  end
  local path, view, draft
  if target and vim.trim(target) ~= "" then
    local raw_path
    raw_path, view = split_target(target)
    local resolve_err
    path, resolve_err = resolve_path(raw_path, source_path, scope)
    if not path then
      return nil, resolve_err
    end
  elseif is_base(source_path) then
    local current = vim.api.nvim_get_current_buf()
    local normalized = vim.fs.normalize(source_path)
    if draft_eligible(current, normalized, scope) then
      path, draft = normalized, current
    else
      local resolve_err
      path, resolve_err = resolve_path(source_path, nil, scope)
      if not path then
        return nil, resolve_err
      end
    end
  else
    return nil, "no .base file or Base target was provided"
  end

  local context_path = path
  local spec = {
    path = path,
    view = view,
    context_path = context_path,
    scope = vault_scope.copy(scope),
    load = function(selection)
      if draft and not vim.uv.fs_lstat(path) then
        if not draft_eligible(draft, path, scope) then
          return nil, "Base draft is no longer available: " .. path
        end
        local parsed, err, failure = parse_buffer(draft, path, selection)
        if parsed then
          parsed.draft_size = vim.api.nvim_buf_get_offset(draft, vim.api.nvim_buf_line_count(draft))
        end
        return parsed, err, failure
      end
      draft = nil
      return M.load(path, selection or view, scope)
    end,
  }
  return spec, nil
end

M.split_target = split_target
M.resolve_path = resolve_path

return M
