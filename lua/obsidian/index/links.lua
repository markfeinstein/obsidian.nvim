-- Shared path precedence for cached backlink counts and Bases snapshots.
local vim_uri = require("obsidian.compat").uri
local filetypes = require "obsidian.filetypes"
local uri = require "obsidian.uri"

local M = {}
local markdown_extensions = { md = true, markdown = true, qmd = true }

local function lookup_add(lookup, key, path)
  key = key:lower()
  local values = lookup[key]
  if not values then
    lookup[key] = { path }
  elseif not vim.tbl_contains(values, path) then
    values[#values + 1] = path
  end
end

local function without_markdown_extension(path)
  local extension = filetypes.extension(path)
  if markdown_extensions[extension] then
    return path:sub(1, -(#extension + 2))
  end
  return path
end

---@class obsidian.index.LinkLookup
---@field paths table<string, string[]>
---@field note_paths table<string, string[]>
---@field aliases table<string, string[]>
---@field note_dirs string[]? Additional exact paths for native note navigation.

---@return obsidian.index.LinkLookup
function M.new(note_dirs)
  return { paths = {}, note_paths = {}, aliases = {}, note_dirs = note_dirs }
end

function M.add(lookup, path, relative)
  local rel = relative:gsub("\\", "/")
  lookup_add(lookup.paths, rel, path)
  lookup_add(lookup.note_paths, without_markdown_extension(rel), path)
  local suffix = rel
  while suffix do
    lookup_add(lookup.aliases, suffix, path)
    lookup_add(lookup.aliases, without_markdown_extension(suffix), path)
    suffix = suffix:match "^[^/]+/(.+)$"
  end
end

function M.internal(target)
  return not uri.is_uri(target) and not vim.startswith(target, "//")
end

local function target_candidates(target, source_rel, note_dirs)
  if target == "" or not M.internal(target) then
    return {}
  end
  local candidates = {}
  local function add(value, exact)
    value = vim.fs.normalize(value):gsub("\\", "/"):gsub("^%./", ""):gsub("^/", "")
    candidates[#candidates + 1] = { path = value, exact = exact }
  end
  if vim.startswith(target, "./") or vim.startswith(target, "../") then
    add(vim.fs.joinpath(vim.fs.dirname(source_rel), target), true)
  else
    -- Match native note navigation: exact sibling, vault path, unique suffix.
    if not vim.startswith(target, "/") then
      add(vim.fs.joinpath(vim.fs.dirname(source_rel), target), true)
      if note_dirs then
        for _, dir in ipairs(note_dirs) do
          add(vim.fs.joinpath(dir, target), true)
        end
      end
    end
    add(target, vim.startswith(target, "/"))
  end
  return candidates
end

function M.resolve(target, source_rel, lookup)
  local ok, decoded = pcall(vim_uri.decode, target)
  target = (ok and decoded or target):gsub("\\", "/"):gsub("[#%^].*$", "")
  return M.resolve_decoded(target, source_rel, lookup)
end

function M.resolve_decoded(target, source_rel, lookup, prefer_md)
  local candidates = target_candidates(target, source_rel, lookup.note_dirs)
  -- Native navigation checks exact .md filenames before alternate extensions.
  -- Keep mixed-extension ambiguity visible in Bases; for an actual rename,
  -- target only the exact .md file navigation would open.
  local exact
  for i, candidate in ipairs(candidates) do
    local key = candidate.path:lower()
    local matches = lookup.paths[key]
    if not matches and not filetypes.kind(key) and lookup.paths[key .. ".md"] then
      matches = prefer_md and lookup.paths[key .. ".md"] or lookup.note_paths[key]
    end
    if matches then
      if #matches ~= 1 or (exact and exact ~= matches[1]) then
        return nil
      end
      -- The native sibling candidate wins. Otherwise never choose between
      -- conflicting configured destinations for a file operation.
      if i == 1 or not prefer_md then
        return matches[1]
      end
      exact = matches[1]
    end
  end
  if exact then
    return exact
  end
  for _, candidate in ipairs(candidates) do
    local key = candidate.path:lower()
    -- Never let a basename elsewhere make an exact path ambiguous. Explicit
    -- relative/root paths must also not fall back to a different vault file.
    local matches = lookup.note_paths[key] or (not candidate.exact and lookup.aliases[key] or nil)
    if matches then
      return #matches == 1 and matches[1] or nil
    end
  end
end

return M
