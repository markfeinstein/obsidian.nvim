local vim_uri = require("obsidian.compat").uri
local M = {}

local attachment = require "obsidian.attachment"
local log = require "obsidian.log"
local Path = require "obsidian.path"
local util = require "obsidian.util"
local uri = require "obsidian.uri"
local guard = require "obsidian.util.rename_file"

---@alias obsidian.RenameAttachmentOpts obsidian.attachment.RenameOpts
---@class obsidian.attachment.RenameOpts : obsidian.attachment.ResolveOpts
---@field apply? boolean Apply the workspace edit. Defaults to true.
---@field offset_encoding? "utf-8"|"utf-16"|"utf-32" LSP offset encoding. Defaults to utf-8.

---@alias obsidian.RenameAttachmentMeta obsidian.attachment.RenameMeta
---@class obsidian.attachment.RenameMeta
---@field count integer Number of updated references.
---@field path_lookup table<string, boolean> Files containing updated references.
---@field old_path string
---@field new_path string

---@param err string
---@param callback? fun(err: string?, edit: lsp.WorkspaceEdit?, meta: obsidian.attachment.RenameMeta?)
local function fail(err, callback)
  log.err(err)
  if callback then
    callback(err, nil, nil)
  end
end

---@param old_path obsidian.Path
---@param new_name string
---@return obsidian.Path?
---@return string? err
local function new_attachment_path(old_path, new_name)
  new_name = vim.trim(new_name)
  if
    not util.is_valid_filename(new_name)
    or util.contains_invalid_characters(new_name)
    or new_name:find "[/\\%c]"
    or vim.startswith(new_name, ".")
    or new_name == ""
  then
    return nil, "Invalid attachment name"
  end
  if not new_name:match "%.[^./]+$" then
    new_name = new_name .. assert(old_path.suffix, "attachment has no suffix")
  end
  if not attachment.is_attachment_path(new_name) then
    return nil, "Invalid attachment name"
  end
  return assert(old_path:parent()) / new_name
end

---@param target string
---@param new_basename string
---@param kind obsidian.parse.RefKind
---@return string
local function renamed_target(target, new_basename, kind)
  local decoded = vim_uri.decode(target) or target
  local prefix = decoded:match "^(.*[/\\])" or ""
  local result = prefix .. new_basename
  if kind == "markdown" or result:find "['\"]" then
    return uri.encode(result, { keep_path_sep = true })
  end
  return result
end

---@param ref obsidian.parse.Ref
---@param old_path obsidian.Path
---@param new_path obsidian.Path
---@return { start: integer, end_col: integer, new_text: string }[]
local function reference_edits(ref, old_path, new_path)
  local edits = {}
  local target = ref.target
  local old_basename = assert(old_path.name, "attachment has no basename")
  local new_basename = assert(new_path.name, "attachment has no basename")
  local target_start
  if ref.kind == "wiki" then
    local brackets = ref.raw:find("[[", 1, true)
    target_start = brackets and ref.range.start_col + brackets + 1 or nil
  elseif ref.kind == "markdown" then
    local close = ref.raw:find("](", 1, true)
    target_start = close and ref.range.start_col + close + 1 or nil
  end

  if target_start then
    edits[#edits + 1] = {
      start = target_start,
      end_col = target_start + #target,
      new_text = renamed_target(target, new_basename, ref.kind),
    }
  end

  if
    ref.kind == "markdown"
    and not new_basename:find "['\"]"
    and (ref.label == old_basename or ref.label == old_path.stem)
  then
    local open = ref.raw:find("[", 1, true)
    if open then
      local label_start = ref.range.start_col + open
      edits[#edits + 1] = {
        start = label_start,
        end_col = label_start + #ref.label,
        new_text = ref.label == old_path.stem and new_path.stem or new_basename,
      }
    end
  end

  return edits
end

---@param old_path obsidian.Path
---@param new_path obsidian.Path
---@param callback fun(edit: lsp.WorkspaceEdit?, meta: obsidian.attachment.RenameMeta?, lines: obsidian.rename.MatchedLines?, err: string?)
local function build_edit(old_path, new_path, callback)
  local old_basename = assert(old_path.name, "attachment has no basename")
  attachment._find_async(old_basename, { filename = tostring(old_path) }, function(attachments)
    local terms = {
      old_basename,
      uri.encode(old_basename),
      uri.encode(old_basename, { keep_path_sep = true }),
    }
    vim.list.unique(terms)

    local matches = {}
    require("obsidian.search").search_async(
      require("obsidian.api").resolve_workspace_dir(tostring(old_path)),
      terms,
      { fixed_strings = true, ignore_case = true },
      function(match)
        matches[#matches + 1] = match
      end,
      function(code)
        vim.schedule(function()
          if code ~= 0 and code ~= 1 then
            return callback(nil, nil, nil, "Attachment reference search failed")
          end
          local refs = require "obsidian.parse.refs"
          local files = {}
          local file_order = {}
          local processed_lines, documents = {}, {}
          local matched_lines = {}
          local count = 0

          for _, match in ipairs(matches) do
            local match_path = tostring(Path.new(match.path.text):resolve())
            local line = match.line_number - 1
            local line_key = match_path .. ":" .. line
            if not processed_lines[line_key] then
              processed_lines[line_key] = true
              local document = documents[match_path]
              if not document then
                local lines = require("obsidian.fs").read_lines(match_path)
                if not lines then
                  return callback(nil, nil, nil, "Cannot read references: " .. match_path)
                end
                document = require("obsidian.parse.document").parse(lines)
                documents[match_path] = document
              end
              for _, ref in
                ipairs(refs.extract(util.rstrip_whitespace(match.lines.text), { row = line, lexical = true }))
              do
                if (ref.kind == "wiki" or ref.kind == "markdown") and refs.eligible(document, ref) then
                  local resolved = attachment._resolve_reference(ref.target, { filename = match_path }, attachments)
                  if resolved and vim.fs.normalize(resolved) == vim.fs.normalize(tostring(old_path)) then
                    if not files[match_path] then
                      files[match_path] = {}
                      file_order[#file_order + 1] = match_path
                    end
                    matched_lines[match_path] = matched_lines[match_path] or {}
                    matched_lines[match_path][line + 1] = match.lines.text:gsub("\r?\n$", "")
                    for _, edit in ipairs(reference_edits(ref, old_path, new_path)) do
                      files[match_path][#files[match_path] + 1] = {
                        range = {
                          start = { line = line, character = edit.start },
                          ["end"] = { line = line, character = edit.end_col },
                        },
                        newText = edit.new_text,
                      }
                      count = count + 1
                    end
                  end
                end
              end
            end
          end

          local document_changes = {}
          local path_lookup = {}
          for _, path in ipairs(file_order) do
            table.sort(files[path], function(a, b)
              if a.range.start.line == b.range.start.line then
                return a.range.start.character > b.range.start.character
              end
              return a.range.start.line > b.range.start.line
            end)
            document_changes[#document_changes + 1] = {
              textDocument = {
                uri = vim_uri.from_fname(path),
                version = vim.NIL,
              },
              edits = files[path],
            }
            path_lookup[path] = true
          end

          document_changes[#document_changes + 1] = {
            kind = "rename",
            oldUri = vim_uri.from_fname(tostring(old_path)),
            newUri = vim_uri.from_fname(tostring(new_path)),
            options = {},
          }

          callback({ documentChanges = document_changes }, {
            count = count,
            path_lookup = path_lookup,
            old_path = tostring(old_path),
            new_path = tostring(new_path),
          }, matched_lines)
        end)
      end
    )
  end)
end

--- Rename an attachment and update references that resolve to it.
---@param src string Attachment reference or path.
---@param new_name string New basename. The old extension is retained when omitted.
---@param opts obsidian.attachment.RenameOpts|?
---@param callback? fun(err: string?, edit: lsp.WorkspaceEdit?, meta: obsidian.attachment.RenameMeta?)
function M.rename(src, new_name, opts, callback)
  if type(opts) == "function" then
    callback = opts
    opts = {}
  end
  opts = opts or {}
  if opts.apply == false and not callback then
    return fail("callback is required when rename opts.apply is false", nil)
  end

  if not opts.filename then
    local buf = opts.bufnr and opts.bufnr ~= 0 and opts.bufnr or vim.api.nvim_get_current_buf()
    opts = vim.tbl_extend("force", opts, { bufnr = buf, filename = vim.api.nvim_buf_get_name(buf) })
  end
  attachment._resolve_async(src, opts, function(path, resolve_err)
    if not path then
      return fail(resolve_err or "Failed to resolve attachment", callback)
    end

    local old_path = Path.new(path)
    local new_path, name_err = new_attachment_path(old_path, new_name)
    if not new_path then
      return fail(name_err or "Invalid attachment name", callback)
    end
    if tostring(old_path) == tostring(new_path) then
      return fail("Identical attachment name", callback)
    elseif guard.destination_exists(tostring(new_path)) then
      return fail("Attachment with same name exists", callback)
    end

    local state = guard.capture(tostring(old_path), tostring(new_path))
    local source_err = guard.check_source(state)
    if source_err then
      return fail(source_err, callback)
    end
    build_edit(old_path, new_path, function(edit, meta, matched_lines, search_err)
      if not edit or not meta or not matched_lines then
        return fail(search_err or "Cannot prepare attachment rename", callback)
      end
      local failure = guard.prepare(state, meta, matched_lines) or guard.finish(state, edit, meta, opts, callback)
      if failure then
        return fail(failure, callback)
      end
      if opts.apply == false then
        return
      end
      if callback then
        callback(nil, edit, meta)
      end
      log.info(
        "renamed attachment and "
          .. meta.count
          .. " reference(s) across "
          .. vim.tbl_count(meta.path_lookup)
          .. " file(s)"
      )
    end)
  end)
end

return M
