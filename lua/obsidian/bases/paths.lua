local all_files = require "obsidian.index.files"
local vault_scope = require "obsidian.bases.scope"
local volatile = require "obsidian.cache.volatile"

local M = {}

local function eligible(path, included)
  local stat = vim.uv.fs_stat(path)
  return stat and stat.type == "file" and included(path)
end

local function add(paths, relative)
  local name = vim.fs.basename(relative):lower()
  paths.by_name[name] = paths.by_name[name] or {}
  table.insert(paths.by_name[name], relative)
  table.insert(paths.all, relative)
end

-- A watcher may report only a directory when a subtree moves. Deleted
-- paths have no stat, so conservatively retry unless it is another Base.
---@param scope obsidian.bases.VaultScope
---@param events obsidian.lsp.FileEvent[]
---@param name string? Lowercase basename of an unresolved embed.
---@return boolean
function M.events_affect(scope, events, name)
  for _, event in ipairs(events) do
    for _, key in ipairs { "path", "old_path", "new_path" } do
      local path = event[key]
      if path and vault_scope.contains_lexically(scope, path) then
        local basename = vim.fs.basename(path):lower()
        local base = vim.endswith(basename, ".base")
        if basename == name or (not name and base) then
          return true
        end
        if event.type then
          local stat = vim.uv.fs_stat(path)
          if (not stat and not base) or (stat and stat.type == "directory") then
            return true
          end
        end
      end
    end
  end
  return false
end

-- Completion and embed discovery are synchronous. Reuse a ready snapshot,
-- but never start a full Markdown scan just to find a filename.
local index = volatile.vault_index {
  max_entries = 4,
  matches = function(_, events, scope)
    return M.events_affect(scope, events)
  end,
  build = function(scope, done)
    local rows = all_files.peek(scope)
    local paths = {
      all = {},
      by_name = {},
      -- Detect replacement on rescan without keeping evicted note data alive.
      source = setmetatable({ rows or false }, { __mode = "v" }),
    }
    if rows and not scope.rescan then
      for path, row in pairs(rows) do
        if row.extension == "base" then
          add(paths, path:sub(#scope.vault + 2))
        end
      end
    else
      local included = all_files.path_filter(scope)
      local deadline = vim.uv.hrtime() + 1000 * 1000000
      for relative, kind in
        vim.fs.dir(scope.vault, {
          depth = 2147483647,
          skip = function(directory)
            return included(vim.fs.joinpath(scope.vault, directory))
          end,
        })
      do
        if vim.uv.hrtime() >= deadline then
          -- A partial filename set could turn ambiguity into a false match.
          done(nil, "Base lookup timed out")
          return
        end
        if (kind == "file" or kind == "link") and vim.endswith(relative:lower(), ".base") then
          local path = vim.fs.joinpath(scope.vault, relative)
          if eligible(path, included) then
            add(paths, relative)
          end
        end
      end
    end
    done(paths)
  end,
}

local function key(scope)
  return scope.vault .. "\0" .. vim.json.encode { scope.config_dir, scope.ignore_filters }
end

---@param scope obsidian.bases.VaultScope
function M.invalidate(scope)
  index:invalidate(key(scope))
end

-- Command completion also runs without an attached LSP watcher. Make new
-- files written in this editor visible before the next watched-file event.
vim.api.nvim_create_autocmd("BufWritePost", {
  group = vim.api.nvim_create_augroup("obsidian.bases.paths", { clear = true }),
  pattern = "*.[bB][aA][sS][eE]",
  callback = function(args)
    if not Obsidian then
      return
    end
    local path = vim.fs.normalize(args.match)
    local scope = vault_scope.capture(path)
    local paths = scope and index:peek(key(scope))
    if not paths or not vault_scope.contains_lexically(scope, path) then
      return
    end
    local relative = path:sub(#scope.vault + 2)
    local candidates = paths.by_name[vim.fs.basename(path):lower()] or {}
    if not vim.list_contains(candidates, relative) and eligible(path, all_files.path_filter(scope)) then
      add(paths, relative)
    end
  end,
})

---@param scope obsidian.bases.VaultScope
---@param query { name: string?, limit: integer?, included: fun(path: string): boolean, accepts: fun(lower: string): any }
---@param rescan boolean?
---@return string[]?, string?
local function matches(scope, query, rescan)
  local id = key(scope)
  local cached = index:peek(id)
  if rescan or (cached and cached.source[1] ~= (all_files.peek(scope) or false)) then
    index:invalidate(id)
  end
  local opts = vault_scope.index_opts(scope)
  opts.rescan = rescan
  local paths, err
  index:get(id, opts, function(value, failure)
    paths, err = value, failure
  end)
  if not paths then
    return nil, err
  end

  local values = {}
  local candidates = query.name and (paths.by_name[query.name] or {}) or paths.all
  for _, relative in ipairs(candidates) do
    if query.accepts(relative:lower()) then
      local path = vim.fs.joinpath(scope.vault, relative)
      if eligible(path, query.included) then
        values[#values + 1] = relative
        if #values == query.limit then
          break
        end
      elseif not rescan then
        -- A stale candidate can be a rename with a missed watch event.
        -- Retry once from disk, bypassing the stale all-files snapshot.
        return matches(scope, query, true)
      end
    end
  end
  return values
end

---@param scope obsidian.bases.VaultScope
---@param target string
---@param included fun(path: string): boolean
---@return string?, string?
function M.shortest(scope, target, included)
  local suffix = "/" .. vim.fs.normalize(target):gsub("\\", "/"):lower()
  local paths, err = matches(scope, {
    name = vim.fs.basename(suffix),
    included = included,
    accepts = function(lower)
      return vim.endswith("/" .. lower, suffix)
    end,
  })
  if not paths then
    return nil, err .. "; use a vault-relative path: " .. target
  end
  local found, found_real
  for _, relative in ipairs(paths) do
    local path = vim.fs.joinpath(scope.vault, relative)
    local real = vim.uv.fs_realpath(path)
    if real then
      if found and real ~= found_real then
        return nil, "Base target is ambiguous; use a vault-relative path: " .. target
      end
      found, found_real = path, real
    end
  end
  return found
end

---@param scope obsidian.bases.VaultScope
---@param query string
---@param limit integer
---@return string[]
function M.complete(scope, query, limit)
  return matches(scope, {
    limit = limit,
    included = all_files.path_filter(scope),
    accepts = function(lower)
      return lower:find(query, 1, true)
    end,
  }) or {}
end

return M
