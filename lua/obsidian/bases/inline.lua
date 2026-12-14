local all_files = require "obsidian.index.files"
local base_embed = require "obsidian.bases.embed"
local controls = require "obsidian.bases.controls"
local inline_actions = require "obsidian.bases.inline_actions"
local layout = require "obsidian.bases.layout"
local model = require "obsidian.bases.model"
local preview = require "obsidian.bases.preview"
local query = require "obsidian.bases.query"
local Range = require "obsidian.range"
local vault_scope = require "obsidian.bases.scope"
local watchfiles = require "obsidian.lsp.watchfiles"

local M = {}

local namespace = vim.api.nvim_create_namespace "obsidian-bases-inline"
local panel_namespace = vim.api.nvim_create_namespace "obsidian-bases-inline-panels"
local states = {}
local panels_by_buf = {}
local global_group
local unregister_watchfiles

local function state_buffers()
  return vim.tbl_keys(states)
end

---@class obsidian.bases.InlineItem
---@field key string
---@field range obsidian.Range
---@field first_line integer?
---@field collapsed boolean?
---@field expanded boolean?
---@field anchor_row integer
---@field spec table|nil
---@field missing_name string?
---@field error string|nil
---@field query obsidian.bases.Query|nil
---@field query_key string|nil
---@field refreshing boolean?
---@field sort table[]?
---@field search string?
---@field filter table?
---@field column_spans { start: integer, finish: integer }[]?
---@field result obsidian.bases.Result|nil
---@field verified obsidian.bases.Result?
---@field token integer

---@class obsidian.bases.InlinePanel
---@field buf integer
---@field state obsidian.bases.InlineState
---@field group integer
---@field scope obsidian.bases.VaultScope?
---@field preview table?
---@field anchor_row integer
---@field width integer
---@field height integer
---@field mark integer?
---@field text string[]?
---@field highlights string[]?
---@field pending_focus { win: integer, line: integer, item: obsidian.bases.InlineItem }?
---@field row_ids table<integer, string>
---@field line_rows table<integer, table>
---@field line_items table<integer, obsidian.bases.InlineItem>
---@field floats table<integer, integer> source window to floating window
---@field sources table<integer, integer> floating window to source window

---@class obsidian.bases.InlineState
---@field buf integer
---@field enabled boolean
---@field options table
---@field items table<string, obsidian.bases.InlineItem>
---@field panels table<integer, obsidian.bases.InlinePanel>
---@field panel_sync_pending boolean
---@field timer uv.uv_timer_t|nil
---@field generation integer
---@field tick integer?
---@field scope obsidian.bases.VaultScope?
---@field dirty boolean?
---@field rescan boolean?

local function opts(buf)
  local api = require "obsidian.api"
  local workspace = buf and api.find_workspace(vim.api.nvim_buf_get_name(buf))
  local configured = workspace and api._workspace_opts(workspace) or Obsidian and Obsidian.opts
  return (configured and configured.bases and configured.bases.inline) or {}
end

local function context_revision(path)
  local buf = require("obsidian.bases.buffer").find(path)
  if buf and vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].modified then
    return vim.api.nvim_buf_get_changedtick(buf)
  end
  local stat = vim.uv.fs_stat(path)
  if not stat then
    return 0
  end
  return table.concat({ stat.mtime.sec, stat.mtime.nsec, stat.size }, ":")
end

-- bufwinid only considers the current tab, including non-current splits.
local function visible(state)
  return vim.fn.bufwinid(state.buf) ~= -1
end

local function inline_width(state)
  local width
  for _, win in ipairs(vim.fn.win_findbuf(state.buf)) do
    if vim.api.nvim_win_is_valid(win) then
      local info = vim.fn.getwininfo(win)[1]
      width = math.min(width or math.huge, info.width - info.textoff)
    end
  end
  width = width or vim.o.columns
  local maximum = math.max(20, math.floor(tonumber(state.options.max_width) or 100))
  return math.max(1, math.min(maximum, width))
end

local function append_line(lines, text, hl, row)
  lines[#lines + 1] = {
    text = layout.truncate(layout.single_line(text), lines.width),
    hl = hl or "Comment",
    row = row,
  }
end

local function append_table(lines, rows, columns, widths)
  local rendered, spans = layout.table_lines(rows, columns, widths)
  lines.column_spans = spans
  for index, line in ipairs(rendered) do
    local row = index > 2 and rows[index - 2] or nil
    local hl = index == 1 and "Title" or index == 2 and "Comment" or "Normal"
    append_line(lines, line, hl, row)
  end
end

local function append_rows(lines, result, max_rows)
  local view_type = result.view_type or "table"
  local summary = view_type == "table" and #(result.summary_cells or {}) > 0 and { cells = result.summary_cells } or nil
  if #result.rows == 0 then
    append_line(lines, "No results", "Comment")
    if not summary then
      return
    end
  end

  local remaining = max_rows
  local use_list = view_type == "list"
  if view_type ~= "table" and view_type ~= "list" then
    append_line(lines, ("View type %q uses inline table fallback"):format(view_type), "DiagnosticWarn")
  end

  -- Measure only the displayed rows, but use one set of columns across groups.
  local batches, visible = {}, {}
  local eligible = 0
  for _, group in ipairs(result.groups or { { rows = result.rows } }) do
    -- groupOrder can exclude rows that expansion will never show.
    eligible = eligible + #group.rows
    if remaining > 0 then
      local batch = vim.list_slice(group.rows, 1, math.min(#group.rows, remaining))
      batches[#batches + 1] = { group = group, rows = batch }
      vim.list_extend(visible, batch)
      remaining = remaining - #batch
    end
  end
  if summary then
    visible[#visible + 1] = summary
  end
  local widths = not use_list and layout.fit_table_widths(layout.table_widths(visible, result.columns), lines.width)
  for _, batch in ipairs(batches) do
    if result.groups then
      append_line(lines, ("%s (%d)"):format(batch.group.label, #batch.group.rows), "Special")
    end
    if use_list then
      local entries, owners = layout.list_lines(batch.rows, result.view)
      local offset = 0
      for index, line in ipairs(entries) do
        append_line(lines, line, "Normal", owners[index])
        offset = owners[index] == owners[index - 1] and offset + 1 or 0
        lines[#lines].offset = offset
      end
    elseif #batch.rows > 0 then
      append_table(lines, batch.rows, result.columns, widths)
    end
  end

  if eligible > max_rows then
    append_line(lines, ("… %d more rows"):format(eligible - max_rows), "Comment")
  end
  if summary then
    local footer = layout.table_lines({ summary }, result.columns, widths)
    append_line(lines, footer[2], "Comment")
    append_line(lines, footer[3], "Special")
  end
end

local function item_lines(item, width, options)
  local lines = { width = width }
  local result = item.result
  if item.collapsed then
    local label = item.error and "invalid" or "loading…"
    if result then
      label = ("%s · %s/%s"):format(result.view_name or "View", result.status, result.freshness)
    end
    append_line(lines, "Base · collapsed · " .. label, "Comment")
    return lines
  elseif item.error then
    append_line(lines, "Base · invalid", "DiagnosticError")
    append_line(lines, item.error, "DiagnosticError")
    return lines
  elseif not result then
    append_line(lines, "Base · loading…", "Comment")
    return lines
  end

  append_line(
    lines,
    ("Base · %s · %s/%s%s"):format(
      result.view_name or "View",
      result.status,
      result.freshness,
      item.expanded and " · expanded" or ""
    ),
    result.status == "ready" and "Title" or "DiagnosticWarn"
  )
  local temporary = controls.description(item)
  if temporary then
    append_line(lines, temporary, "Special")
  end
  local diagnostic_limit = math.max(1, math.floor(tonumber(options.max_diagnostics) or 4))
  for index, diagnostic in ipairs(result.diagnostics or {}) do
    if index > diagnostic_limit then
      append_line(lines, ("… %d more diagnostics"):format(#result.diagnostics - diagnostic_limit), "DiagnosticWarn")
      break
    end
    append_line(lines, "! " .. diagnostic, "DiagnosticWarn")
  end

  local max_rows = item.expanded and math.huge or math.max(1, math.floor(tonumber(options.max_rows) or 20))
  if result.status == "refreshing" and result.freshness == "current" then
    append_line(lines, "Loading results…", "Comment")
  elseif result.status == "invalid" or result.status == "backend_unavailable" or result.status == "unsupported" then
    if result.freshness == "stale" and (#result.rows > 0 or result.summary_cells) then
      append_line(lines, "Showing stale results", "DiagnosticWarn")
      append_rows(lines, result, max_rows)
    elseif #(result.diagnostics or {}) == 0 then
      append_line(lines, "Results unavailable", "DiagnosticWarn")
    end
  else
    append_rows(lines, result, max_rows)
  end
  item.column_spans = lines.column_spans
  return lines
end

local function panel_source_win(panel)
  local current = vim.api.nvim_get_current_win()
  local source = panel.sources[current]
  if source and vim.api.nvim_win_is_valid(source) and vim.api.nvim_win_get_buf(source) == panel.state.buf then
    return source
  end
  for candidate in pairs(panel.floats) do
    if vim.api.nvim_win_is_valid(candidate) and vim.api.nvim_win_get_buf(candidate) == panel.state.buf then
      return candidate
    end
  end
end

local function close_panel_floats(panel, source_win)
  for source, float in pairs(vim.deepcopy(panel.floats)) do
    if not source_win or source == source_win then
      panel.floats[source] = nil
      panel.sources[float] = nil
      if vim.api.nvim_win_is_valid(float) then
        pcall(vim.api.nvim_win_close, float, true)
      end
    end
  end
end

local function return_to_source(panel)
  local source = panel_source_win(panel)
  if source then
    local view = vim.w.obsidian_bases_return_view
    vim.api.nvim_set_current_win(source)
    if view then
      vim.fn.winrestview(view)
    end
    return true
  end
  return false
end

local function open_panel_row(panel, line)
  local row = panel.line_rows[line]
  if not row or not row.path then
    return false
  end
  local source = panel_source_win(panel)
  if source then
    vim.api.nvim_set_current_win(source)
  elseif vim.api.nvim_win_get_config(0).relative ~= "" then
    pcall(vim.api.nvim_win_close, 0, true)
  end
  vim.cmd.edit(vim.fn.fnameescape(row.path))
  return true
end

local function loading(item)
  return not item.error and (not item.result or item.result.status == "refreshing")
end

local function check_pending_focus(panel)
  local pending = panel.pending_focus
  if not pending then
    return
  end
  if
    pending.win ~= vim.api.nvim_get_current_win()
    or pending.line ~= vim.api.nvim_win_get_cursor(0)[1]
    or panel.state.items[pending.item.key] ~= pending.item
    or pending.item.anchor_row ~= panel.anchor_row
  then
    panel.pending_focus = nil
  end
end

local draw, refresh_item

local function toggle_display(panel, expand)
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local item = panel.line_items[line]
  if not item then
    return
  end
  panel.pending_focus = nil
  preview.close(panel)
  local selected = panel.row_ids[line]
  if expand then
    item.expanded = item.collapsed or not item.expanded
    item.collapsed = false
  else
    item.collapsed = not item.collapsed
  end
  draw(panel.state)
  -- Keep the selected row if still visible, otherwise stay in this embed.
  if not selected or panel.row_ids[vim.api.nvim_win_get_cursor(0)[1]] ~= selected then
    vim.api.nvim_win_set_cursor(0, { item.first_line, 0 })
  end
end

local function install_panel_actions(panel)
  inline_actions.install(panel, function(item, changed_note)
    if changed_note then
      M.refresh(panel.state.buf)
    else
      refresh_item(panel.state, item)
      if not item.refreshing then
        draw(panel.state)
      end
    end
  end)
  local opts_ = { buffer = panel.buf, silent = true }
  for _, lhs in ipairs { "<CR>", "gd", "grd", "<C-]>" } do
    vim.keymap.set("n", lhs, function()
      if not open_panel_row(panel, vim.api.nvim_win_get_cursor(0)[1]) then
        vim.notify("Place the cursor on a Base result row", vim.log.levels.WARN)
      end
    end, vim.tbl_extend("force", opts_, { desc = "Bases inline: open row" }))
  end
  vim.api.nvim_create_autocmd("WinLeave", {
    group = global_group,
    buffer = panel.buf,
    callback = function()
      vim.w.obsidian_bases_return_view = nil
      panel.pending_focus = nil
    end,
  })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = global_group,
    buffer = panel.buf,
    callback = function()
      check_pending_focus(panel)
    end,
  })
  vim.keymap.set("n", "za", function()
    toggle_display(panel, false)
  end, vim.tbl_extend("force", opts_, { desc = "Bases inline: toggle collapse" }))
  vim.keymap.set("n", "zA", function()
    toggle_display(panel, true)
  end, vim.tbl_extend("force", opts_, { desc = "Bases inline: toggle all rows" }))
  vim.keymap.set("n", "q", function()
    return_to_source(panel)
  end, vim.tbl_extend("force", opts_, { desc = "Bases inline: return to note" }))
end

local function create_panel(state, anchor)
  local buf = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_buf_set_name, buf, ("obsidian-bases-inline://%d/%d"):format(state.buf, anchor))
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "obsidian-bases-inline"
  vim.bo[buf].modifiable = false
  local panel = {
    buf = buf,
    state = state,
    group = global_group,
    anchor_row = anchor,
    width = 20,
    height = 1,
    line_rows = {},
    line_items = {},
    row_ids = {},
    floats = {},
    sources = {},
  }
  state.panels[anchor] = panel
  panels_by_buf[buf] = panel
  install_panel_actions(panel)
  if state.scope then
    require("obsidian.lsp").start(buf, { root_dir = state.scope.vault })
  end
  return panel
end

local function dispose_panel(panel)
  preview.close(panel)
  close_panel_floats(panel)
  if panel.mark and vim.api.nvim_buf_is_valid(panel.state.buf) then
    vim.api.nvim_buf_del_extmark(panel.state.buf, namespace, panel.mark)
  end
  panels_by_buf[panel.buf] = nil
  if vim.api.nvim_buf_is_valid(panel.buf) then
    pcall(vim.api.nvim_buf_delete, panel.buf, { force = true })
  end
end

local function render_panel(panel, lines, line_items)
  local text, highlights, rows, ids = {}, {}, {}, {}
  for index, line in ipairs(lines) do
    text[index], highlights[index], rows[index], ids[index] = line.text, line.hl, line.row, line.id
  end
  check_pending_focus(panel)
  local previous, previous_items = panel.row_ids, panel.line_items
  panel.line_rows, panel.row_ids, panel.line_items = rows, ids, line_items
  panel.width = lines.width
  if
    vim.deep_equal(panel.text, text)
    and vim.deep_equal(panel.highlights, highlights)
    and vim.deep_equal(previous, ids)
  then
    return
  end
  local selected = {}
  for _, float in pairs(panel.floats) do
    if vim.api.nvim_win_is_valid(float) then
      local line = vim.api.nvim_win_get_cursor(float)[1]
      if previous[line] then
        selected[float] = { id = previous[line], item = previous_items[line] }
      end
    end
  end
  panel.text, panel.highlights = text, highlights
  vim.bo[panel.buf].modifiable = true
  vim.bo[panel.buf].readonly = false
  vim.api.nvim_buf_set_lines(panel.buf, 0, -1, false, text)
  vim.bo[panel.buf].modifiable = false
  vim.bo[panel.buf].readonly = true
  vim.api.nvim_buf_clear_namespace(panel.buf, panel_namespace, 0, -1)
  for index, hl in ipairs(highlights) do
    if hl ~= "Normal" then
      vim.api.nvim_buf_set_extmark(panel.buf, panel_namespace, index - 1, 0, { line_hl_group = hl })
    end
  end
  -- Another embed on the same line may finish first and move the loading
  -- heading. Follow only the requested embed, never enter a window here.
  local pending = panel.pending_focus
  if pending then
    pending.line = pending.item.first_line
    vim.api.nvim_win_set_cursor(pending.win, { pending.line, 0 })
    if not loading(pending.item) then
      panel.pending_focus = nil
    end
  end
  for float, selection in pairs(selected) do
    local item = selection.item
    if panel.state.items[item.key] == item and item.anchor_row == panel.anchor_row then
      -- A filter or edit can remove the selected row. Stay in this embed,
      -- not whichever neighboring Base now occupies its old line.
      local target = item.first_line
      for line, candidate in pairs(ids) do
        if candidate == selection.id then
          target = line
          break
        end
      end
      vim.api.nvim_win_set_cursor(float, { target, vim.api.nvim_win_get_cursor(float)[2] })
    end
  end
end

-- A bufpos float gets clamped back onto the screen when its anchor scrolls
-- away. Instead intersect the reserved lines with this window's text area.
local function placement(panel, info, view)
  local mark = vim.api.nvim_buf_get_extmark_by_id(panel.state.buf, namespace, panel.mark, {})
  local anchor = mark[1]
  local top = view.topline - 1
  if not anchor or anchor < top - 1 or anchor >= info.botline or vim.fn.foldclosed(anchor + 1) ~= -1 then
    return
  end
  local row = view.topfill - panel.height
  if anchor >= top then
    row = view.topfill
      + vim.api.nvim_win_text_height(info.winid, {
        start_row = top,
        start_vcol = view.skipcol,
        end_row = anchor,
      }).all
  end
  local start = math.max(0, row)
  local height = math.min(info.height, row + panel.height) - start
  local width = math.min(panel.width, info.width - info.textoff)
  if height > 0 and width > 0 then
    return {
      relative = "win",
      win = info.winid,
      row = start,
      col = info.textoff,
      width = width,
      height = height,
    },
      start - row
  end
end

local function sync_panel(panel, source, config, offset)
  local float = panel.floats[source]
  if not config then
    if float then
      close_panel_floats(panel, source)
    end
    return
  end
  if float and vim.api.nvim_win_is_valid(float) then
    local old = vim.api.nvim_win_get_config(float)
    if old.row ~= config.row or old.col ~= config.col or old.width ~= config.width or old.height ~= config.height then
      vim.api.nvim_win_set_config(float, config)
    elseif vim.w[float].obsidian_bases_offset == offset then
      return
    end
  else
    config.style = "minimal"
    config.border = "none"
    config.zindex = 45
    config.noautocmd = true
    float = vim.api.nvim_open_win(panel.buf, false, config)
    panel.floats[source] = float
    panel.sources[float] = source
    vim.wo[float].signcolumn = "no"
    vim.wo[float].wrap = false
    vim.wo[float].scrolloff = 0
    vim.wo[float].winbar = ""
    vim.wo[float].cursorline = true
    vim.wo[float].cursorlineopt = "line"
    vim.wo[float].winhl = "Normal:Normal,EndOfBuffer:Normal"
    vim.wo[float].winfixbuf = true
  end
  vim.w[float].obsidian_bases_offset = offset
  -- With the anchor just above the viewport, topfill shows the tail.
  if float ~= vim.api.nvim_get_current_win() then
    vim.api.nvim_win_call(float, function()
      local line = math.max(offset + 1, math.min(vim.fn.line ".", offset + config.height))
      vim.fn.winrestview { topline = offset + 1, lnum = line }
    end)
  end
end

local function sync_panel_windows(state)
  if states[state.buf] ~= state or not state.enabled or not next(state.panels) then
    return
  end
  local visible = {}
  for _, source in ipairs(vim.fn.win_findbuf(state.buf)) do
    visible[source] = true
    if vim.api.nvim_win_get_tabpage(source) == vim.api.nvim_get_current_tabpage() then
      local configs, offsets = {}, {}
      vim.api.nvim_win_call(source, function()
        local info = vim.fn.getwininfo(source)[1]
        local view = vim.fn.winsaveview()
        for _, panel in pairs(state.panels) do
          configs[panel], offsets[panel] = placement(panel, info, view)
        end
      end)
      for _, panel in pairs(state.panels) do
        sync_panel(panel, source, configs[panel], offsets[panel])
      end
    end
  end
  for _, panel in pairs(state.panels) do
    for source in pairs(vim.deepcopy(panel.floats)) do
      if not visible[source] then
        close_panel_floats(panel, source)
      end
    end
  end
end

local function schedule_panel_sync(state)
  if state.panel_sync_pending then
    return
  end
  state.panel_sync_pending = true
  vim.schedule(function()
    state.panel_sync_pending = false
    sync_panel_windows(state)
  end)
end

draw = function(state)
  if states[state.buf] ~= state or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  if not state.enabled or not vim.api.nvim_buf_is_loaded(state.buf) or not visible(state) then
    return
  end

  local grouped = {}
  for _, item in pairs(state.items) do
    local anchor = item.anchor_row
    grouped[anchor] = grouped[anchor] or {}
    grouped[anchor][#grouped[anchor] + 1] = item
  end
  local line_count = vim.api.nvim_buf_line_count(state.buf)
  local width = inline_width(state)
  local seen = {}
  for anchor, items in pairs(grouped) do
    table.sort(items, function(left, right)
      return left.range.start_col < right.range.start_col
    end)
    local lines = { width = width }
    local line_items = {}
    for index, item in ipairs(items) do
      if index > 1 then
        append_line(lines, "", "Normal")
      end
      local heading = #lines + 1
      item.first_line = heading
      for _, line in ipairs(item_lines(item, width, state.options)) do
        lines[#lines + 1] = line
        line_items[#lines] = item
        if line.row then
          -- Two embeds on one source line can both contain the same file.
          line.id = item.key .. "\0" .. line.row.path .. "\0" .. (line.offset or 0)
          if item.first_line == heading then
            item.first_line = #lines
          end
        end
      end
    end
    if #lines > 0 and line_count > 0 then
      local safe_anchor = math.min(anchor, line_count - 1)
      local panel = state.panels[anchor] or create_panel(state, anchor)
      panel.anchor_row = safe_anchor
      panel.scope = state.scope
      render_panel(panel, lines, line_items)
      local mark = panel.mark and vim.api.nvim_buf_get_extmark_by_id(state.buf, namespace, panel.mark, {})
      if not mark or mark[1] ~= safe_anchor or panel.height ~= #lines then
        panel.height = #lines
        local reserved = {}
        for _ = 1, panel.height do
          reserved[#reserved + 1] = { { "", "Normal" } }
        end
        panel.mark = vim.api.nvim_buf_set_extmark(state.buf, namespace, safe_anchor, 0, {
          id = panel.mark,
          virt_lines = reserved,
        })
      end
      seen[anchor] = true
    end
  end
  for _, anchor in ipairs(vim.tbl_keys(state.panels)) do
    if not seen[anchor] then
      local panel = state.panels[anchor]
      state.panels[anchor] = nil
      dispose_panel(panel)
    end
  end
  schedule_panel_sync(state)
end

local function dispose_query(item)
  item.token = item.token + 1
  if item.query then
    item.query:dispose()
    item.query = nil
    item.query_key = nil
  end
end

local function dispose_item(item)
  dispose_query(item)
  if item.spec and item.spec.dispose then
    item.spec.dispose()
  end
end

refresh_item = function(state, item)
  local panel = state.panels[item.anchor_row]
  if panel then
    preview.close(panel)
  end
  if not item.spec then
    item.error = item.error or "Base definition is unavailable"
    return
  end

  local definition, err, failure = item.spec.load()
  if not definition then
    dispose_query(item)
    if item.verified and failure == "parse" then
      item.result = model.stale(item.verified, "invalid")
      table.insert(item.result.diagnostics, 1, err)
    else
      item.error = err or "invalid Base definition"
      item.result, item.verified = nil, nil
    end
    return
  end

  item.token = item.token + 1
  local token = item.token
  local key = table.concat({ definition.identity, definition.revision, definition.view_name }, "\0")
  local context = {
    path = item.spec.context_path,
    revision = item.spec.context_path and context_revision(item.spec.context_path) or 0,
    vault = item.spec.scope.vault,
    date_format = item.spec.scope.date_format,
    partial_formulas = item.spec.scope.partial_formulas,
    view_only = true,
    sort = item.sort,
    search = item.search,
    filter = item.filter,
    config_dir = item.spec.scope.config_dir,
    ignore_filters = vim.deepcopy(item.spec.scope.ignore_filters),
  }
  local starting = true
  local function accept(result)
    if states[state.buf] ~= state or state.items[item.key] ~= item or item.token ~= token then
      return
    end
    -- Keep the last frame while evaluating. A pending refresh is not a
    -- change to the table, and every terminal status still replaces it.
    item.refreshing = result.status == "refreshing"
    if item.refreshing and item.result then
      return
    end
    item.result = result
    if result.status == "ready" and result.freshness == "current" then
      item.verified = result
    end
    if not starting then
      draw(state)
    end
  end

  if item.query and item.query_key == key then
    item.query.definition = definition
    item.query.context = context
    item.query.callback = accept
  else
    if item.query then
      item.query:dispose()
    end
    item.query_key = key
    item.query = query.new(definition, context, accept)
  end
  item.query:refresh()
  starting = false
end

local function cancel_timer(state)
  if state.timer then
    state.timer:stop()
    state.timer:close()
    state.timer = nil
  end
end

local function missing_name(buf, range)
  local embeds = require "obsidian.parse.embeds"
  local text = vim.api.nvim_buf_get_text(buf, range.start_row, range.start_col, range.end_row, range.end_col, {})[1]
  local match = embeds.find(text)[1]
  if match then
    local path = embeds.target_parts(match.target)
    return vim.fs.basename(require("obsidian.compat").uri.decode(vim.trim(path))):lower()
  end
end

local function source_scope(buf)
  local source = vim.api.nvim_buf_get_name(buf)
  local scope = vault_scope.capture(source)
  if scope and vault_scope.contains(scope, source, { allow_missing = true }) then
    return scope
  end
end

local function refresh_now(state, rescan)
  if states[state.buf] ~= state or not state.enabled or not vim.api.nvim_buf_is_valid(state.buf) then
    return
  end
  cancel_timer(state)
  rescan = rescan or state.rescan
  if not visible(state) then
    state.dirty, state.rescan = true, rescan
    return
  end
  state.dirty, state.rescan = false, false
  state.generation = state.generation + 1
  local previous = state.items
  local next_items = {}
  local scope

  -- Retry even missing/ambiguous links against disk, before resolving them.
  if rescan then
    local captured = source_scope(state.buf)
    if captured then
      all_files.invalidate(vault_scope.index_opts(captured))
      require("obsidian.bases.paths").invalidate(captured)
    end
  end
  for _, discovered in ipairs(base_embed.discover(state.buf, previous)) do
    local item = previous[discovered.key]
    -- A shortest-path link can resolve to a different definition even
    -- though neither its source range nor its literal target changed.
    local spec = discovered.spec
    if
      item
      and item.spec
      and (
        not spec
        or item.spec.path ~= spec.path
        or item.spec.view ~= spec.view
        or item.spec.context_path ~= spec.context_path
        or not vim.deep_equal(item.spec.scope, spec.scope)
      )
    then
      item = nil
    end
    item = item or { key = discovered.key, token = 0 }
    item.range = discovered.range
    item.anchor_row = discovered.anchor_row
    item.spec = discovered.spec
    item.missing_name = not item.spec and discovered.kind == "linked" and missing_name(state.buf, item.range) or nil
    item.error = discovered.error
    next_items[item.key] = item
    scope = scope or (item.spec and item.spec.scope)
  end

  state.items = next_items
  if not scope and next(next_items) then
    scope = source_scope(state.buf)
  end
  state.scope = scope
  state.tick = vim.api.nvim_buf_get_changedtick(state.buf)
  for key, item in pairs(previous) do
    if next_items[key] ~= item then
      dispose_item(item)
    end
  end
  for _, item in pairs(next_items) do
    refresh_item(state, item)
  end
  draw(state)
end

local function schedule_refresh(state)
  if states[state.buf] ~= state or not state.enabled then
    return
  end
  cancel_timer(state)
  if not visible(state) then
    state.dirty = true
    return
  end
  local timer
  timer = vim.defer_fn(function()
    if state.timer ~= timer then
      return
    end
    state.timer = nil
    refresh_now(state, false)
  end, math.max(20, math.floor(tonumber(state.options.debounce_ms) or 120)))
  state.timer = timer
end

local function events_affect_state(state, events)
  if not state.scope then
    return false
  end
  for _, item in pairs(state.items) do
    if item.spec then
      return vault_scope.events_affect(state.scope, events)
    end
    -- Unresolved links have no query inputs yet. Retry on a potential
    -- target (including shortest-path links), not every vault keystroke.
    if item.missing_name and require("obsidian.bases.paths").events_affect(state.scope, events, item.missing_name) then
      return true
    end
  end
  return false
end

local function resume(state)
  if state.dirty or state.tick ~= vim.api.nvim_buf_get_changedtick(state.buf) then
    refresh_now(state, false)
  else
    draw(state)
  end
end

local function ensure_global_lifecycle()
  if not global_group then
    global_group = vim.api.nvim_create_augroup("obsidian.bases.inline", { clear = true })
    vim.api.nvim_create_autocmd({
      "BufWritePost",
      "TextChanged",
      "TextChangedI",
      "BufUnload",
      "BufDelete",
      "BufWipeout",
      "BufReadPost",
    }, {
      group = global_group,
      pattern = { "*.md", "*.markdown", "*.qmd", "*.base", "types.json" },
      callback = function(args)
        local path = vim.api.nvim_buf_get_name(args.buf)
        local events = { { path = path } }
        local changed = args.event == "TextChanged" or args.event == "TextChangedI"
        for _, buf in ipairs(state_buffers()) do
          local state = states[buf]
          if state then
            if
              args.buf == state.buf
              and (args.event == "BufUnload" or args.event == "BufDelete" or args.event == "BufWipeout")
            then
              M.detach(state.buf)
            elseif args.buf == state.buf then
              -- TextChanged can follow BufWinEnter for an edit made while
              -- hidden. The resumed query already includes that revision.
              if not changed or state.tick ~= vim.api.nvim_buf_get_changedtick(state.buf) then
                schedule_refresh(state)
              end
            elseif path ~= "" and events_affect_state(state, events) then
              schedule_refresh(state)
            end
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd("BufWinEnter", {
      group = global_group,
      callback = function(args)
        local state = states[args.buf]
        if state then
          resume(state)
        end
      end,
    })
    vim.api.nvim_create_autocmd("TabEnter", {
      group = global_group,
      callback = function()
        for _, state in pairs(states) do
          if visible(state) then
            resume(state)
          end
        end
      end,
    })
    vim.api.nvim_create_autocmd("BufWinLeave", {
      group = global_group,
      callback = function(args)
        local state = states[args.buf]
        if state then
          local source = vim.api.nvim_get_current_win()
          for _, panel in pairs(state.panels) do
            close_panel_floats(panel, source)
          end
        end
      end,
    })
    -- Folds and wrapping can change without a scroll or cursor event.
    -- Never modify windows during redraw: coalesce the measurement afterwards.
    vim.api.nvim_set_decoration_provider(namespace, {
      on_win = function(_, _, buf)
        local state = states[buf]
        if state and next(state.panels) then
          schedule_panel_sync(state)
        end
        return false
      end,
    })
    vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
      group = global_group,
      callback = function()
        for _, state in pairs(states) do
          draw(state)
        end
      end,
    })
  end
  if unregister_watchfiles then
    return
  end
  unregister_watchfiles = watchfiles.register_handler(function(events)
    for _, state in pairs(states) do
      if events_affect_state(state, events) then
        schedule_refresh(state)
      end
    end
  end)
end

---@param buf integer|nil
function M.attach(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  ensure_global_lifecycle()
  local state = states[buf]
  if not state then
    state = {
      buf = buf,
      enabled = true,
      options = vim.deepcopy(opts(buf)),
      items = {},
      panels = {},
      panel_sync_pending = false,
      timer = nil,
      generation = 0,
    }
    states[buf] = state
  else
    -- BufEnter also runs on return from a panel. Source changes have their
    -- own refresh handlers; moving focus must not start another query.
    schedule_panel_sync(state)
    return
  end
  vim.b[buf].obsidian_bases_inline_disabled = false
  refresh_now(state, false)
end

---@param buf integer|nil
function M.detach(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  local state = states[buf]
  if not state then
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
    end
    return
  end
  states[buf] = nil
  cancel_timer(state)
  for _, item in pairs(state.items) do
    dispose_item(item)
  end
  for _, panel in pairs(state.panels) do
    dispose_panel(panel)
  end
  state.panels = {}
  if vim.api.nvim_buf_is_valid(buf) then
    base_embed.clear_links(buf)
    vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  end
  if vim.tbl_isempty(states) and unregister_watchfiles then
    unregister_watchfiles()
    unregister_watchfiles = nil
  end
end

---@param buf integer|nil
function M.disable(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  vim.b[buf].obsidian_bases_inline_disabled = true
  M.detach(buf)
end

---@param buf integer|nil
function M.toggle(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  if states[buf] then
    M.disable(buf)
    return false
  end
  M.attach(buf)
  return true
end

---@param buf integer|nil
---@param options { rescan: boolean? }|nil
function M.refresh(buf, options)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  local state = states[buf]
  if state then
    refresh_now(state, options and options.rescan == true)
  end
end

---@param buf integer|nil
---@return obsidian.bases.InlineState|nil
function M.get(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  return states[buf]
end

function M.panel_scope(buf)
  local panel = panels_by_buf[buf]
  return panel and panel.scope
end

---@return obsidian.bases.InlineItem?
function M.at_cursor()
  local state = M.get(0)
  if not state or state.tick ~= vim.api.nvim_buf_get_changedtick(0) then
    return
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  for _, item in pairs(state.items) do
    if Range.contains_pos(item.range, { row = cursor[1] - 1, col = cursor[2] }) then
      return item
    end
  end
end

---@param action "collapse"|"expand"|"reset"
function M.set_display(action)
  local item = M.at_cursor()
  if not item then
    return false
  end
  item.collapsed = action == "collapse"
  if not item.collapsed then
    item.expanded = action == "expand"
  end
  draw(M.get(0))
  return true
end

function M.focus()
  local item = M.at_cursor()
  if not item then
    return false
  end
  local state = M.get(0)
  local panel = state.panels[item.anchor_row]
  local source = vim.api.nvim_get_current_win()
  sync_panel_windows(state)
  local float = panel.floats[source]
  local view
  if not float or vim.api.nvim_win_get_height(float) < item.first_line then
    view = vim.fn.winsaveview()
    -- The closing fence or the first result may be below the viewport.
    vim.api.nvim_win_set_cursor(source, { item.anchor_row + 1, 0 })
    vim.cmd "normal! zt"
    sync_panel_windows(state)
    float = panel.floats[source]
  end
  if not float then
    vim.fn.winrestview(view)
    return false
  end
  vim.api.nvim_set_current_win(float)
  vim.w.obsidian_bases_return_view = view
  vim.api.nvim_win_set_cursor(float, { item.first_line, 0 })
  if not item.collapsed and loading(item) then
    panel.pending_focus = { win = float, line = item.first_line, item = item }
  end
  return true
end

function M.enabled_by_default()
  return opts().enabled == true
end

---@param buf integer
---@param position { line: integer, character: integer }
---@return string|nil
function M.definition_path(buf, position)
  local panel = panels_by_buf[buf]
  local row = panel and panel.line_rows[position.line + 1] or nil
  if not row or not row.path then
    return nil
  end
  local float = vim.api.nvim_get_current_win()
  local source = panel.sources[float]
  vim.schedule(function()
    if
      not source
      or panels_by_buf[buf] ~= panel
      or vim.api.nvim_get_current_win() ~= float
      or panel.sources[float] ~= source
      or not return_to_source(panel)
    then
      return
    end
    -- 0.12's definition handler captures the requesting window, even
    -- after we return to the source. Allow just the local LSP reply (queued
    -- immediately after this callback) to switch it, then transfer the jump.
    if vim.fn.has "nvim-0.13" == 0 and vim.api.nvim_win_is_valid(float) then
      vim.wo[float].winfixbuf = false
      vim.schedule(function()
        if panel.sources[float] ~= source or not vim.api.nvim_win_is_valid(float) then
          return
        end
        local dest = vim.api.nvim_win_get_buf(float)
        if dest ~= buf then
          vim.api.nvim_win_set_buf(float, buf)
        end
        vim.wo[float].winfixbuf = true
        if
          dest ~= buf
          and vim.api.nvim_get_current_win() == source
          and vim.api.nvim_win_get_buf(source) == panel.state.buf
          and vim.api.nvim_buf_is_valid(dest)
          and vim.api.nvim_buf_get_name(dest) == row.path
        then
          vim.api.nvim_win_set_buf(source, dest)
          vim.api.nvim_win_set_cursor(source, { 1, 0 })
        end
      end)
    end
  end)
  return row.path
end

function M.stop()
  for _, buf in ipairs(state_buffers()) do
    M.detach(buf)
  end
  if unregister_watchfiles then
    unregister_watchfiles()
    unregister_watchfiles = nil
  end
  if global_group then
    vim.api.nvim_set_decoration_provider(namespace, {})
    pcall(vim.api.nvim_del_augroup_by_id, global_group)
    global_group = nil
  end
end

M._namespace = namespace
M._panel_namespace = panel_namespace
M._panels = panels_by_buf
M._draw = draw
M._refresh_now = refresh_now

return M
