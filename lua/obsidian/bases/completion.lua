local api = vim.api
local yaml = require "obsidian.yaml"
local M = {}

local file_properties = {
  "backlinks",
  "basename",
  "ctime",
  "embeds",
  "ext",
  "folder",
  "links",
  "mtime",
  "name",
  "path",
  "properties",
  "size",
  "tags",
}

local function index_options(buf)
  if not Obsidian or not Obsidian.opts then
    return
  end
  local path = api.nvim_buf_get_name(buf)
  local obsidian = require "obsidian.api"
  local workspace = obsidian.find_workspace(path)
  if not workspace then
    return
  end
  local scope = require "obsidian.bases.scope"
  local vault = scope.new(workspace.root, obsidian._workspace_opts(workspace))
  if vault then
    local opts = scope.index_opts(vault)
    if require("obsidian.index.files").path_filter(opts)(path) then
      return opts
    end
  end
end

-- The shared index updates its rows in place. Cache just the distinct names
-- per live revision, not references to notes or completion buffers.
local indexed = setmetatable({}, { __mode = "k" })
local function collect(rows, _, generation)
  if not rows or (indexed[rows] and indexed[rows].generation == generation) then
    return
  end
  local names = {}
  for _, row in pairs(rows) do
    for name in pairs(row.properties or {}) do
      names[name] = true
    end
  end
  indexed[rows] = { generation = generation, names = names }
end

-- Start the asynchronous scan on insert, not on startup, read or validation.
-- Native completion is synchronous and must never wait for a vault scan.
function M.prepare(buf)
  local opts = index_options(buf)
  if opts then
    require("obsidian.index.files").get(collect, opts)
  end
end

local function note_properties(base)
  local names = { aliases = true, tags = true, id = true }
  if type(base.properties) == "table" then
    for key in pairs(base.properties) do
      if type(key) == "string" and not key:match "^file%." and not key:match "^formula%." then
        names[(key:gsub("^note%.", ""))] = true
      end
    end
  end
  local opts = index_options(0)
  if opts then
    for name in pairs(require("obsidian.properties.types").get(opts).types) do
      names[name] = true
    end
    local files = require "obsidian.index.files"
    files.get(collect, opts)
    local entry = indexed[files.peek(opts)]
    if entry then
      for name in pairs(entry.names) do
        names[name] = true
      end
    end
  end
  return names
end

local function in_string(prefix)
  local quote
  local escaped = false
  for i = 1, #prefix do
    local c = prefix:sub(i, i)
    if escaped then
      escaped = false
    elseif c == "\\" then
      escaped = true
    elseif c == quote then
      quote = nil
    elseif not quote and (c == '"' or c == "'") then
      quote = c
    end
  end
  return quote ~= nil
end

local marker = "__obsidian_completion__"

-- Neovim removes the completion word before the second call. Put a temporary
-- scalar in the local snapshot so even an empty list item gets a YAML path.
local function context()
  local row, col = unpack(api.nvim_win_get_cursor(0))
  local lines = api.nvim_buf_get_lines(0, 0, -1, false)
  local before, after = lines[row]:sub(1, col), lines[row]:sub(col + 1)
  if before:match "^%s+$" and not after:match "^%s*:" then
    after = ": {}"
  end
  lines[row] = before .. marker .. after
  local ok, base, _, elements = pcall(yaml.loads, lines)
  if not ok or type(base) ~= "table" then
    return
  end
  if type(base.properties) == "table" and base.properties[marker] ~= nil then
    base.properties[marker] = nil
    return base, "property"
  end
  if type(base.views) == "table" then
    for _, view in ipairs(base.views) do
      if type(view) == "table" and type(view.summaries) == "table" and view.summaries[marker] ~= nil then
        return base, "property"
      end
    end
  end
  for _, element in ipairs(elements) do
    local range, path = element.range, element.path
    if
      range.start_row <= row - 1
      and range.end_row >= row - 1
      and type(element.value) == "string"
      and element.value:find(marker, 1, true)
    then
      local field = path[1] == "views" and path[3] or path[1]
      if field == "filters" or path[1] == "formulas" or path[1] == "summaries" then
        local prefix = range.start_row == row - 1 and before:sub(range.start_col + 1) or before
        local quote = prefix:match "^['\"]"
        if quote == "'" then
          prefix = prefix:sub(2):gsub("''", "'")
        elseif quote == '"' then
          prefix = prefix:sub(2):gsub('\\"', '"')
        end
        if not in_string(prefix) then
          return base, "expression", quote, path[1] == "formulas" and path[2] or nil
        end
      elseif
        path[1] == "views"
        and (
          field == "order"
          or field == "image"
          or (field == "sort" and path[5] == "property")
          or (field == "groupBy" and path[4] == "property")
        )
      then
        return base, "property"
      end
    end
  end
end

local function identifier(name)
  return type(name) == "string" and name:match "^[%a_][%w_]*$"
end

---@param findstart integer
---@param lead string
---@return integer|string[]
function M.complete(findstart, lead)
  if findstart == 1 then
    local before = api.nvim_get_current_line():sub(1, vim.fn.col "." - 1)
    return #before - #before:match "[%w_.\128-\255]*$"
  end
  local base, kind, quote, current = context()
  if not base then
    return {}
  end
  local words = {}
  local function add(word, label)
    if vim.startswith((label or word):lower(), lead:lower()) and not word:find "%c" then
      words[word] = true
    end
  end
  for _, name in ipairs(file_properties) do
    add("file." .. name)
  end
  if type(base.formulas) == "table" then
    for name in pairs(base.formulas) do
      if type(name) == "string" and name ~= current and (kind == "property" or identifier(name)) then
        add("formula." .. name)
      end
    end
  end
  local properties = kind == "expression" and lead:match "^file%.properties%."
  local receiver = properties and "file.properties" or "note"
  if properties or (not lead:match "^file%." and not lead:match "^formula%.") then
    for name in pairs(note_properties(base)) do
      if type(name) == "string" and name ~= "" then
        local label = receiver .. "." .. name
        if kind == "property" or identifier(name) then
          add(name)
          add(label)
        else
          local word = receiver .. "[" .. vim.json.encode(name) .. "]"
          if quote == "'" then
            word = word:gsub("'", "''")
          elseif quote == '"' then
            word = word:gsub('"', '\\"')
          end
          add(word, label)
        end
      end
    end
  end
  local result = vim.tbl_keys(words)
  table.sort(result)
  return result
end

return M
