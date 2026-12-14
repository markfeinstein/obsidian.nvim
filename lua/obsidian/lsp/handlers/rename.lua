local obsidian = require "obsidian"
local rename = require "obsidian.lsp.handlers._rename"

local log = obsidian.log
local api = obsidian.api

---@param params lsp.RenameParams
return function(params, handler, _)
  local new_name = params.newName
  local bufnr, position = rename.resolve_params(params)
  local source_path = vim.api.nvim_buf_get_name(bufnr)
  local workspace_dir = api.resolve_workspace_dir(source_path)

  local target = rename.target_at(bufnr, position)
  if not target then
    return handler(nil, nil)
  end

  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local function done(err, edit, _, state)
    if
      not vim.api.nvim_buf_is_loaded(bufnr)
      or vim.api.nvim_buf_get_name(bufnr) ~= source_path
      or vim.api.nvim_buf_get_changedtick(bufnr) ~= tick
    then
      log.err "Rename request buffer changed"
      return handler(nil, nil)
    end
    handler(nil, not err and edit or nil, state)
  end

  if target.kind == "note" and target.ref then
    require("obsidian.note.rename_links").resolve_async(target.ref.target, source_path, workspace_dir, function(path)
      if not path or not require("obsidian.util.fs").is_real_subpath(path, tostring(workspace_dir)) then
        log.err "Missing or ambiguous rename target"
        return handler(nil, nil)
      end
      obsidian.Note.new(nil, nil, nil, obsidian.Path.new(path)):rename(new_name, { apply = false }, done)
    end)
  else
    local opts = { apply = false }
    if target.kind == "block" then
      require("obsidian.block").rename(bufnr, target.id --[[@as string]], new_name, opts, done)
    elseif target.kind == "heading" then
      require("obsidian.header").rename(bufnr, target.anchor --[[@as string]], new_name, opts, done)
    elseif target.kind == "footnote" then
      require("obsidian.footnotes").rename(bufnr, target.id --[[@as string]], new_name, opts, done)
    elseif target.kind == "tag" then
      require("obsidian.tag").rename(target.id --[[@as string]], new_name, { apply = false, dir = workspace_dir }, done)
    elseif target.kind == "attachment" then
      require("obsidian.attachment").rename(
        target.ref and target.ref.target or "",
        new_name,
        { apply = false, filename = source_path },
        done
      )
    end
  end
end
