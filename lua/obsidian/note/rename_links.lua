local filetypes = require "obsidian.filetypes"
local fs = require "obsidian.fs"
local fs_util = require "obsidian.util.fs"
local Path = require "obsidian.path"
local search = require "obsidian.search"
local uri = require "obsidian.uri"
local vim_uri = require("obsidian.compat").uri

local M = {}

---@alias obsidian.rename.NameIndex table<string, table<string, boolean>>
---@class obsidian.rename.LinkContext
---@field root string
---@field before obsidian.rename.NameIndex
---@field after obsidian.rename.NameIndex
---@field old table<string, string> Original paths keyed by destination.
---@field new table<string, string> Destination paths keyed by original.
---@field include_stems boolean

---@class obsidian.rename.LinkMatch
---@field path string
---@field line integer One-based source line.
---@field text string
---@field col integer Zero-based byte column.
---@field length integer
---@field replacement string

-- Rename needs both the old and new namespace, including for didRenameFiles
-- where the files have already moved. Never use fuzzy hits as rename targets.
---@param index obsidian.rename.NameIndex
---@param path string
local function add(index, path)
  local name = vim.fs.basename(path):lower()
  index[name] = index[name] or {}
  index[name][path] = true
end

---@return string|false|nil
local function lookup(index, target, exact)
  local match
  target = target:lower()
  for path in pairs(index[vim.fs.basename(target)] or {}) do
    if (exact and path:lower() == target) or (not exact and vim.endswith(path:lower(), "/" .. target)) then
      if match then
        return false -- ambiguous, do not fall back to another location
      end
      match = path
    end
  end
  return match
end

local function candidate(index, target, exact)
  local kind = filetypes.kind(target:lower())
  if kind == "note" then
    return lookup(index, target, exact)
  elseif kind then
    return nil
  end
  local markdown = lookup(index, target .. ".md", exact)
  if markdown ~= nil then
    return markdown
  end
  -- Bases are addressed only with an explicit extension.
  local quarto = lookup(index, target .. ".qmd", exact)
  local long = lookup(index, target .. ".markdown", exact)
  if quarto ~= nil and long ~= nil then
    return false
  end
  if quarto ~= nil then
    return quarto
  end
  return long
end

local function resolve(index, root, source, target)
  if target == "" or uri.is_uri(target) or vim.startswith(target, "//") then
    return
  end
  if vim.startswith(target, "/") then
    return candidate(index, vim.fs.normalize(vim.fs.joinpath(root, target:sub(2))), true)
  end
  local sibling = vim.fs.normalize(vim.fs.joinpath(vim.fs.dirname(source), target))
  local path = candidate(index, sibling, true)
  if path ~= nil or target:match "^%.%.?/" then
    return path
  end
  path = candidate(index, vim.fs.normalize(vim.fs.joinpath(root, target)), true)
  if path ~= nil then
    return path
  end
  return candidate(index, target, false)
end

---@param target string
---@param source string
---@param root obsidian.Path
---@param callback fun(path: string|false|nil)
function M.resolve_async(target, source, root, callback)
  local index = {}
  target = vim_uri.decode(target):gsub("\\", "/")
  search.find_async(root, vim.fs.basename(target), {}, function(path)
    add(index, path)
  end, function()
    callback(resolve(index, tostring(root), source, target))
  end)
end

---@param context obsidian.rename.LinkContext
local function replacement(ref, source, context)
  local target = vim_uri.decode(ref.target):gsub("\\", "/")
  if not context.include_stems and not target:find("/", 1, true) then
    return
  end
  local old_source = context.old[source] or source
  local old = resolve(context.before, context.root, old_source, target)
  local new = old and context.new[old]
  if not new then
    return
  end

  local new_source = context.new[old_source] or source
  local name = Path.new(new)
  local explicit = filetypes.kind(target:lower()) == "note"
  local prefix = target:match "^(.*/)" or ""
  local result = prefix .. (explicit and name.name or name.stem)
  -- Short names can acquire a new sibling, root or suffix collision. Use an
  -- unambiguous path instead of silently retargeting the link.
  if resolve(context.after, context.root, new_source, result) ~= new then
    local path = explicit and new or new:sub(1, -#name.suffix - 1)
    if target:match "^%.%.?/" then
      result = assert(fs_util.relpath(vim.fs.dirname(new_source), path))
      if not vim.startswith(result, "../") then
        result = "./" .. result
      end
    else
      result = assert(fs_util.relpath(context.root, path))
      if vim.startswith(target, "/") then
        result = "/" .. result
      end
    end
    if resolve(context.after, context.root, new_source, result) ~= new then
      result = assert(fs_util.relpath(vim.fs.dirname(new_source), new))
      if not vim.startswith(result, "../") then
        result = "./" .. result
      end
    end
  end
  if ref.kind == "markdown" or target ~= ref.target then
    result = uri.encode(result, { keep_path_sep = not ref.target:find "%%2[fF]" })
  end
  if result ~= ref.target then
    return result
  end
end

---@param context obsidian.rename.LinkContext
local function collect(paths, context, callback)
  local matches = {}
  for path in pairs(paths) do
    if not fs_util.is_real_subpath(path, context.root) then
      return callback(nil, "Unsafe reference path: " .. path)
    end
    local lines = fs.read_lines(path)
    local row = lines and require("obsidian.cache.note").build_from_lines(path, lines)
    if not row then
      return callback(nil, "Cannot read references: " .. path)
    end
    for _, ref in ipairs(row.links_out or {}) do
      local text = replacement(ref, path, context)
      if text then
        local open = ref.kind == "wiki" and "[[" or "]("
        local pos = ref.raw:find(open, 1, true)
        local start = pos and ref.raw:find(ref.target, pos + 2, true)
        if not start then
          return callback(nil, "Cannot locate reference: " .. path)
        end
        matches[#matches + 1] = {
          path = path,
          line = ref.line,
          text = lines[ref.line],
          col = ref.col + start - 2,
          length = #ref.target,
          replacement = text,
        }
      end
    end
  end
  callback(matches)
end

---@param path_pairs { old_path: string, new_path: string }[]
---@param dir string|obsidian.Path
---@param include_stems boolean
---@param callback fun(matches: obsidian.rename.LinkMatch[]?, err: string?)
function M.find_async(path_pairs, dir, include_stems, callback)
  local context = { before = {}, after = {}, old = {}, new = {}, root = tostring(dir), include_stems = include_stems }
  local terms, names = {}, {}
  for _, pair in ipairs(path_pairs) do
    local old, new = pair.old_path, pair.new_path
    context.old[new] = old
    context.new[old] = new
    add(context.before, old)
    add(context.after, new)
    local path = Path.new(old)
    local term = path.suffix == ".base" and path.name or path.stem
    terms[term] = true
    terms[uri.encode(term)] = true
    names[path.stem:lower()] = true
    names[Path.new(new).stem:lower()] = true
  end

  search.find_async(dir, nil, {}, function(path)
    local stem = vim.fs.basename(path):gsub("%.[^.]+$", "")
    if not context.old[path] and not context.new[path] and names[stem:lower()] then
      add(context.before, path)
      add(context.after, path)
    end
  end, function()
    local paths = {}
    search.search_async(
      dir,
      vim.tbl_keys(terms),
      { fixed_strings = true, ignore_case = true },
      function(match)
        local line = match.lines.text
        if line:find("[[", 1, true) or line:find("](", 1, true) then
          paths[match.path.text] = true
        end
      end,
      vim.schedule_wrap(function(code)
        if code ~= 0 and code ~= 1 then
          return callback(nil, "Reference search failed")
        end
        collect(paths, context, callback)
      end)
    )
  end)
end

return M
