local filetypes = require "obsidian.filetypes"
local links = require "obsidian.index.links"
local fs = require "obsidian.fs"
local fs_util = require "obsidian.util.fs"
local Path = require "obsidian.path"
local search = require "obsidian.search"
local uri = require "obsidian.uri"
local vim_uri = require("obsidian.compat").uri

local M = {}

---@class obsidian.rename.LinkContext
---@field root string
---@field before obsidian.index.LinkLookup
---@field after obsidian.index.LinkLookup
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

-- Match search.resolve_note_async's configured exact filename candidates.
-- Do not consult a different workspace if the user switches vaults mid-search.
local function new_index(root)
  local api = require "obsidian.api"
  local opts = api._workspace_opts(api.find_workspace(root))
  local dirs = {}
  if opts.notes_subdir then
    dirs[#dirs + 1] = opts.notes_subdir
  end
  if opts.daily_notes and opts.daily_notes.folder then
    dirs[#dirs + 1] = opts.daily_notes.folder
  end
  return links.new(dirs)
end

-- Rename needs both the old and new namespace, including for didRenameFiles
-- where the files have already moved. Never use fuzzy hits as rename targets.
local function add(index, root, path)
  links.add(index, path, assert(fs_util.relpath(tostring(root), path)))
end

local function resolve(index, root, source, target)
  if filetypes.is_attachment(target) then
    return
  end
  return links.resolve_decoded(target, assert(fs_util.relpath(root, source)), index, true)
end

-- Resolve every fragment reference from the file that contains it against
-- the same set of names, even when the buffer is unlisted or modified.
function M.matcher_async(path, root, callback)
  local index = new_index(root)
  add(index, root, path)
  search.find_async(root, Path.new(path).stem, {}, function(candidate)
    add(index, root, candidate)
  end, function()
    callback(function(target, source)
      return resolve(index, tostring(root), source, vim_uri.decode(target):gsub("\\", "/")) == path
    end)
  end)
end

---@param target string
---@param source string
---@param root obsidian.Path
---@param callback fun(path: string|false|nil)
function M.resolve_async(target, source, root, callback)
  local index = new_index(root)
  target = vim_uri.decode(target):gsub("\\", "/")
  search.find_async(root, vim.fs.basename(target), {}, function(path)
    add(index, root, path)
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
    local path = (explicit or name.suffix ~= ".md") and new or new:sub(1, -#name.suffix - 1)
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
  -- A wiki target can be embedded in a quoted frontmatter scalar. Escape
  -- quotes in the target, not the YAML around it or the link's label.
  if ref.kind == "markdown" or target ~= ref.target or result:find "['\"]" then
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
  local context = {
    before = new_index(dir),
    after = new_index(dir),
    old = {},
    new = {},
    root = tostring(dir),
    include_stems = include_stems,
  }
  local terms, names = {}, {}
  for _, pair in ipairs(path_pairs) do
    local old, new = pair.old_path, pair.new_path
    context.old[new] = old
    context.new[old] = new
    add(context.before, dir, old)
    add(context.after, dir, new)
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
      add(context.before, dir, path)
      add(context.after, dir, path)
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
