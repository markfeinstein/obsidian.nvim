local buffer = require "obsidian.bases.buffer"
local filetypes = require "obsidian.filetypes"
local fs_util = require "obsidian.util.fs"
local Note = require "obsidian.note"
local Path = require "obsidian.path"
local Range = require "obsidian.range"
local property_types = require "obsidian.properties.types"
local yaml = require "obsidian.yaml"
local yaml_util = require "obsidian.yaml.util"

local M = {}

local reserved_properties = {
  id = true,
  aliases = true,
  tags = true,
}
local BOM = "\239\187\191"
local markdown_extensions = {
  md = true,
  markdown = true,
  qmd = true,
}

---@param path string
---@return boolean
function M.supports_note_path(path)
  return markdown_extensions[filetypes.extension(path)] == true
end

---Return the normalized path only when `parsed` identifies a successfully parsed,
---supported Markdown-like note at that path.
---@param path string
---@param parsed obsidian.Note|table
---@return string|nil
function M.note_identity(path, parsed)
  if type(path) ~= "string" or not M.supports_note_path(path) then
    return nil
  end
  path = tostring(Path.new(path):resolve())
  if Note.is_note_obj(parsed) then
    if not parsed.path or tostring(parsed.path) ~= path then
      return nil
    end
  elseif type(parsed) ~= "table" or parsed.kind ~= "note" then
    return nil
  end
  return path
end

---@class obsidian.bases.EditRequest
---@field path string
---@field property string
---@field expected any
---@field revision table
---@field input string
---@field insert_missing boolean|nil
---@field declared_type string|nil
---@field property_types_revision table|nil
---@field vault string|nil
---@field config_dir string|nil

---@class obsidian.bases.EditResult
---@field bufnr integer
---@field property string
---@field old_value any
---@field new_value any
---@field changedtick integer
---@field changed boolean
---@field inserted boolean|nil

---@param property string
---@return string|nil
---@return string|nil
function M.property_key(property)
  if vim.startswith(property, "file.") then
    return nil, "file properties are read-only"
  elseif vim.startswith(property, "formula.") then
    return nil, "formula properties are read-only"
  elseif vim.startswith(property, "note.") then
    property = property:sub(6)
  end
  if property == "" or property:find("[", 1, true) or property:find(".", 1, true) then
    return nil, "only top-level note properties are editable"
  end
  return property, nil
end

local function stat_matches(stat, revision)
  return stat ~= nil
    and stat.type == "file"
    and stat.mtime.sec == revision.mtime_sec
    and stat.mtime.nsec == revision.mtime_nsec
    and stat.size == revision.size
end

local function load_target(path, revision)
  local bufnr = buffer.find(path)
  if revision.kind == "buffer" then
    if not bufnr or not vim.api.nvim_buf_is_loaded(bufnr) then
      return nil, "the source buffer is no longer loaded"
    end
    if bufnr ~= revision.bufnr or vim.api.nvim_buf_get_changedtick(bufnr) ~= revision.changedtick then
      return nil, "the note changed after this result was evaluated"
    end
    return bufnr, nil
  elseif revision.kind ~= "disk" then
    return nil, "the result has no supported source revision"
  end

  if not stat_matches(vim.uv.fs_stat(path), revision) then
    return nil, "the note changed on disk after this result was evaluated"
  end
  if bufnr and vim.api.nvim_buf_is_loaded(bufnr) and vim.bo[bufnr].modified then
    return nil, "the note has unsaved changes newer than this result"
  end
  if not bufnr then
    bufnr = vim.fn.bufadd(path)
  end
  vim.fn.bufload(bufnr)
  -- bufload() does not reload an already loaded, unmodified buffer. A result
  -- may describe newer disk content while the property itself is unchanged.
  local ok, disk_lines = pcall(vim.fn.readfile, path)
  if not ok then
    return nil, "the note could not be read while preparing the edit"
  end
  if disk_lines[1] then
    disk_lines[1] = disk_lines[1]:gsub("^" .. BOM, "")
  else
    disk_lines = { "" }
  end
  if not vim.deep_equal(disk_lines, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) then
    return nil, "the note buffer differs from disk; reload it before editing"
  end
  if not stat_matches(vim.uv.fs_stat(path), revision) then
    return nil, "the note changed on disk while preparing the edit"
  end
  return bufnr, nil
end

local function find_element(note, property)
  for _, element in ipairs(note.frontmatter_elements or {}) do
    if #element.path == 1 and element.path[1] == property then
      return element
    end
  end
end

local function is_link(value)
  return value:match "^!?%[%[.-%]%]$" ~= nil or value:match "^%[[^%]]+%]%([^%)]+%)$" ~= nil
end

local function date_parts(value)
  local year, month, day = value:match "^(%d%d%d%d)%-(%d%d)%-(%d%d)$"
  local hour, minute, second
  local has_time = false
  if not year then
    ---@type string|nil
    local suffix
    year, month, day, hour, minute, suffix = value:match "^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d)(.*)$"
    if not year or not suffix then
      return nil
    end
    has_time = true
    second = "0"
    if vim.startswith(suffix, ":") then
      second, suffix = suffix:match "^:(%d%d)(.*)$"
      if not second or not suffix then
        return nil
      end
      if vim.startswith(suffix, ".") then
        suffix = suffix:match "^%.%d+(.*)$"
        if not suffix then
          return nil
        end
      end
    end
    if suffix ~= "" and suffix ~= "Z" then
      local offset_hour, offset_minute = suffix:match "^[+-](%d%d):?(%d%d)$"
      if not offset_hour or tonumber(offset_hour) > 23 or tonumber(offset_minute) > 59 then
        return nil
      end
    end
  end
  if not year then
    return nil
  end
  year = assert(tonumber(year), "invalid date year")
  month = assert(tonumber(month), "invalid date month")
  day = assert(tonumber(day), "invalid date day")
  hour = has_time and assert(tonumber(hour), "invalid date hour") or 0
  minute = has_time and assert(tonumber(minute), "invalid date minute") or 0
  second = has_time and second ~= "" and assert(tonumber(second), "invalid date second") or 0
  local days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
  if year % 400 == 0 or (year % 4 == 0 and year % 100 ~= 0) then
    days[2] = 29
  end
  if month < 1 or month > 12 or day < 1 or day > days[month] then
    return nil
  end
  if hour > 23 or minute > 59 or second > 59 then
    return nil
  end
  return { year = year, month = month, day = day, hour = hour, minute = minute, second = second, has_time = has_time }
end

---@param value any
---@param declared_type string|nil
---@return "null"|"list"|"object"|"link"|"date"|"datetime"|"string"|"number"|"boolean"|"unknown"
function M.value_kind(value, declared_type)
  local declared_family = declared_type and property_types.family_by_type[declared_type] or nil
  if declared_family then
    if declared_family == "string" and type(value) == "string" and is_link(value) then
      return "link"
    end
    return declared_family
  elseif value == nil or value == vim.NIL then
    return "null"
  elseif type(value) == "table" then
    return vim.islist(value) and "list" or "object"
  elseif type(value) == "string" then
    if is_link(value) then
      return "link"
    elseif date_parts(value) then
      return "date"
    end
    return "string"
  elseif type(value) == "number" then
    return "number"
  elseif type(value) == "boolean" then
    return "boolean"
  end
  return "unknown"
end

local function is_finite(value)
  return value == value and value ~= math.huge and value ~= -math.huge
end

local function encode_scalar(value)
  if value == nil or value == vim.NIL then
    return "null"
  elseif type(value) == "table" or (type(value) == "number" and not is_finite(value)) then
    return nil
  end
  local encoded = yaml.dumps(value)
  if encoded:find("\n", 1, true) then
    return nil
  end
  local ok, decoded = pcall(yaml.loads, { "value: " .. encoded })
  if not ok or type(decoded) ~= "table" or not vim.deep_equal(decoded.value, value) then
    return nil
  end
  return encoded
end

local function scalar_input(value)
  local replacement = encode_scalar(value)
  if not replacement then
    return nil, nil, "the scalar cannot be represented safely by the current YAML parser"
  end
  return value, replacement, nil
end

local function flow_list(values)
  local encoded = {}
  for _, value in ipairs(values) do
    local scalar = encode_scalar(value)
    if not scalar then
      return nil
    end
    -- Plain scalars have stricter rules inside a flow collection than on a
    -- property line. Single quotes preserve punctuation and backslashes.
    if type(value) == "string" and value:find "[,%[%]{}]" then
      scalar = "'" .. value:gsub("'", "''") .. "'"
    end
    encoded[#encoded + 1] = scalar
  end
  local replacement = "[" .. table.concat(encoded, ", ") .. "]"
  local ok, decoded = pcall(yaml.loads, { "value: " .. replacement })
  if not ok or type(decoded) ~= "table" or not vim.deep_equal(decoded.value, values) then
    return nil
  end
  return replacement
end

---@param value any
---@param declared_type string|nil
---@return string?
function M.input_default(value, declared_type)
  if type(value) == "table" then
    if not vim.islist(value) then
      return nil
    end
    return flow_list(value)
  elseif M.value_kind(value, declared_type) == "list" then
    -- A scalar with a list hint is not an empty list. Never discard it
    -- (or an unrepresentable value) just by accepting the prompt.
    return flow_list { value }
  elseif value == nil or value == vim.NIL then
    return ""
  end
  return tostring(value)
end

---@type fun(input: string): any[]|nil, string|nil
local parse_list_input

local function coerce_input(input, current, declared_type)
  local kind = M.value_kind(current, declared_type)
  if kind == "list" then
    local values, err = parse_list_input(input)
    if not values then
      return nil, nil, err
    end
    local replacement = flow_list(values)
    if not replacement then
      return nil, nil, "the list cannot be represented safely by the current YAML parser"
    end
    return values, replacement, nil
  elseif kind == "null" then
    if vim.trim(input):lower() == "null" then
      return vim.NIL, "null"
    end
    return nil, nil, "null properties need a declared type before changing value"
  elseif kind == "number" then
    local value = tonumber(vim.trim(input))
    if value == nil then
      return nil, nil, "expected a number"
    elseif not is_finite(value) then
      return nil, nil, "expected a finite number"
    end
    return scalar_input(value)
  elseif kind == "boolean" then
    local normalized = vim.trim(input):lower()
    if normalized ~= "true" and normalized ~= "false" then
      return nil, nil, "expected true or false"
    end
    local value = normalized == "true"
    return scalar_input(value)
  elseif kind == "object" or kind == "unknown" then
    return nil, nil, "objects and unsupported property types are read-only"
  end

  if input:find("\n", 1, true) or input:find("\r", 1, true) then
    return nil, nil, "multiline scalar editing is not supported"
  end
  local value = input
  if kind == "link" then
    value = vim.trim(input)
    if value == "" then
      return nil, nil, "link targets cannot be empty"
    elseif not is_link(value) then
      if value:find("%[%[", 1) or value:find("%]%]", 1) then
        return nil, nil, "expected a complete wikilink, Markdown link, or bare link target"
      end
      value = "[[" .. value .. "]]"
    end
  elseif kind == "date" or kind == "datetime" then
    value = vim.trim(input)
    local parts = date_parts(value)
    if
      not parts
      or (kind == "datetime" and not parts.has_time)
      or (kind == "date" and declared_type and parts.has_time)
    then
      local message = kind == "datetime" and "expected an ISO datetime"
        or declared_type and "expected an ISO date"
        or "expected an ISO date or datetime"
      return nil, nil, message
    end
  end
  return scalar_input(value)
end

parse_list_input = function(input)
  if input:find("\n", 1, true) or input:find("\r", 1, true) then
    return nil, "list input must be a single YAML flow list"
  end
  local trimmed = vim.trim(input)
  if not vim.startswith(trimmed, "[") or not vim.endswith(trimmed, "]") then
    return nil, "list input must use YAML flow syntax, for example [one, two]"
  end
  local ok, decoded = pcall(yaml.loads, { "value: " .. trimmed })
  local values = ok and type(decoded) == "table" and decoded.value or nil
  if type(values) ~= "table" or not vim.islist(values) then
    return nil, "expected a YAML list"
  end
  for _, value in ipairs(values) do
    if type(value) == "table" then
      return nil, "nested lists and objects are read-only"
    end
  end
  return values, nil
end

local function property_line(document, property)
  local frontmatter = document.frontmatter
  if not frontmatter or not frontmatter.body_range then
    return nil
  end
  for row = frontmatter.body_range.start_row, frontmatter.body_range.end_row - 1 do
    local line = document.lines[row + 1] or ""
    if not line:match "^%s" then
      local key = line:match "^([%w_][%w_ /()%-]*):"
      if key == property then
        return row, line
      end
    end
  end
end

local function list_elements(note, property)
  local elements = {}
  for _, element in ipairs(note.frontmatter_elements or {}) do
    if #element.path >= 2 and element.path[1] == property then
      if #element.path ~= 2 or type(element.path[2]) ~= "number" or type(element.value) == "table" then
        return nil, "nested lists and objects are read-only"
      end
      if element.range.start_row ~= element.range.end_row then
        return nil, "multiline list items are read-only"
      end
      elements[#elements + 1] = element
    end
  end
  table.sort(elements, function(left, right)
    return left.path[2] < right.path[2]
  end)
  return elements, nil
end

---@class obsidian.bases.EditTarget
---@field document obsidian.parse.Document
---@field bufnr integer
---@field tick integer
---@field start_row integer
---@field lines string[]
---@field values table<string, any>

---Check the proposed YAML against the raw mapping, not normalized Note metadata.
---A string replaces a single lexeme; a list replaces whole lines.
---@param target obsidian.bases.EditTarget
---@param range obsidian.Range
---@param replacement string|string[]
local function apply_patch(target, property, value, range, replacement)
  local body = target.lines
  local first = range.start_row - target.start_row + 1
  if type(replacement) == "string" then
    local line = body[first]
    body[first] = line:sub(1, range.start_col) .. replacement .. line:sub(range.end_col + 1)
  else
    local patched = vim.list_slice(body, 1, first - 1)
    vim.list_extend(patched, replacement)
    vim.list_extend(patched, body, range.end_row - target.start_row + 1)
    body = patched
  end
  local old_value = target.values[property]
  target.values[property] = value
  local ok, decoded = pcall(yaml.loads, body)
  if not ok or not vim.deep_equal(decoded, target.values) then
    return nil, "the edit would not preserve the expected frontmatter"
  end
  local bufnr = target.bufnr
  if vim.api.nvim_buf_get_changedtick(bufnr) ~= target.tick then
    return nil, "the note changed while preparing the edit"
  end
  if type(replacement) == "string" then
    vim.api.nvim_buf_set_text(bufnr, range.start_row, range.start_col, range.end_row, range.end_col, { replacement })
  else
    if not target.document.frontmatter then
      replacement = { "---", replacement[1], "---", "" }
    end
    vim.api.nvim_buf_set_lines(bufnr, range.start_row, range.end_row, false, replacement)
  end
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  require("obsidian.bases.pending").mark(bufnr)
  vim.b[bufnr].obsidian_bases_patch = { tick = tick, path = vim.api.nvim_buf_get_name(bufnr) }
  return {
    bufnr = bufnr,
    property = property,
    old_value = old_value,
    new_value = value,
    changedtick = tick,
    changed = true,
    inserted = old_value == nil or nil,
  },
    nil
end

local function edit_list(target, note, property, current, expected, input)
  if not flow_list(current) then
    return nil, "nested or unrepresentable lists are read-only"
  end
  if not vim.deep_equal(current, expected) then
    return nil, "the property value changed after this result was evaluated"
  end
  local values, parse_err = parse_list_input(input)
  if not values then
    return nil, parse_err
  end
  if vim.deep_equal(values, current) then
    return {
      bufnr = target.bufnr,
      property = property,
      old_value = current,
      new_value = values,
      changedtick = target.tick,
      changed = false,
    },
      nil
  end
  local document = target.document
  local row, source_line = property_line(document, property)
  if not row then
    return nil, "the list property has no safe top-level source range"
  end
  local stripped = yaml_util.strip_comments(source_line)
  local colon = stripped:find(":", 1, true)
  local after = colon and stripped:sub(colon + 1) or ""
  local leading = after:match "^(%s*)" or ""
  local source_value = vim.trim(after)
  local replacement = flow_list(values)
  if not replacement then
    return nil, "the list cannot be represented safely by the current YAML parser"
  end
  if vim.startswith(source_value, "[") and vim.endswith(source_value, "]") then
    local start_col = assert(colon, "property line is missing a colon") + #leading
    return apply_patch(target, property, values, Range.new(row, start_col, row, #stripped), replacement)
  else
    if #values == 0 then
      return nil, "emptying a block-style list is not supported"
    end
    local elements, elements_err = list_elements(note, property)
    if not elements or #elements == 0 then
      return nil, elements_err or "the block list has no safe item ranges"
    end
    local start_row = elements[1].range.start_row
    ---@cast start_row integer
    local end_row = elements[#elements].range.end_row + 1
    local item_line = document.lines[start_row + 1] or ""
    local indent = item_line:match "^(%s*)%-" or "  "
    local replacement_lines = {}
    for _, value in ipairs(values) do
      replacement_lines[#replacement_lines + 1] = indent .. "- " .. assert(encode_scalar(value))
    end
    return apply_patch(target, property, values, Range.new(start_row, 0, end_row, 0), replacement_lines)
  end
end

local function infer_missing_input(input, declared_type)
  if declared_type then
    if not property_types.family_by_type[declared_type] then
      return nil, nil, "unsupported declared property types are read-only"
    end
    return coerce_input(input, nil, declared_type)
  end
  if input:find("\n", 1, true) or input:find("\r", 1, true) then
    return nil, nil, "multiline scalar editing is not supported"
  end
  local normalized = vim.trim(input)
  local lower = normalized:lower()
  if lower == "true" or lower == "false" then
    local value = lower == "true"
    return scalar_input(value)
  elseif lower == "null" or normalized == "~" then
    return vim.NIL, "null", nil
  elseif
    normalized:match "^[+-]?%d+$"
    or normalized:match "^[+-]?%d+%.%d+$"
    or normalized:match "^[+-]?%d+[eE][+-]?%d+$"
    or normalized:match "^[+-]?%d+%.%d+[eE][+-]?%d+$"
  then
    local value = tonumber(normalized)
    if value ~= nil then
      if not is_finite(value) then
        return nil, nil, "expected a finite number"
      end
      return scalar_input(value)
    end
  end
  return scalar_input(input)
end

---A board move cannot rely on stringifying the group label: "1" and 1
---are different groups. Use exactly the coercion that apply() will use.
function M.group_input(value, expected, declared_type)
  if value == nil or value == vim.NIL or type(value) == "table" or type(expected) == "table" then
    return nil
  end
  local input = tostring(value)
  local decoded, replacement
  if expected == nil then
    decoded, replacement = infer_missing_input(input, declared_type)
  else
    decoded, replacement = coerce_input(input, expected, declared_type)
  end
  if replacement and vim.deep_equal(decoded, value) then
    return input
  end
end

function M.group_key(property)
  local key = M.property_key(property)
  if key and not reserved_properties[key] then
    return key
  end
end

local function validate_insert_line(property, value, replacement)
  if property:find("\n", 1, true) or property:find("\r", 1, true) or property:find(":", 1, true) then
    return nil, "the property name cannot be represented safely by the current YAML parser"
  end
  local line = property .. ": " .. replacement
  local ok, decoded, _, elements = pcall(yaml.loads, { line })
  local paths_ok = true
  for _, element in ipairs(elements or {}) do
    if element.path[1] ~= property then
      paths_ok = false
      break
    end
  end
  if
    not ok
    or type(decoded) ~= "table"
    or vim.tbl_count(decoded) ~= 1
    or not vim.deep_equal(decoded[property], value)
    or not paths_ok
  then
    return nil, "the property name cannot be represented safely by the current YAML parser"
  end
  return line, nil
end

---Build a new note's frontmatter with the same round-trip checks as insertion.
---@param property string
---@param value string|number|boolean
---@param declared_type string?
---@return string?, string?
function M.initial_property(property, value, declared_type)
  local encoded = encode_scalar(value)
  if not encoded or (declared_type and not M.group_input(value, nil, declared_type)) then
    return nil, ("cannot safely set %q to the requested type"):format(property)
  end
  return validate_insert_line(property, value, encoded)
end

---@param document obsidian.parse.Document
---@return obsidian.bases.EditTarget?, string?
local function edit_target(document, bufnr, tick)
  local target = { document = document, bufnr = bufnr, tick = tick, start_row = 0, lines = {}, values = {} }
  local frontmatter = document.frontmatter
  if not frontmatter then
    return target, nil
  end
  if frontmatter.termination ~= "delimiter" or not frontmatter.body_range then
    return nil, "frontmatter is not safely replaceable"
  end
  target.start_row = frontmatter.body_range.start_row
  target.lines = vim.list_slice(document.lines, target.start_row + 1, frontmatter.body_range.end_row)
  local ok, value = pcall(yaml.loads, target.lines)
  if not ok then
    return nil, "frontmatter contains invalid YAML"
  end
  -- Empty/comment-only frontmatter is safe to populate. Other roots must be
  -- mappings, including rejecting mixed sequence/mapping tables the parser
  -- currently accepts. Appending a property to a flow root is not safe either.
  if value ~= nil then
    if type(value) ~= "table" or vim.islist(value) then
      return nil, "frontmatter must be a block mapping"
    end
    for key in pairs(value) do
      if type(key) ~= "string" then
        return nil, "frontmatter must be a block mapping"
      end
    end
    for _, line in ipairs(target.lines) do
      local content = vim.trim(yaml_util.strip_comments(line))
      if content ~= "" then
        if vim.startswith(content, "{") then
          return nil, "flow-style frontmatter mappings are read-only"
        end
        break
      end
    end
    target.values = value
  end
  return target, nil
end

local function insert_missing(target, property, input, declared_type)
  if reserved_properties[property] then
    return nil, "id, aliases, and tags require dedicated editors"
  end
  if input == nil then
    return nil, "a value is required"
  end
  local value, replacement, infer_err = infer_missing_input(input, declared_type)
  if infer_err then
    return nil, infer_err
  end
  local line, line_err = validate_insert_line(property, value, assert(replacement, "missing insertion replacement"))
  if not line then
    return nil, line_err
  end

  if not target.document.frontmatter and vim.startswith(target.document.lines[1] or "", BOM) then
    return nil, "frontmatter insertion into a BOM-prefixed note is not supported"
  end
  local row = target.start_row + #target.lines
  return apply_patch(target, property, value, Range.new(row, 0, row, 0), { line })
end

---@param request obsidian.bases.EditRequest
---@return obsidian.bases.EditResult|nil
---@return string|nil
function M.apply(request)
  local property, property_err = M.property_key(request.property)
  if not property then
    return nil, property_err
  end
  if type(request.revision) ~= "table" then
    return nil, "the result has no source revision"
  end
  if request.property_types_revision then
    local latest_types = property_types.get { vault = request.vault, config_dir = request.config_dir }
    if not vim.deep_equal(latest_types.revision, request.property_types_revision) then
      return nil, "property type metadata changed after this result was evaluated"
    end
  end

  local path = vim.fs.normalize(request.path)
  if not M.supports_note_path(path) then
    return nil, "the edit target is not a supported Markdown note"
  elseif request.vault and not fs_util.is_real_subpath(path, request.vault, { allow_missing = true }) then
    return nil, "the edit target is outside the originating vault"
  end
  local bufnr, load_err = load_target(path, request.revision)
  if not bufnr then
    return nil, load_err
  end
  if not vim.bo[bufnr].modifiable or vim.bo[bufnr].readonly then
    return nil, "the note buffer is read-only"
  end

  local before_parse = vim.api.nvim_buf_get_changedtick(bufnr)
  local ok, note = pcall(Note.from_buffer, bufnr, { max_lines = 2147483647 })
  if not ok or not note then
    return nil, "the note could not be parsed"
  end
  if not M.note_identity(path, note) then
    return nil, "the edit target is not a supported Markdown note"
  end
  local target, frontmatter_err = edit_target(note:parsed_document(), bufnr, before_parse)
  if not target then
    return nil, frontmatter_err
  end
  local element = find_element(note, property)
  if not element then
    if request.insert_missing and reserved_properties[property] then
      return nil, "id, aliases, and tags require dedicated editors"
    end
    local current = note.metadata and note.metadata[property] or nil
    if current == nil and reserved_properties[property] then
      current = note[property]
    end
    if type(current) == "table" then
      if vim.islist(current) then
        return edit_list(target, note, property, current, request.expected, request.input)
      end
      return nil, "objects are read-only"
    elseif current ~= nil then
      return nil, "the property has no safe scalar source range"
    elseif request.expected ~= nil then
      return nil, "the property value changed after this result was evaluated"
    elseif request.insert_missing then
      return insert_missing(target, property, request.input, request.declared_type)
    end
    return nil, "only existing top-level scalar properties are editable"
  end
  if element.range.start_row ~= element.range.end_row then
    return nil, "multiline scalar editing is not supported"
  end
  if type(element.value) == "table" then
    return nil, "lists and objects are read-only"
  end
  if not vim.deep_equal(element.value, request.expected) then
    return nil, "the property value changed after this result was evaluated"
  end

  local new_value, replacement, coerce_err = coerce_input(request.input, element.value, request.declared_type)
  if coerce_err then
    return nil, coerce_err
  elseif not replacement then
    return nil, "missing scalar replacement"
  end
  if vim.deep_equal(new_value, element.value) then
    return {
      bufnr = bufnr,
      property = property,
      old_value = element.value,
      new_value = new_value,
      changedtick = before_parse,
      changed = false,
    },
      nil
  end
  -- Implicit nulls have an empty range immediately after the colon.
  if element.value == vim.NIL and Range.is_empty(element.range) then
    replacement = " " .. replacement
  end
  return apply_patch(target, property, new_value, element.range, replacement)
end

return M
