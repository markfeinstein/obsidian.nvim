local vim_uri = require("obsidian.compat").uri
local fs_util = require "obsidian.util.fs"
local attachment = require "obsidian.attachment"
local filetypes = require "obsidian.filetypes"
local link = require "obsidian.link"
local api = require "obsidian.api"
local picker_util = require "obsidian.picker.util"

local M = {}
---@type table<string, { generation: integer, results: obsidian.cache.UnresolvedTarget[] }>
local unresolved_indexes = {}

---Invalidate derived unresolved-target indexes.
M.invalidate_unresolved_targets = function()
  unresolved_indexes = {}
end

---@param path string|obsidian.Path
---@return string
local function canonical_path(path)
  local normalized = vim.fs.normalize(tostring(path))
  return vim.uv.fs_realpath(normalized) or normalized
end

---@param path string|obsidian.Path
---@param dir string|obsidian.Path
---@return boolean
local function is_subpath(path, dir)
  return fs_util.is_subpath(tostring(path), tostring(dir))
    or fs_util.is_subpath(canonical_path(path), canonical_path(dir))
end

---@param entry obsidian.picker.Entry
---@return obsidian.picker.PreviewSpec
local function preview_picker_entry(entry)
  local cache = require "obsidian.cache"
  local data = entry.user_data or {}
  if not data.missing and entry.filename then
    return picker_util.preview_path(entry.filename)
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  if data.missing then
    local references = vim.deepcopy(data.references or {})
    table.sort(references, function(a, b)
      local a_path = cache.notes.rel_path(a.filename)
      local b_path = cache.notes.rel_path(b.filename)
      if a_path ~= b_path then
        return a_path < b_path
      elseif a.lnum ~= b.lnum then
        return a.lnum < b.lnum
      else
        return a.col < b.col
      end
    end)
    local lines = {}
    for i, reference in ipairs(references) do
      if i > 1 then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = ("%s:%d:%d"):format(cache.notes.rel_path(reference.filename), reference.lnum, reference.col)
      lines[#lines + 1] = ""
      lines[#lines + 1] = "```markdown"
      lines[#lines + 1] = reference.raw
      lines[#lines + 1] = "```"
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].filetype = "markdown"
  end

  return { buf = buf }
end

---@param target string?
---@return boolean
local function is_external_target(target)
  return target == nil or target == "" or target:match "^%a[%w+.-]*:" ~= nil
end

---@param target string
---@return string
local function normalize_link_target(target)
  target = vim_uri.decode(target):gsub("\\", "/")
  while vim.startswith(target, "./") do
    target = target:sub(3)
  end
  return (target:gsub("^/+", ""))
end

---@param path string
---@param lookup table<string, boolean>
local function add_lookup_path(path, lookup)
  local cache = require "obsidian.cache"
  local rel_path = cache.notes.rel_path(path)
  local is_note = filetypes.kind(path) == "note"
  local path_no_ext = is_note and path:gsub("%.[^./]+$", "") or path
  local rel_path_no_ext = is_note and rel_path:gsub("%.[^./]+$", "") or rel_path
  local basename = vim.fn.fnamemodify(path, ":t")
  for _, key in ipairs {
    path,
    path_no_ext,
    rel_path,
    rel_path_no_ext,
    basename,
    vim.fn.fnamemodify(path, ":t:r"),
  } do
    lookup[key:lower()] = true
  end
end

---@param target string
---@param lookup table<string, boolean>
---@param source_path string
---@return boolean
local function target_exists(target, lookup, source_path)
  local decoded = vim_uri.decode(target):gsub("\\", "/")
  local candidates
  if vim.startswith(decoded, "./") or vim.startswith(decoded, "../") then
    local absolute = vim.fs.normalize(vim.fs.joinpath(vim.fs.dirname(source_path), decoded))
    local absolute_no_ext = absolute:gsub("%.md$", "")
    candidates = { absolute, absolute_no_ext, absolute .. ".md" }
  else
    local normalized = normalize_link_target(target)
    local normalized_no_ext = normalized:gsub("%.md$", "")
    candidates = { normalized, normalized_no_ext, normalized .. ".md" }
  end

  for _, key in ipairs(candidates) do
    if lookup[key:lower()] then
      return true
    end
  end
  return false
end

---@param target string
---@param source_path string
---@param target_path string
---@param is_attachment boolean
---@return string
local function missing_entry_key(target, source_path, target_path, is_attachment)
  if is_attachment then
    return target_path:lower()
  end

  local decoded = vim_uri.decode(target):gsub("\\", "/")
  if vim.startswith(decoded, "./") or vim.startswith(decoded, "../") then
    return vim.fs.normalize(vim.fs.joinpath(vim.fs.dirname(source_path), decoded)):lower()
  end
  return normalize_link_target(decoded):lower()
end

---@param is_attachment boolean
---@param missing boolean
---@param references obsidian.api.NoteCreationReference[]?
---@param target string?
---@return obsidian.picker.EntryUserData
local function entry_user_data(is_attachment, missing, references, target)
  return {
    attachment = is_attachment,
    missing = missing,
    references = references,
    target = target,
  }
end

---@class obsidian.cache.UnresolvedTarget
---@field text string
---@field path string
---@field target string
---@field attachment boolean
---@field references obsidian.api.NoteCreationReference[]

---@class obsidian.cache.UnresolvedTargetOpts
---@field dir string|obsidian.Path|?
---@field query string|?
---@field include_attachments boolean|?

---Return cached internal-link targets that do not currently resolve to a note or attachment.
---@param opts obsidian.cache.UnresolvedTargetOpts|?
---@return obsidian.cache.UnresolvedTarget[]
M.find_unresolved_targets = function(opts)
  opts = opts or {}
  local cache = require "obsidian.cache"
  if not cache.is_enabled() or not cache.is_ready() then
    return {}
  end

  local dir = vim.fs.normalize(tostring(opts.dir or Obsidian.dir))
  if not is_subpath(dir, Obsidian.dir) then
    return {}
  end

  local query = opts.query and vim.trim(opts.query) or nil
  if query == "" then
    query = nil
  end
  local query_lower = query and string.lower(query) or nil
  local include_attachments = opts.include_attachments == true
  local generation = cache.generation()
  local index = unresolved_indexes[dir]

  if not index or index.generation ~= generation then
    local notes = cache.notes.all()
    local attachments = cache.attachments.all()
    local lookup = {}

    for path, note in pairs(notes) do
      add_lookup_path(path, lookup)
      for _, alias in ipairs(note.aliases or {}) do
        lookup[alias:lower()] = true
      end
    end
    for path in pairs(attachments) do
      add_lookup_path(path, lookup)
    end

    ---@type obsidian.cache.UnresolvedTarget[]
    local results = {}
    ---@type table<string, obsidian.cache.UnresolvedTarget>
    local by_key = {}
    for source_path, note in pairs(notes) do
      for _, outgoing in ipairs(note.links_out or {}) do
        local target = outgoing.target
        if not is_external_target(target) and not target_exists(target, lookup, source_path) then
          local is_attachment = attachment.is_attachment_path(target:lower())
          local target_path = link.missing_link_path(target, source_path)
          if target_path and is_subpath(target_path, dir) then
            local text = normalize_link_target(target)
            local key = missing_entry_key(target, source_path, target_path, is_attachment)
            ---@type obsidian.api.NoteCreationReference
            local reference = {
              filename = source_path,
              lnum = outgoing.line or 1,
              col = outgoing.col or 1,
              raw = outgoing.raw or target,
            }
            local result = by_key[key]
            if result then
              result.references[#result.references + 1] = reference
            else
              result = {
                text = text,
                path = target_path,
                target = vim_uri.decode(target):gsub("\\", "/"),
                attachment = is_attachment,
                references = { reference },
              }
              by_key[key] = result
              results[#results + 1] = result
            end
          end
        end
      end
    end

    table.sort(results, function(a, b)
      local a_text, b_text = a.text:lower(), b.text:lower()
      if a_text ~= b_text then
        return a_text < b_text
      end
      return a.path < b.path
    end)
    index = { generation = generation, results = results }
    unresolved_indexes[dir] = index
  end

  local filtered = {}
  for _, result in ipairs(index.results) do
    if
      (include_attachments or not result.attachment)
      and (not query_lower or string.find(string.lower(result.text), query_lower, 1, true))
    then
      filtered[#filtered + 1] = result
    end
  end
  return filtered
end

---@param opts obsidian.picker.FindOpts|?
---@return boolean handled
M.find_files = function(opts)
  opts = opts or {}
  local cache = require "obsidian.cache"
  if not cache.is_enabled() or opts.include_non_markdown then
    return false
  end

  local show_existing_only = opts.show_existing_only ~= false
  local show_attachments = opts.show_attachments == true
  local dir = opts.dir and vim.fs.normalize(tostring(opts.dir)) or vim.fs.normalize(tostring(Obsidian.dir))
  if not fs_util.is_subpath(dir, tostring(Obsidian.dir)) then
    return false
  end

  cache.when_ready(function()
    local query = opts.query and vim.trim(opts.query) or nil
    if query == "" then
      query = nil
    end
    local query_lower = query and string.lower(query) or nil

    ---@type obsidian.picker.Entry[]
    local entries = {}
    local notes = cache.notes.all()

    ---@param text string
    ---@param path string
    ---@param user_data obsidian.picker.EntryUserData
    local function add_entry(text, path, user_data)
      if query_lower and not string.find(string.lower(text), query_lower, 1, true) then
        return
      end
      local entry = {
        text = text,
        filename = path,
        user_data = user_data,
      }
      entries[#entries + 1] = entry
    end

    for path, note in pairs(notes) do
      if fs_util.is_subpath(path, dir) then
        local rel_path = cache.notes.rel_path(path):gsub("%.md$", "")
        local user_data = entry_user_data(false, false)
        add_entry(rel_path, path, user_data)
        for _, alias in ipairs(note.aliases or {}) do
          add_entry(rel_path .. " | " .. alias, path, user_data)
        end
      end
    end
    if show_attachments then
      for path in pairs(cache.attachments.all()) do
        if fs_util.is_subpath(path, dir) then
          add_entry(cache.attachments.rel_path(path), path, entry_user_data(true, false))
        end
      end
    end

    if not show_existing_only then
      for _, missing in
        ipairs(M.find_unresolved_targets {
          dir = dir,
          query = query,
          include_attachments = show_attachments,
        })
      do
        add_entry(
          missing.text,
          missing.path,
          entry_user_data(missing.attachment, true, missing.references, missing.target)
        )
      end
    end

    local pick_query = opts.query
    if query and #entries > 0 then
      pick_query = nil
    end

    local picker = require "obsidian.picker"

    picker.select(entries, {
      prompt = opts.prompt_title,
      allow_multiple = true,
      -- The cache has already applied the initial query case-insensitively.
      -- Don't pass it through, since some pickers would filter again case-sensitively.
      query = pick_query,
      query_mappings = opts.query_mappings,
      selection_mappings = opts.selection_mappings,
      preview_item = preview_picker_entry,
    }, function(items)
      local paths = vim.tbl_filter(
        function(path)
          return path ~= nil
        end,
        vim.tbl_map(function(item)
          return item["filename"]
        end, items)
      )
      if opts.callback then
        opts.callback(paths)
        return
      end

      local selected_notes = {}
      for _, item in ipairs(items) do
        local path = item.filename
        local data = item.user_data or {}
        local is_missing_attachment = data.attachment and data.missing
        if path and is_missing_attachment then
          require("obsidian.actions").add_attachment(nil, {
            insert = false,
            bufnr = require("obsidian.picker").state.calling_bufnr,
            dst = path,
          })
        elseif path and data.attachment then
          vim.ui.open(path)
        elseif path and data.missing then
          local choice = api.confirm("How to handle missing reference?", "&Create New Note\n&Open References")
          if choice == "Create New Note" then
            local location = data.target or cache.notes.rel_path(path):gsub("%.md$", "")
            api.create_new_note(location, function(locations)
              if locations and locations[1] then
                api.open_note(vim_uri.to_fname(locations[1].uri))
              end
            end, {
              references = data.references,
              source_path = data.references and data.references[1] and data.references[1].filename or nil,
            })
          elseif choice == "Open References" then
            picker.select(data.references, { prompt = "Unresolved References" }, function(choices)
              picker_util.open_notes(choices)
            end)
          end
        elseif path then
          selected_notes[#selected_notes + 1] = item
        end
      end
      picker_util.open_notes(selected_notes)
    end)
  end)

  return true
end

return M
