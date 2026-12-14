-- Retain only buffer identities, not snapshots or rows. An edit can remove
-- the last matching row, and the originating workspace need not stay open.
local files = require "obsidian.index.files"
local scope = require "obsidian.bases.scope"

local M = {}
local pending = {}

function M.mark(buf)
  if pending[buf] then
    return
  end
  pending[buf] = vim.api.nvim_buf_get_name(buf)
  vim.api.nvim_create_autocmd({ "BufWritePost", "BufReadPost", "BufUnload", "BufFilePost" }, {
    buffer = buf,
    once = true,
    callback = function()
      pending[buf] = nil
    end,
  })
end

local function current(item, included)
  return pending[item.buf] == item.path
    and vim.api.nvim_buf_is_loaded(item.buf)
    and vim.bo[item.buf].modified
    and vim.api.nvim_buf_get_name(item.buf) == item.path
    and included(item.path)
end

function M.list(vault)
  local items = {}
  if next(pending) then
    local included = files.path_filter(scope.index_opts(vault))
    for buf, path in pairs(pending) do
      local item = { buf = buf, path = path }
      if current(item, included) then
        items[#items + 1] = item
      end
    end
    table.sort(items, function(a, b)
      return a.path < b.path
    end)
  end
  return items
end

function M.show(vault)
  local items = M.list(vault)
  if #items == 0 then
    vim.notify "No pending Bases edits in this vault"
    return
  end
  local origin = vim.api.nvim_get_current_buf()
  vim.ui.select(items, {
    prompt = "Pending Bases edits (open to review and :write):",
    format_item = function(item)
      return require("obsidian.util.fs").relpath(vault.vault, item.path)
    end,
  }, function(item)
    if not item or vim.api.nvim_get_current_buf() ~= origin then
      return
    end
    -- Never reopen a path after an unload, rename, write or vault escape.
    if not current(item, files.path_filter(scope.index_opts(vault))) then
      vim.notify("This edit is no longer pending in the vault", vim.log.levels.WARN)
      return
    end
    vim.bo[item.buf].buflisted = true
    vim.cmd.sbuffer(tostring(item.buf))
  end)
end

return M
