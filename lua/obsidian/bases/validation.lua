local yaml = require "obsidian.yaml"

local M = {}

local function mapping(value)
  return type(value) == "table" and not vim.islist(value)
end

local function list(value)
  return type(value) == "table" and vim.islist(value)
end

local function text(value)
  return type(value) == "string" and vim.trim(value) ~= ""
end

local function diagnostic(message, range)
  return {
    source = "Obsidian Bases",
    severity = vim.diagnostic.severity.ERROR,
    message = message,
    lnum = range and range.start_row or 0,
    col = range and range.start_col or 0,
    end_lnum = range and range.end_row or nil,
    end_col = range and range.end_col or nil,
  }
end

local function child(path, key)
  if type(key) == "number" then
    return ("%s[%d]"):format(path, key)
  end
  return path == "" and key or path .. "." .. key
end

---Use the same YAML decoder as definition.parse, but check *every* view,
---including filter branches and formulas not needed by the selected view.
---@param lines string[]
---@return table[] diagnostics
---@return table[] expressions
function M.inspect(lines)
  local ok, base, _, elements = pcall(yaml.loads, lines)
  if not ok then
    local row, message = tostring(base):match "%[line=(%d+)%] (.+)"
    local item = diagnostic("YAML: " .. (message or "check the indentation and syntax"))
    -- The decoder reports these after advancing past the offending value.
    local line = tonumber(row) or 1
    local duplicate = message and message:match "^duplicate key '(.-)' found in table"
    if duplicate then
      local pattern = "^%s*%-?%s*" .. vim.pesc(duplicate) .. "%s*:"
      for i = math.min(#lines, line - 1), 1, -1 do
        if lines[i]:match(pattern) then
          line = i
          break
        end
      end
    elseif message and message:match "^unexpected value" then
      line = line - 1
    end
    item.lnum = math.max(0, math.min(#lines, line) - 1)
    return { item }, {}
  end
  return M.structure(lines, base, elements)
end

---Raw buffers inspect every view; queries inspect only their active view.
---Keep the parsed definition available so the view picker can recover.
---@param lines string[]
---@param base table
---@param elements obsidian.yaml.Element[]
---@param selected? integer
function M.structure(lines, base, elements, selected)
  if not mapping(base) then
    return { diagnostic "Expected a Base mapping with a non-empty views list" }, {}
  end

  local diagnostics, expressions, ranges = {}, {}, {}
  for _, element in ipairs(elements) do
    local path = ""
    for _, key in ipairs(element.path) do
      path = child(path, key)
      -- A collection has no scalar range of its own. Use its first child.
      ranges[path] = ranges[path] or element.range
    end
    local range = element.range
    local active = not selected or element.path[1] ~= "views" or element.path[2] == selected
    if active and type(element.value) == "string" and range.start_row == range.end_row then
      -- The frontmatter decoder also accepts unterminated YAML as plain text.
      local raw = lines[range.start_row + 1]:sub(range.start_col + 1, range.end_col)
      local first = raw:sub(1, 1)
      local closer = ({ ["["] = "]", ['"'] = '"', ["'"] = "'" })[first]
      if closer and (#raw < 2 or raw:sub(-1) ~= closer) then
        diagnostics[#diagnostics + 1] = diagnostic(path .. ": missing closing " .. closer, range)
      end
    end
  end

  if #diagnostics > 0 then
    return diagnostics, {}
  end

  local key_rows
  local function report(path, message)
    local item = diagnostic(path .. ": " .. message, ranges[path])
    if not ranges[path] then
      -- Empty collections (e.g. views: []) contain no scalar occurrences.
      if not key_rows then
        key_rows = {}
        for i, line in ipairs(lines) do
          local key = line:match "^%s*%-?%s*([%w_]+)%s*:"
          if key then
            key_rows[key] = key_rows[key] or i - 1
          end
        end
      end
      item.lnum = key_rows[path:match "([%w_]+)$"] or 0
    end
    diagnostics[#diagnostics + 1] = item
  end

  local function expression(path, value)
    if not text(value) then
      report(path, "expected a non-empty expression string; quote YAML literals")
    else
      expressions[#expressions + 1] = { source = value, path = path, range = ranges[path] }
    end
  end

  local function filter(path, value)
    if type(value) == "string" then
      expression(path, value)
      return
    end
    local op = mapping(value) and next(value)
    if (op ~= "and" and op ~= "or" and op ~= "not") or next(value, op) then
      report(path, "expected an expression or exactly one of and, or, not")
      return
    end
    local children = value[op]
    local branch = child(path, op)
    if list(children) then
      for i, entry in ipairs(children) do
        filter(child(branch, i), entry)
      end
    else
      filter(branch, children)
    end
  end

  for _, key in ipairs { "formulas", "summaries", "properties" } do
    if base[key] ~= nil then
      if not mapping(base[key]) then
        report(key, "expected a mapping")
      else
        for name, value in pairs(base[key]) do
          local path = child(key, name)
          if key ~= "properties" then
            expression(path, value)
          elseif not mapping(value) then
            report(path, "expected a mapping, e.g. {displayName: Title}")
          elseif value.displayName ~= nil and not text(value.displayName) then
            report(path .. ".displayName", "expected a non-empty string")
          end
        end
      end
    end
  end
  if base.filters ~= nil then
    filter("filters", base.filters)
  end

  local function property(path, name)
    if not text(name) then
      report(path, "expected a property name")
    elseif vim.startswith(name, "formula.") and not (mapping(base.formulas) and base.formulas[name:sub(9)] ~= nil) then
      report(path, "unknown formula: " .. name)
    end
  end

  local function sort_spec(path, value)
    if not mapping(value) or value.property == nil then
      report(path, "expected a mapping with a property name")
    else
      property(path .. ".property", value.property)
      if value.direction ~= nil and not vim.list_contains({ "ASC", "DESC" }, tostring(value.direction):upper()) then
        report(path .. ".direction", "expected ASC or DESC")
      end
    end
  end

  if not list(base.views) or #base.views == 0 then
    report("views", "expected a non-empty list, e.g. [{type: table}]")
    return diagnostics, expressions
  end
  for i = selected or 1, selected or #base.views do
    local view = base.views[i]
    local path = child("views", i)
    if not mapping(view) then
      report(path, "expected a view mapping, e.g. type: table")
    else
      for _, key in ipairs { "name", "type" } do
        if view[key] ~= nil and not text(view[key]) then
          report(child(path, key), "expected a non-empty string")
        end
      end
      local limit = view.limit
      if limit ~= nil and (type(limit) ~= "number" or limit < 0 or limit % 1 ~= 0) then
        report(path .. ".limit", "expected a non-negative integer")
      end
      if view.filters ~= nil then
        filter(path .. ".filters", view.filters)
      end
      if view.groupBy ~= nil then
        sort_spec(path .. ".groupBy", view.groupBy)
      end
      if view.type == "cards" and view.image ~= nil then
        property(path .. ".image", view.image)
      end
      if view.summaries ~= nil then
        if not mapping(view.summaries) then
          report(path .. ".summaries", "expected a mapping of properties to summary names")
        else
          for name in pairs(view.summaries) do
            property(child(path .. ".summaries", name), name)
          end
        end
      end
      for _, key in ipairs { "order", "sort", "groupOrder" } do
        local entries = view[key]
        local field = child(path, key)
        if entries ~= nil then
          if not list(entries) then
            report(field, "expected a list")
          else
            local seen = {}
            for j, entry in ipairs(entries) do
              if key == "sort" then
                sort_spec(child(field, j), entry)
              elseif key == "order" then
                property(child(field, j), entry)
              elseif type(entry) == "table" then
                report(child(field, j), "expected a scalar group value")
              elseif seen[entry] then
                report(child(field, j), "duplicate group value")
              else
                seen[entry] = true
              end
            end
          end
        end
      end
    end
  end
  return diagnostics, expressions
end

---@param lines string[]
---@param publish fun(diagnostics: table[])
---@return vim.SystemObj?
function M.check(lines, publish)
  local diagnostics, expressions = M.inspect(lines)
  if #expressions == 0 then
    publish(diagnostics)
    return
  end
  local function unavailable(message)
    local item = diagnostic("Expression checks skipped: " .. message, expressions[1].range)
    item.severity = vim.diagnostic.severity.WARN
    diagnostics[#diagnostics + 1] = item
    publish(diagnostics)
  end

  local helper = vim.api.nvim_get_runtime_file("runtime/obsidian-bases-check.mjs", false)[1]
  local node = vim.fn.exepath "node"
  if not helper or node == "" then
    unavailable "check Node.js and the plugin installation with :checkhealth obsidian"
    return
  end
  local sources = {}
  for i, entry in ipairs(expressions) do
    sources[i] = entry.source
  end
  local encoded, input = pcall(vim.json.encode, sources)
  if not encoded or #input > 128 * 1024 or #sources > 256 then
    unavailable "expected at most 256 UTF-8 expressions (128 KiB total)"
    return
  end
  local process = require("obsidian.bases.compat").system(
    { node, "--max-old-space-size=64", helper },
    { stdin = input, timeout = 3000, text = true },
    vim.schedule_wrap(function(result)
      local ok, errors = pcall(vim.json.decode, result.stdout or "")
      if result.code == 124 then
        unavailable "timed out after 3 seconds; simplify complex expressions"
        return
      elseif result.code ~= 0 or not ok or not list(errors) or #errors ~= #expressions then
        unavailable "verify Node.js and obsidian-bases-expression with :checkhealth obsidian"
        return
      end
      for i, message in ipairs(errors) do
        if type(message) == "string" then
          local entry = expressions[i]
          diagnostics[#diagnostics + 1] = diagnostic(entry.path .. ": " .. message, entry.range)
        end
      end
      publish(diagnostics)
    end)
  )
  if not process then
    unavailable "could not start Node.js; run :checkhealth obsidian"
  end
  return process
end

return M
