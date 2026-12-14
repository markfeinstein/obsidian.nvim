local buffer = require "obsidian.bases.buffer"
local controls = require "obsidian.bases.controls"
local definition = require "obsidian.bases.definition"
local rules = require "obsidian.bases.rules"
local yaml = require "obsidian.yaml"

local M = {}

local function copy_view(state, name)
  local view = vim.deepcopy(state.definition.view)
  view.name = name
  if state.properties then
    view.order = state.properties
  end
  if state.sort then
    local sort = state.sort[1]
    view.sort = { { property = sort.property, direction = sort.direction } }
  end
  local filters, err = rules.saved_filters(view, state.filter, state.search, state.result.columns)
  if err then
    return nil, err
  end
  view.filters = filters
  return view
end

-- In flow YAML use single quotes: the decoder treats backslashes in
-- double-quoted strings differently from JSON (notably in expressions).
local function flow(value)
  if type(value) == "string" then
    return "'" .. value:gsub("'", "''") .. "'"
  elseif type(value) ~= "table" then
    return vim.json.encode(value)
  elseif vim.islist(value) then
    return "[" .. table.concat(vim.tbl_map(flow, value), ", ") .. "]"
  end
  local items = {}
  for key, child in vim.spairs(value) do
    items[#items + 1] = flow(key) .. ": " .. flow(child)
  end
  return "{" .. table.concat(items, ", ") .. "}"
end

-- Locate only the insertion point. Do not dump or reformat the original
-- mapping. Verify the complete decoded document before touching the buffer.
local function insertion(lines, view)
  for i, line in ipairs(lines) do
    local tail = line:match "^views:%s*(.*)$"
    if tail and tail:sub(1, 1) == "[" then
      local prefix = require("obsidian.yaml.util").strip_comments(line):match "^(.*)%]%s*$"
      if prefix then
        return i - 1, i, { prefix .. ", " .. flow(view) .. line:sub(#prefix + 1) }
      end
    elseif tail and (tail == "" or tail:sub(1, 1) == "#") then
      local last, indent = i, nil
      for j = i + 1, #lines do
        if not lines[j]:match "^%s*$" and not lines[j]:match "^%s*#" then
          if lines[j]:match "^%S" and not lines[j]:match "^%-%s" then
            break
          end
          indent = indent or lines[j]:match "^( *)%-"
          last = j
        end
      end
      if indent then
        while lines[last + 1] and lines[last + 1]:match "^%s*$" do
          last = last + 1
        end
        local added = yaml.dumps_lines { view }
        for j, value in ipairs(added) do
          added[j] = indent .. value
        end
        return last, last, added
      end
    end
  end
end

local function refuse(reason)
  vim.notify("Bases: " .. reason, vim.log.levels.WARN)
end

function M.prompt(state, refresh)
  local original, result = state.definition, state.result
  if not original or not original.path or not state.spec.path then
    return refuse "save a named view in a standalone or linked .base file"
  end
  if not result or result.status ~= "ready" or result.freshness ~= "current" then
    return refuse "refresh the view before saving"
  end
  local path = original.path
  vim.ui.input({ prompt = "New view name (review before :write): " }, function(name)
    if not name or vim.trim(name) == "" or vim.api.nvim_get_current_buf() ~= state.buf then
      return
    end
    name = vim.trim(name)
    if name:find "[%c#]" then
      return refuse "use a single-line name without #"
    end
    for _, existing in ipairs(original.views) do
      if type(existing) == "table" and existing.name == name then
        return refuse "view name already exists"
      end
    end
    if result ~= state.result or not controls.definition_current(state, original) then
      return refuse "view changed; refresh and try again"
    end
    local view, err = copy_view(state, name)
    if not view then
      return refuse(err)
    end
    local buf = buffer.find(path) or vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    if
      not vim.api.nvim_buf_is_loaded(buf)
      or vim.bo[buf].readonly
      or not vim.bo[buf].modifiable
      or vim.bo[buf].buftype ~= ""
      or vim.api.nvim_buf_get_name(buf) ~= path
      or state.result ~= result
      or not controls.definition_current(state, original)
    then
      return refuse "source changed or is not writable"
    end
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    if not vim.bo[buf].modified and not vim.deep_equal(lines, vim.fn.readfile(path)) then
      return refuse "source buffer differs from disk; reload it first"
    end
    local first, last, added = insertion(lines, view)
    if not first then
      return refuse "cannot safely extend this views list"
    end
    local expected = vim.deepcopy(original.raw)
    table.insert(expected.views, view)
    local candidate = vim.list_slice(lines, 1, first)
    vim.list_extend(candidate, added)
    vim.list_extend(candidate, lines, last + 1)
    local parsed = definition.parse(candidate, { view = name })
    if not parsed or #parsed.diagnostics > 0 or not vim.deep_equal(expected, parsed.raw) then
      return refuse "cannot preserve the definition; edit it in the raw buffer"
    end
    vim.api.nvim_buf_set_lines(buf, first, last, false, added)
    vim.b[buf].obsidian_bases_raw = true
    require("obsidian.bases.pending").mark(buf)
    refresh(state)
    vim.cmd.sbuffer(tostring(buf))
    if vim.api.nvim_get_current_buf() == buf then
      vim.api.nvim_win_set_cursor(0, { first + 1, 0 })
    end
  end)
end

return M
