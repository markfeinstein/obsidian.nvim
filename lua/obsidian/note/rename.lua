local vim_uri = require("obsidian.compat").uri
local M = {}

local Path = require "obsidian.path"
local api = require "obsidian.api"
local log = require "obsidian.log"
local filetypes = require "obsidian.filetypes"
local fs_util = require "obsidian.util.fs"
local links = require "obsidian.note.rename_links"
local guard = require "obsidian.util.rename_file"
local util = require "obsidian.util.rename"

local function paths(note, new_name, opts)
  local old = tostring(opts.old_path or note.path)
  local suffix = Path.new(old).suffix or ""
  local name = vim.trim(new_name)
  if suffix ~= "" and vim.endswith(name, suffix) then
    name = name:sub(1, -#suffix - 1)
  end
  local new = tostring(opts.new_path or vim.fs.joinpath(vim.fs.dirname(old), name .. suffix))
  return old, new, name
end

local function supported(old, new)
  return filetypes.kind(old) == "note" and Path.new(old).suffix == Path.new(new).suffix
end

local function in_vault(path, root)
  return vim.fs.normalize(path) == path
    and fs_util.is_subpath(path, root)
    and fs_util.is_real_subpath(path, root, { allow_missing = true })
end

---@param err string
---@param callback? fun(err: string|nil, edit: lsp.WorkspaceEdit|nil, meta: obsidian.note.RenameMeta|nil)
---@return nil
local function fail(err, callback)
  log.err(err)
  if callback then
    callback(err, nil, nil)
    return nil
  end
  error(err, 3)
end

---@param note obsidian.Note
---@param new_name string
---@param opts? obsidian.note.RenameOpts
---@return boolean
---@return string?
M.validate = function(note, new_name, opts)
  opts = opts or {}
  local old_path, new_path, name = paths(note, new_name, opts)
  local valid, reason = require("obsidian.note").is_valid_filename(name)
  if not valid then
    return false, ("Invalid filename %q: %s"):format(name, reason)
  end
  if not supported(old_path, new_path) or filetypes.kind(name:lower()) or Path.new(new_path).stem ~= name then
    return false, "Rename must preserve the original note extension"
  end
  if
    name == ""
    or name:find "[/\\%c]"
    or vim.startswith(name, ".")
    or require("obsidian.util").contains_invalid_characters(name)
  then
    return false, "Unsafe note name: " .. name
  end
  if opts.include_file_rename ~= false and old_path ~= tostring(note.path) then
    return false, "Rename source does not match note"
  end
  local root = tostring(api.resolve_workspace_dir(old_path))
  if not in_vault(old_path, root) or not in_vault(new_path, root) then
    return false, "Unsafe rename path outside the workspace"
  end
  if opts.check_unique ~= false and new_path ~= old_path and guard.destination_exists(new_path) then
    return false, "Note with same name exists"
  end

  return true, nil
end

---@param path_pairs { old_path: string, new_path: string }[]
---@param opts? { include_file_rename: boolean|?, include_stem_refs: boolean|?, dir: string|obsidian.Path|? }
---@param callback fun(edit: lsp.WorkspaceEdit|nil, meta: obsidian.note.RenameMeta, lines: obsidian.rename.MatchedLines, err: string?)
M.build_edit_for_paths = function(path_pairs, opts, callback)
  opts = opts or {}

  local include_file_rename = opts.include_file_rename ~= false
  local include_stem_refs = opts.include_stem_refs ~= false
  local first = path_pairs[1]
  local meta = {
    count = 0,
    path_lookup = {},
    buf_list = {},
    old_path = first and first.old_path or "",
    new_path = first and first.new_path or "",
  }
  if not first then
    return callback(nil, meta, {})
  end
  local root = tostring(api.resolve_workspace_dir(first.new_path))
  local dir = tostring(opts.dir or root)
  if not in_vault(dir, root) or vim.fn.isdirectory(dir) ~= 1 then
    return callback(nil, meta, {}, "Invalid rename search directory")
  end
  for _, pair in ipairs(path_pairs) do
    if
      not supported(pair.old_path, pair.new_path)
      or not in_vault(pair.old_path, root)
      or not in_vault(pair.new_path, root)
    then
      return callback(nil, meta, {}, "Unsupported note rename")
    end
  end

  links.find_async(path_pairs, dir, include_stem_refs, function(matches, err)
    if not matches then
      return callback(nil, meta, {}, err)
    end
    local file_edits, matched_lines = {}, {}
    -- Each file's links are in source order. Apply from the end to preserve
    -- byte offsets when several replacements share a line.
    for i = #matches, 1, -1 do
      local match = matches[i]
      local path = match.path
      if not matched_lines[path] then
        matched_lines[path] = {}
        meta.buf_list[#meta.buf_list + 1] = vim.fn.bufadd(path)
        meta.path_lookup[path] = true
      end
      matched_lines[path][match.line] = match.text
      util.add_edit(file_edits, path, match.line - 1, match.col, match.col + match.length, match.replacement)
    end
    meta.count = #matches
    local workspace_edit = util.to_workspace_edit(file_edits)
    local documentChanges = workspace_edit and workspace_edit.documentChanges or {}

    if include_file_rename then
      for _, pair in ipairs(path_pairs) do
        if pair.old_path ~= pair.new_path then
          documentChanges[#documentChanges + 1] = {
            kind = "rename",
            oldUri = vim_uri.from_fname(pair.old_path),
            newUri = vim_uri.from_fname(pair.new_path),
            options = {},
          }
        end
      end
    end

    local edit = #documentChanges > 0 and { documentChanges = documentChanges } or nil
    callback(edit, meta, matched_lines)
  end)
end

---@param note obsidian.Note
---@param new_name string
---@param opts? obsidian.note.RenameOpts
---@param callback fun(edit: lsp.WorkspaceEdit|nil, meta: obsidian.note.RenameMeta, lines: obsidian.rename.MatchedLines, err: string?)
M.build_edit = function(note, new_name, opts, callback)
  opts = opts or {}
  local old_path, new_path = paths(note, new_name, opts)

  M.build_edit_for_paths({
    {
      old_path = old_path,
      new_path = new_path,
    },
  }, {
    include_file_rename = opts.include_file_rename,
    include_stem_refs = opts.include_stem_refs,
    dir = opts.dir,
  }, callback)
end

-- Build the ID patch from the current document, not the Note captured before
-- search. Apply it once, with the references, before Neovim's :saveas.
local function add_id_edit(state, edit, new_name, matched_lines)
  if filetypes.extension(state.old_path) == "base" then
    return
  end
  local buf = state.files[state.old_path].buf
  local current = require("obsidian.note").from_buffer(buf)
  local doc = current:parsed_document()
  current.path = Path.new(state.new_path)
  current.id = new_name
  if not current:should_save_frontmatter() then
    return
  end

  local row, first, last, text = 0, 0, 0, nil
  if not doc.frontmatter then
    local lines = current:frontmatter_lines {}
    if #lines == 0 then
      return
    end
    text = table.concat(lines, "\n") .. "\n"
  else
    local unsafe = "Cannot safely update frontmatter ID: " .. state.old_path
    local body = doc.frontmatter.body_range
    if not doc:replaceable_frontmatter_range() or not body then
      return unsafe
    end
    local yaml = require "obsidian.yaml"
    local lines = vim.list_slice(doc.lines, body.start_row + 1, body.end_row)
    local ok, props, _, elements = pcall(yaml.loads, lines, { base_row = body.start_row })
    if not ok or (props and (type(props) ~= "table" or vim.islist(props))) then
      return unsafe
    end
    local frontmatter = Obsidian.opts.frontmatter.func
    local configured = frontmatter and frontmatter(current)
    if not configured or configured.id == nil then
      return
    end
    text = yaml.dumps(configured.id)
    if text:find("\n", 1, true) then
      return unsafe
    end
    if props and props.id ~= nil then
      local range
      for _, element in ipairs(elements) do
        if #element.path == 1 and element.path[1] == "id" then
          if range then
            return unsafe
          end
          range = element.range
        end
      end
      if not range or range.start_row ~= range.end_row then
        return unsafe
      end
      row, first, last = range.start_row, range.start_col, range.end_col
      if matched_lines[state.old_path] and matched_lines[state.old_path][row + 1] then
        return unsafe
      end
      if first == last then
        text = " " .. text
      end
      local i = row - body.start_row + 1
      lines[i] = lines[i]:sub(1, first) .. text .. lines[i]:sub(last + 1)
    else
      row = body.start_row
      table.insert(lines, 1, "id: " .. text)
      text = lines[1] .. "\n"
    end
    local parsed, updated = pcall(yaml.loads, lines)
    props = props or {}
    props.id = configured.id
    if not parsed or not vim.deep_equal(updated, props) then
      return unsafe
    end
  end

  local change = {
    textDocument = { uri = vim_uri.from_fname(state.old_path), version = vim.NIL },
    edits = { { range = util.range(row, first, last), newText = text } },
  }
  table.insert(edit.documentChanges, #edit.documentChanges, change)
end

---@param note obsidian.Note
---@param new_name string
---@param opts? obsidian.note.RenameOpts
---@param callback? fun(err: string|nil, edit: lsp.WorkspaceEdit|nil, meta: obsidian.note.RenameMeta|nil)
M.rename = function(note, new_name, opts, callback)
  if type(opts) == "function" then
    callback = opts
    opts = {}
  end
  opts = opts or {}
  if opts.apply == false and callback == nil then
    return fail("callback is required when rename opts.apply is false", nil)
  end

  local old_path, new_path, stem = paths(note, new_name, opts)
  if new_path == old_path then
    log.info "Identical name"
    if callback then
      callback(nil, nil, nil)
    end
    return
  end

  local ok, err = M.validate(note, new_name, opts)
  if not ok then
    ---@cast err string
    if err == "Note with same name exists" then
      log.info(err)
      if callback then
        callback(err, nil, nil)
        return
      end
      error(err, 2)
    end
    return fail(err, callback)
  end

  local state = guard.capture(old_path, new_path, note.bufnr)
  state.references_only = opts.include_file_rename == false
  if opts.apply ~= false then
    local source_err = guard.check_source(state)
    if source_err then
      return fail(source_err, callback)
    end
  end
  M.build_edit(note, new_name, opts, function(edit, meta, matched_lines, build_err)
    if build_err then
      return fail(build_err, callback)
    end
    if not edit then
      if callback then
        callback(nil, edit, meta)
      end
      return
    end
    local failure = guard.prepare(state, meta, matched_lines)
    if not failure and not state.references_only and opts.update_buffers ~= false then
      local prepared, patch_err = pcall(add_id_edit, state, edit, stem, matched_lines)
      if not prepared then
        return fail(tostring(patch_err), callback)
      end
      failure = patch_err
    end
    failure = failure or guard.finish(state, edit, meta, opts, callback)
    if failure then
      return fail(failure, callback)
    end
    if opts.apply ~= false then
      if not state.references_only and opts.update_buffers ~= false then
        note.id = stem
        note.path = Path.new(new_path)
        note.bufnr = state.files[old_path].buf
        require("obsidian.cache").notes.rename(old_path, new_path)
      end
      log.info("renamed " .. meta.count .. " reference(s) across " .. vim.tbl_count(meta.path_lookup) .. " file(s)")
      if callback then
        callback(nil, edit, meta)
      end
    end
  end)
end

return M
