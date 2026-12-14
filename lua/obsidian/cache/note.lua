local Document = require "obsidian.parse.document"
local Note = require "obsidian.note"
local Range = require "obsidian.range"
local fs = require "obsidian.fs"
local frontmatter = require "obsidian.frontmatter"
local parse_refs = require "obsidian.parse.refs"
local parse_tasks = require "obsidian.parse.line.tasks"
local tags = require "obsidian.tag"
local fs_util = require "obsidian.util.fs"

local M = {}

---@param lines string[]
---@return string[]
local function normalize_line_endings(lines)
  local normalized
  for i, line in ipairs(lines) do
    local value = line:gsub("\r$", "")
    if normalized then
      normalized[i] = value
    elseif value ~= line then
      normalized = {}
      for previous = 1, i - 1 do
        normalized[previous] = lines[previous]
      end
      normalized[i] = value
    end
  end
  return normalized or lines
end

---@param value any
---@return boolean
local function is_cacheable_property(value)
  if type(value) ~= "table" then
    return true
  end
  if not vim.islist(value) or next(value) == nil then
    return false
  end
  for _, item in ipairs(value) do
    if type(item) == "table" then
      return false
    end
  end
  return true
end

-- Frontmatter is not Markdown: index only links wholly contained in a
-- parsed scalar, not keys or comments. Ranges retain document byte offsets.
local function inside_value(range, elements)
  for _, element in ipairs(elements) do
    if element.range.start_row > range.start_row then
      break
    end
    if Range.contains_range(element.range, range) then
      -- Multiline scalar ranges include the "|" indicator. Everything
      -- after the indicator on its own line is a comment, not body text.
      return element.range.start_row == element.range.end_row or range.start_row > element.range.start_row
    end
  end
  return false
end

---Extract outgoing links from a single line.
---@param line string
---@param lnum integer  1-based
---@param document obsidian.parse.Document
---@param elements obsidian.yaml.Element[]
---@return table[]
local function extract_links(line, lnum, document, elements)
  local out = {}
  for _, ref in ipairs(parse_refs.extract(line, { row = lnum - 1, lexical = true })) do
    local origin = Range.new(lnum - 1, ref.range.start_col, lnum - 1, ref.range.start_col + 1)
    if
      (ref.kind == "wiki" or ref.kind == "markdown")
      and (lnum > document:body_start_row() or inside_value(ref.range, elements))
      and not document:intersects(origin, Document.INLINE_EXCLUSIONS)
      and not document:intersects(ref.range, Document.COMMENTS)
    then
      out[#out + 1] = {
        kind = ref.kind,
        raw = ref.raw,
        target = ref.target,
        label = ref.label,
        anchor = ref.anchor,
        block = ref.block,
        embed = ref.embed,
        line = lnum,
        col = ref.range.start_col + 1,
      }
    end
  end
  return out
end

---Convert source lines + stat → CacheNote row.
---@param abs_path string
---@param lines string[]
---@param stat uv.fs_stat.result|nil
---@param opts { preserve_properties: boolean? }|nil
---@return table? row
function M.build_from_lines(abs_path, lines, stat, opts)
  opts = opts or {}
  lines = normalize_line_endings(lines)
  stat = stat or vim.uv.fs_stat(abs_path)
  if not stat or stat.type ~= "file" then
    return nil
  end

  local document = Document.parse(lines)
  local ok, note, warnings = pcall(Note.from_lines, lines, abs_path, {
    collect_sections = true,
    max_lines = #lines,
    document = document,
  })
  if not ok or not note then
    return nil
  end

  local properties = vim.deepcopy(note.metadata or {})
  local declared = opts.preserve_properties and note.declared_empty_lists
  if #note.aliases == 0 and not (declared and declared.aliases) then
    properties.aliases = nil
  end
  if #note.tags == 0 and not (declared and declared.tags) then
    properties.tags = nil
  end
  if not opts.preserve_properties then
    for k, v in pairs(properties) do
      if not is_cacheable_property(v) then
        properties[k] = nil
      end
    end
  end
  local tags_lower = {}
  local tags_seen = {}
  local function add_tag(tag)
    tag = tags.normalize(tag)
    if tag ~= "" and not tags_seen[tag] then
      tags_lower[#tags_lower + 1] = tag
      tags_seen[tag] = true
    end
  end
  for _, occurrence in
    ipairs(tags.extract(lines, {
      frontmatter_elements = note.frontmatter_elements,
      document = document,
    }))
  do
    add_tag(occurrence.tag)
  end

  local headings = {}
  for _, section in ipairs(note.sections or {}) do
    if section.header then
      headings[#headings + 1] = {
        header = section.header,
        anchor = section.anchor,
        level = section.level,
        line = section.heading_range.start_row + 1,
      }
    end
  end

  local links_out = {}
  local tasks = {}
  for i = 1, #lines do
    local line = lines[i] or ""
    for _, link in ipairs(extract_links(line, i, document, note.frontmatter_elements or {})) do
      links_out[#links_out + 1] = link
    end
    local task = parse_tasks.extract(line, { row = i - 1 })[1]
    if
      task
      and task.task_marker_col
      and not document:intersects(
        Range.new(i - 1, task.task_marker_col, i - 1, task.task_marker_col + 3),
        Document.BODY_EXCLUSIONS
      )
    then
      tasks[#tasks + 1] = {
        line = i,
        indent = task.indent,
        state = task.task_state,
        text = task.text,
      }
    end
  end

  local created = fs_util.creation_time(stat)
  local row = {
    kind = "note",
    stat = {
      mtime_sec = stat.mtime.sec,
      mtime_nsec = stat.mtime.nsec,
      ctime_sec = created and created.sec or nil,
      ctime_nsec = created and created.nsec or nil,
      size = stat.size,
    },
  }
  local basename = vim.fn.fnamemodify(abs_path, ":t:r")
  if tostring(note.id) ~= basename then
    row.id = note.id
  end
  if note.aliases and #note.aliases > 0 then
    row.aliases = note.aliases
  end
  if #tags_lower > 0 then
    row.tags = tags_lower
  end
  if
    opts.preserve_properties
    and document.frontmatter
    and (document.frontmatter.termination ~= "delimiter" or warnings[1] == frontmatter.INVALID_YAML)
  then
    -- Keep file-only matches, but never send an incomplete or non-mapping root as properties.
    row.invalid_frontmatter = true
  elseif next(properties) ~= nil then
    row.properties = properties
  end
  if #headings > 0 then
    row.headings = headings
  end
  if #links_out > 0 then
    row.links_out = links_out
  end
  if #tasks > 0 then
    row.tasks = tasks
  end
  return row
end

---Convert a note file + stat → CacheNote row.
---@param abs_path string
---@param _vault_root string
---@param opts { preserve_properties: boolean? }|nil
---@return table? row
function M.build(abs_path, _vault_root, opts)
  local stat = vim.uv.fs_stat(abs_path)
  if not stat or stat.type ~= "file" then
    return nil
  end

  -- Read file once; reuse lines for both Note parser and link/task extractors.
  local lines = fs.read_lines(abs_path)
  if not lines then
    return nil
  end

  return M.build_from_lines(abs_path, lines, stat, opts)
end

return M
