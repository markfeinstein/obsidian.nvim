local api = vim.api
local filetypes = require "obsidian.filetypes"
local fs = require "obsidian.fs"
local fs_util = require "obsidian.util.fs"
local Path = require "obsidian.path"
local uri = require("obsidian.compat").uri

local M = {}

---@alias obsidian.rename.MatchedLines table<string, table<integer, string>>

---@class obsidian.rename.FileState
---@field root string
---@field old_path string
---@field new_path string
---@field revision table?
---@field buf integer?
---@field tick integer?
---@field references_only boolean?
---@field files table<string, {buf: integer, tick: integer, revision: table, lines: string[]}>

local function loaded(path)
  local buf = vim.fn.bufnr(path)
  if buf > 0 and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == path then
    return buf
  end
end

function M.destination_exists(path)
  return vim.uv.fs_lstat(path) ~= nil or loaded(path) ~= nil
end

local function revision(path)
  local stat = vim.uv.fs_lstat(path)
  if stat and stat.type == "file" then
    return { stat.dev, stat.ino, stat.size, stat.mtime, stat.ctime }
  end
end

local function matches(buf, path, tick)
  return api.nvim_buf_is_loaded(buf)
    and api.nvim_buf_get_name(buf) == path
    and (not tick or api.nvim_buf_get_changedtick(buf) == tick)
end

-- Ripgrep cannot see newly added links. Check unlisted buffers too, including
-- pending Bases edits; never save them to make a disk search current.
local function dirty_reference(root, old_path)
  local name = Path.new(old_path)
  local term = (name.suffix == ".md" and name.stem or name.name):lower()
  for _, buf in ipairs(api.nvim_list_bufs()) do
    local path = api.nvim_buf_get_name(buf)
    if
      api.nvim_buf_is_loaded(buf)
      and vim.bo[buf].modified
      and filetypes.kind(path) == "note"
      and fs_util.is_subpath(path, root)
    then
      for _, line in ipairs(api.nvim_buf_get_lines(buf, 0, -1, false)) do
        for _, ref in ipairs(require("obsidian.parse.refs").extract(line)) do
          if ref.kind == "wiki" or ref.kind == "markdown" then
            local target = vim.fs.basename(uri.decode(ref.target)):lower()
            if target == term or target == name.name:lower() then
              return path
            end
          end
        end
      end
    end
  end
end

-- Capture the source before starting the asynchronous search. A buffer number
-- is not evidence of identity by itself: :file and :edit can repurpose it.
---@return obsidian.rename.FileState
function M.capture(old_path, new_path, bufnr)
  local buf = bufnr or loaded(old_path)
  if buf == 0 then
    buf = api.nvim_get_current_buf()
  end
  return {
    root = tostring(require("obsidian.api").resolve_workspace_dir(old_path)),
    old_path = old_path,
    new_path = new_path,
    revision = revision(old_path),
    files = {},
    buf = buf,
    tick = buf and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_changedtick(buf) or nil,
  }
end

---@param state obsidian.rename.FileState
function M.check_source(state)
  if state.references_only then
    return
  end
  local old, new, buf = state.old_path, state.new_path, state.buf
  if
    not state.revision
    or not vim.deep_equal(state.revision, revision(old))
    or not fs_util.is_real_subpath(old, state.root)
  then
    return "Missing, changed or unsafe rename source: " .. old
  elseif M.destination_exists(new) or not fs_util.is_real_subpath(new, state.root, { allow_missing = true }) then
    return "Existing or unsafe rename destination: " .. new
  elseif buf and (not state.tick or not matches(buf, old, state.tick) or vim.bo[buf].modified) then
    return "Save or reload the original buffer before renaming: " .. old
  elseif filetypes.is_attachment(old) and loaded(old) then
    -- Neovim's RenameFile uses :saveas! on loaded files, including binaries.
    return "Close the attachment buffer before renaming: " .. old
  end
end

local function buffer_bytes(buf, lines)
  local bo = vim.bo[buf]
  local eol = bo.fileformat == "dos" and "\r\n" or "\n"
  return (bo.bomb and "\239\187\191" or "") .. table.concat(lines, eol) .. (bo.endofline and eol or "")
end

local function snapshot(path, root, matched_lines)
  if not fs_util.is_real_subpath(path, root) or not revision(path) then
    return nil, "Missing or unsafe file: " .. path
  end
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  local bo = vim.bo[buf]
  if not matches(buf, path) or bo.modified or bo.readonly or not bo.modifiable or bo.buftype ~= "" then
    return nil, "Save or reload this file before renaming: " .. path
  end
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local bytes = fs.read_file(path)
  if buffer_bytes(buf, lines) ~= bytes and not (bytes == "" and #lines == 1 and lines[1] == "") then
    return nil, "Buffer differs from disk: " .. path
  end
  for row, text in pairs(matched_lines or {}) do
    if lines[row] ~= text then
      return nil, "Reference changed during rename: " .. path
    end
  end
  return { buf = buf, tick = api.nvim_buf_get_changedtick(buf), revision = revision(path), lines = lines }
end

-- Preload and check *all* participants before applying any document change.
-- The source may not already be open when renaming a link through the LSP.
---@param state obsidian.rename.FileState
---@param matched_lines obsidian.rename.MatchedLines
function M.prepare(state, meta, matched_lines)
  local err = M.check_source(state)
  if err then
    return err
  end
  local paths = vim.tbl_keys(meta.path_lookup)
  if
    not state.references_only
    and not filetypes.is_attachment(state.old_path)
    and not meta.path_lookup[state.old_path]
  then
    paths[#paths + 1] = state.old_path
  end
  for _, path in ipairs(paths) do
    local file, failure = snapshot(path, state.root, matched_lines and matched_lines[path])
    if not file then
      return failure
    end
    state.files[path] = file
  end
end

---@param state obsidian.rename.FileState
function M.validate(state)
  local err = M.check_source(state)
  if err then
    return err
  end
  for path, file in pairs(state.files) do
    if
      not matches(file.buf, path, file.tick)
      or vim.bo[file.buf].modified
      or not vim.deep_equal(file.revision, revision(path))
    then
      return "File changed during rename: " .. path
    end
  end
  local dirty = dirty_reference(state.root, state.old_path)
  if dirty then
    return "Save modified references before renaming: " .. dirty
  end
end

-- The in-process LSP schedules delivery. Recheck at that boundary as well as
-- for direct callers. Neovim runs :saveas! for the source; its ID edit is
-- already in the WorkspaceEdit, so do not regenerate the rest of its YAML.
---@param state obsidian.rename.FileState
---@param apply fun()
function M.run(state, apply)
  local err = M.validate(state)
  if err then
    return err
  end
  local source = not state.references_only and state.files[state.old_path]
  local buf = source and source.buf
  local fixendofline = buf and vim.bo[buf].fixendofline
  if buf then
    vim.b[buf].obsidian_rename_destination = state.new_path
    vim.bo[buf].fixendofline = false
  end
  local ok, failure = pcall(apply)
  if buf and api.nvim_buf_is_valid(buf) then
    vim.b[buf].obsidian_rename_destination = nil
    vim.bo[buf].fixendofline = fixendofline
  end
  if not ok then
    error(failure, 0)
  end
end

-- Only direct (non-LSP) renames persist reference changes. Do not write a
-- buffer that an autocmd changed, even if it still has the expected name.
local function apply_edit(state, edit, encoding)
  for _, change in ipairs(edit.documentChanges) do
    if change.textDocument then
      local path = uri.to_fname(change.textDocument.uri)
      local lines = state.files[path].lines
      for _, replacement in ipairs(change.edits) do
        local start, finish = replacement.range.start, replacement.range["end"]
        local row = start.line + 1
        local line = lines[row]
        lines[row] = line:sub(1, start.character) .. replacement.newText .. line:sub(finish.character + 1)
        if encoding and encoding ~= "utf-8" then
          start.character = vim.str_utfindex(line, encoding, start.character)
          finish.character = vim.str_utfindex(line, encoding, finish.character)
        end
      end
    end
  end
  vim.lsp.util.apply_workspace_edit(edit, encoding or "utf-8")
  local old, new = state.old_path, state.new_path
  local source = not state.references_only and state.files[old]
  if
    not state.references_only
    and (vim.uv.fs_lstat(old) or not revision(new) or (source and not matches(source.buf, new)))
  then
    error("Rename did not complete: " .. new, 0)
  end
  if source then
    local expected = vim.split(table.concat(source.lines, "\n"), "\n", { plain = true })
    if
      vim.bo[source.buf].modified
      or not vim.deep_equal(api.nvim_buf_get_lines(source.buf, 0, -1, false), expected)
      or fs.read_file(new) ~= buffer_bytes(source.buf, expected)
    then
      error("Destination changed during rename: " .. new, 0)
    end
  end
  for path, file in pairs(state.files) do
    if state.references_only or path ~= old then
      if
        not matches(file.buf, path)
        or not vim.deep_equal(revision(path), file.revision)
        or not vim.deep_equal(api.nvim_buf_get_lines(file.buf, 0, -1, false), file.lines)
      then
        error("Not writing changed references: " .. path, 0)
      end
      api.nvim_buf_call(file.buf, function()
        vim.cmd "silent update"
      end)
    end
  end
end

---@param state obsidian.rename.FileState
function M.finish(state, edit, meta, opts, callback)
  if opts.apply == false then
    return M.run(state, function()
      callback(nil, edit, meta, state)
    end)
  end
  local ok, failure = pcall(M.run, state, function()
    apply_edit(state, edit, opts.offset_encoding)
  end)
  if not ok then
    return tostring(failure)
  end
  return failure
end

return M
