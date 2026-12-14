local vim_uri = require("obsidian.compat").uri
local obsidian = require "obsidian"
local Note = obsidian.Note
local Path = obsidian.Path
local api = obsidian.api
local rename = require "obsidian.note.rename"

local function apply_reference_edit(edit, meta, kind, name, dispatchers, matched_lines, paths)
  if not edit then
    return
  end

  if Obsidian.opts.link.auto_update ~= true then
    local prompt = ("Update %d reference(s) across %d file(s) for renamed %s '%s'?"):format(
      meta.count,
      vim.tbl_count(meta.path_lookup),
      kind,
      name
    )
    local choice = api.confirm(prompt)
    if choice ~= "Yes" then
      return
    end
  end

  if matched_lines then
    local guard = require "obsidian.util.rename_file"
    local state = guard.capture(meta.old_path, meta.new_path)
    state.references_only = true
    state.reference_paths = paths
    local err = guard.prepare(state, meta, matched_lines) or guard.validate(state)
    if err then
      return obsidian.log.err(err)
    end
  end

  dispatchers.server_request("workspace/applyEdit", {
    label = "Update renamed note references",
    edit = edit,
  })
end

-- All renames in the same vault share one before/after path namespace.
-- Otherwise an earlier edit can invalidate the coordinates of a later one.
local function collect(groups, file)
  local old = Path.new(vim_uri.to_fname(file.oldUri))
  local new = Path.new(vim_uri.to_fname(file.newUri))
  local root = tostring(api.resolve_workspace_dir(new))
  local group = groups[root] or { paths = {}, stems = false }
  local function add(from, to)
    group.paths[#group.paths + 1] = { old_path = tostring(from), new_path = tostring(to) }
  end
  if new:is_dir() then
    for path in api.dir(new) do
      add(old / Path.new(path):relative_to(new), path)
    end
    group.kind, group.name = "folder", new.name or tostring(new)
  else
    if require("obsidian.filetypes").kind(tostring(old)) ~= "note" or old.suffix ~= new.suffix then
      return
    end
    add(old, new)
    group.stems = true
    group.kind, group.name = "note", new.stem
  end
  group.count = (group.count or 0) + 1
  groups[root] = group
end

local function update(root, group, dispatchers)
  if #group.paths == 0 then
    return
  end
  if group.count > 1 then
    group.kind, group.name =
      "files", table.concat(
        vim.tbl_map(function(pair)
          return vim.fs.basename(pair.new_path)
        end, group.paths),
        ", "
      )
  end
  local function ready(edit, meta, matched_lines, err)
    if err then
      return obsidian.log.err(err)
    end
    apply_reference_edit(edit, meta, group.kind, group.name, dispatchers, matched_lines, group.paths)
  end
  local opts = { include_file_rename = false, include_stem_refs = group.stems, dir = root }
  if group.kind == "note" then
    local pair = group.paths[1]
    local ok, note = pcall(Note.from_file, pair.new_path)
    if not ok or not note then
      return
    end
    opts.old_path, opts.new_path = pair.old_path, pair.new_path
    note:build_rename_edit(group.name, opts, ready)
  else
    rename.build_edit_for_paths(group.paths, opts, ready)
  end
end

---@param params lsp.RenameFilesParams
---@param dispatchers table
return function(params, dispatchers)
  local groups = {}
  for _, file in ipairs(params and params.files or {}) do
    collect(groups, file)
  end
  for root, group in pairs(groups) do
    update(root, group, dispatchers)
  end
end
