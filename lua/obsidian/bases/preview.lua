-- A non-focusable, disposable copy. Never load an attachment, run the note's
-- autocmds, or replace the workspace just to peek at a result.
local buffer = require "obsidian.bases.buffer"
local edit = require "obsidian.bases.edit"
local Document = require "obsidian.parse.document"
local files = require "obsidian.index.files"
local fs = require "obsidian.fs"
local M = {}

local function contents(row, scope, height)
  if not edit.supports_note_path(row.path) or not files.path_filter(scope)(row.path) then
    return nil
  end
  local buf = buffer.find(row.path)
  local lines
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    lines = vim.api.nvim_buf_get_lines(buf, 0, 128, false)
  else
    local stat = vim.uv.fs_stat(row.path)
    if stat and stat.type == "file" then
      lines = fs.read_lines(row.path, 128)
    end
  end
  if not lines then
    return nil
  end
  local start = Document.parse(lines):body_start_row() + 1
  while lines[start] and vim.trim(lines[start]) == "" do
    start = start + 1
  end
  if not lines[start] then
    return { "(no body in first 128 lines)" }
  end
  return vim.list_slice(lines, start, start + height - 1)
end

function M.close(state)
  local preview = state.preview
  state.preview = nil
  if preview and vim.api.nvim_win_is_valid(preview.win) and vim.api.nvim_win_get_buf(preview.win) == preview.buf then
    vim.api.nvim_win_close(preview.win, true)
  end
end

local function show(state, row)
  M.close(state)
  local above = vim.fn.winline() - 1
  local below = vim.api.nvim_win_get_height(0) - above - 1
  local height = math.min(16, math.max(above, below) - 2)
  local width = math.min(90, vim.api.nvim_win_get_width(0) - 4)
  if not row or height < 1 or width < 5 then
    return false
  end
  local lines = contents(row, state.scope, height)
  if not lines then
    return false
  end
  height = #lines
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].modeline = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "win",
    win = vim.api.nvim_get_current_win(),
    row = below >= above and above + 1 or above - height - 2,
    col = 1,
    width = width,
    height = height,
    border = "rounded",
    title = " " .. vim.fn.strtrans(row.file.path) .. " ",
    style = "minimal",
    focusable = false,
    mouse = false,
    noautocmd = true,
  })
  state.preview = { buf = buf, win = win, path = row.path }
  return true
end

function M.install(state, selected)
  vim.keymap.set("n", "p", function()
    if state.preview then
      M.close(state)
    elseif not show(state, selected(state)) then
      vim.notify("Select a readable note in a window with room for a preview", vim.log.levels.WARN)
    end
  end, { buffer = state.buf, desc = "Bases: toggle note preview" })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = state.group,
    buffer = state.buf,
    callback = function()
      if state.preview then
        local row = selected(state)
        if not row or row.path ~= state.preview.path then
          show(state, row)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = state.group,
    buffer = state.buf,
    callback = function()
      M.close(state)
    end,
  })
end

return M
