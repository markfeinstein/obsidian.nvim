local BufferDocument = require "obsidian.document"
local Definition = require "obsidian.bases.definition"
local Document = require "obsidian.parse.document"
local embeds = require "obsidian.parse.embeds"
local Range = require "obsidian.range"
local resolver = require "obsidian.bases.resolver"
local vault_scope = require "obsidian.bases.scope"

local M = {}
local fence_namespace = vim.api.nvim_create_namespace "obsidian-bases-fences"
local link_namespace = vim.api.nvim_create_namespace "obsidian-bases-links"

local function is_base_target(target)
  local path = embeds.target_parts(target)
  return path:lower():match "%.base$" ~= nil
end

local function active_match(document, row, match)
  return not document:intersects(Range.new(row, match.col, row, match.end_col), Document.BODY_EXCLUSIONS)
end

local function linked_spec(target, source_path)
  local scope, scope_err = vault_scope.capture(source_path)
  if not scope then
    return nil, scope_err
  elseif not vault_scope.contains(scope, source_path, { allow_missing = true }) then
    return nil, "Base source context is outside the vault: " .. source_path
  end
  local raw_path, view = embeds.target_parts(target)
  local path, path_err = resolver.resolve_path(raw_path, source_path, scope)
  if not path then
    return nil, path_err
  end
  local spec = {
    path = path,
    view = view,
    context_path = source_path,
    scope = vault_scope.copy(scope),
    load = function(selection)
      return resolver.load(path, selection or view, scope)
    end,
  }
  return spec, nil
end

local function fence_info(line)
  local marker, info = line:match "^%s*(```+)%s*([^%s`]*)%s*$"
  if not marker then
    marker, info = line:match "^%s*(~~~+)%s*([^%s~]*)%s*$"
  end
  if marker and info and info:lower() == "base" then
    return marker
  end
end

local function fenced_region_spec(buf, region, source_path, previous)
  local scope, scope_err = vault_scope.capture(source_path)
  if not scope then
    return nil, scope_err
  elseif not vault_scope.contains(scope, source_path, { allow_missing = true }) then
    return nil, "Base source context is outside the vault: " .. source_path
  end
  if previous and previous.context_path == source_path and vim.deep_equal(previous.scope, scope) then
    return previous
  end

  -- Track the opening marker, not the editable YAML or a line number. Right
  -- gravity follows insertions above; deleting the marker invalidates the
  -- range even if a different block takes its place. Undo restores it.
  local opener = region.opener_range
  local mark = vim.api.nvim_buf_set_extmark(buf, fence_namespace, opener.start_row, opener.start_col, {
    end_col = opener.end_col,
    right_gravity = true,
    end_right_gravity = false,
    invalidate = true,
  })
  local function opener_row()
    if mark and vim.api.nvim_buf_is_loaded(buf) then
      local pos = vim.api.nvim_buf_get_extmark_by_id(buf, fence_namespace, mark, { details = true })
      if pos[3] and not pos[3].invalid then
        return pos[1]
      end
    end
  end
  local unload
  local function dispose()
    if mark and vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_del_extmark(buf, fence_namespace, mark)
      vim.api.nvim_del_autocmd(unload)
    end
    mark = nil
  end
  -- Extmarks can survive :bunload and attach to unrelated text on reload.
  unload = vim.api.nvim_create_autocmd("BufUnload", { buffer = buf, callback = dispose })
  local identity = table.concat({ source_path, "inline-base", mark }, ":")
  local spec = {
    path = identity,
    view = nil,
    context_path = source_path,
    scope = vault_scope.copy(scope),
    inline = true,
    opener_row = opener_row,
    dispose = dispose,
    load = function(selection)
      if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
        return nil, "invalid Base definition: embedding buffer is no longer available"
      end
      local current = BufferDocument.get(buf)
      local row = opener_row()
      local current_region
      for _, candidate in ipairs(current.regions) do
        if candidate.kind == "fenced_code" and candidate.range.start_row == row then
          current_region = candidate
          break
        end
      end
      if not current_region or not fence_info(current.lines[row + 1] or "") then
        return nil, "invalid Base definition: fenced base block was moved or removed"
      end
      local current_close = current_region.closer_range and current_region.closer_range.start_row
        or current_region.range.end_row
      local lines = {}
      for source_row = row + 1, current_close - 1 do
        lines[#lines + 1] = current.lines[source_row + 1]
      end
      return Definition.parse(lines, {
        identity = identity,
        revision = vim.api.nvim_buf_get_changedtick(buf),
        view = selection,
      })
    end,
  }
  return spec, nil
end

local function fenced_spec(buf, document, row, source_path)
  for _, region in ipairs(document.regions) do
    if region.kind == "fenced_code" and region.range.start_row <= row and row < region.range.end_row then
      local opener = document.lines[region.range.start_row + 1] or ""
      if not fence_info(opener) then
        return nil
      end
      return fenced_region_spec(buf, region, source_path)
    end
  end
end

---@param buf integer|nil
---@return table|nil
---@return string|nil
function M.at_cursor(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local row, col = cursor[1] - 1, cursor[2]
  local source_path = vim.api.nvim_buf_get_name(buf)
  if source_path == "" then
    return nil, "embedded Bases require a named containing note"
  end
  source_path = vim.fs.normalize(source_path)
  local document = BufferDocument.get(buf)
  local line = document.lines[row + 1] or ""
  for _, match in ipairs(embeds.find(line)) do
    if
      match.col <= col
      and col < match.end_col
      and is_base_target(match.target)
      and active_match(document, row, match)
    then
      return linked_spec(match.target, source_path)
    end
  end
  return fenced_spec(buf, document, row, source_path)
end

-- Only inline discovery owns these marks. Match both boundaries so that
-- inserting a second link beside the first cannot inherit its display state.
local function linked_ranges(buf)
  local ranges = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(buf, link_namespace, 0, -1, { details = true })) do
    local id, row, col, details = unpack(mark)
    if details.invalid or details.end_row ~= row then
      vim.api.nvim_buf_del_extmark(buf, link_namespace, id)
    else
      ranges[table.concat({ row, col, details.end_col }, ":")] = id
    end
  end
  return ranges
end

function M.clear_links(buf)
  vim.api.nvim_buf_clear_namespace(buf, link_namespace, 0, -1)
end

---@class obsidian.bases.EmbeddedDefinition
---@field key string
---@field anchor_row integer 0-indexed source row after which virtual lines render
---@field spec table|nil
---@field error string|nil
---@field kind "linked"|"fenced"
---@field range obsidian.Range

---Discover every eligible Base embed in a Markdown buffer. The caller owns
---each fenced spec and must dispose it once it is no longer retained.
---@param buf integer|nil
---@param previous table<string, obsidian.bases.InlineItem>?
---@return obsidian.bases.EmbeddedDefinition[]
function M.discover(buf, previous)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return {}
  end
  local source_path = vim.api.nvim_buf_get_name(buf)
  if source_path == "" then
    return {}
  end
  source_path = vim.fs.normalize(source_path)
  local document = BufferDocument.get(buf)
  local found = {}
  local ranges = previous and linked_ranges(buf)

  for line_num, line in ipairs(document.lines) do
    local row = line_num - 1
    for _, match in ipairs(embeds.find(line)) do
      if is_base_target(match.target) and active_match(document, row, match) then
        local spec, err = linked_spec(match.target, source_path)
        local position = table.concat({ row, match.col, match.end_col }, ":")
        local mark
        if ranges then
          mark = ranges[position]
            or vim.api.nvim_buf_set_extmark(buf, link_namespace, row, match.col, {
              end_col = match.end_col,
              right_gravity = true,
              end_right_gravity = false,
              invalidate = true,
            })
          ranges[position] = nil
        end
        found[#found + 1] = {
          key = table.concat({ "linked", mark or position, match.target }, ":"),
          anchor_row = row,
          spec = spec,
          error = err,
          kind = "linked",
          range = Range.new(row, match.col, row, match.end_col),
        }
      end
    end
  end

  for _, id in pairs(ranges or {}) do
    vim.api.nvim_buf_del_extmark(buf, link_namespace, id)
  end

  local fences = {}
  for _, item in pairs(previous or {}) do
    local row = item.spec and item.spec.opener_row and item.spec.opener_row()
    if row then
      fences[row] = item.spec
    end
  end
  for _, region in ipairs(document.regions) do
    if region.kind == "fenced_code" and fence_info(document.lines[region.range.start_row + 1] or "") then
      local spec, err = fenced_region_spec(buf, region, source_path, fences[region.range.start_row])
      local anchor = region.closer_range and region.closer_range.start_row
        or math.max(region.range.start_row, region.range.end_row - 1)
      found[#found + 1] = {
        key = spec and spec.path or ("fenced:" .. region.range.start_row),
        anchor_row = anchor,
        spec = spec,
        error = err,
        kind = "fenced",
        range = region.range,
      }
    end
  end

  table.sort(found, function(left, right)
    if left.anchor_row == right.anchor_row then
      return left.key < right.key
    end
    return left.anchor_row < right.anchor_row
  end)
  return found
end

M.is_base_target = is_base_target
M.linked_spec = linked_spec

return M
