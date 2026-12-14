-- Temporary property filters are data, not generated Base source. This also
-- permits spaces and punctuation in property names and input values.
local M = {}

local operators =
  { "equals", "not equal", "contains", "does not contain", "is empty", "is filled", ">", ">=", "<", "<=" }
local numeric = { [">"] = true, [">="] = true, ["<"] = true, ["<="] = true }

local function label(rule)
  return rule.property .. " " .. rule.operator .. (rule.input and (" " .. rule.input) or "")
end

function M.description(filter)
  return table.concat(vim.tbl_map(label, filter.rules), filter.any and " OR " or " AND ")
end

local function matches(value, rule, display)
  local op = rule.operator
  local empty = value == nil or value == vim.NIL or value == "" or (type(value) == "table" and not next(value))
  if op == "is empty" then
    return empty
  elseif op == "is filled" then
    return not empty
  elseif numeric[op] then
    if type(value) ~= "number" then
      return false
    end
    local number = tonumber(rule.input)
    return (op == ">" and value > number)
      or (op == ">=" and value >= number)
      or (op == "<" and value < number)
      or (op == "<=" and value <= number)
  end
  local text = vim.fn.tolower(display(value))
  local needle = vim.fn.tolower(rule.input)
  if op == "contains" or op == "does not contain" then
    return (text:find(needle, 1, true) ~= nil) == (op == "contains")
  end
  local equal = text == needle
  if type(value) == "number" then
    equal = value == tonumber(rule.input)
  end
  return equal == (op == "equals")
end

function M.apply(rows, filter, value_at, display)
  return vim.tbl_filter(function(row)
    for _, rule in ipairs(filter.rules) do
      local match = matches(value_at(row, rule.property), rule, display)
      if match == filter.any then
        return filter.any
      end
    end
    return not filter.any
  end, rows)
end

-- Generate Base expressions only for the explicit "save as" action. Never
-- interpolate user text as an identifier, operator or unquoted value.
local function reference(property)
  local namespace, key = property:match "^(%w+)%.(.+)$"
  if namespace ~= "formula" and namespace ~= "file" and namespace ~= "note" then
    namespace, key = "note", property
  end
  if key:match "^[%a_$][%w_$]*$" then
    return namespace .. "." .. key
  end
  if namespace ~= "formula" then
    return namespace .. "[" .. vim.json.encode(key) .. "]"
  end
end

local function expression(rule)
  local ref = reference(rule.property)
  if not ref then
    return nil, "cannot safely reference " .. rule.property
  end
  local op = rule.operator
  if op == "is empty" or op == "is filled" then
    return (op == "is filled" and "!" or "") .. ref .. ".isEmpty()"
  end
  -- Temporary rules see epoch milliseconds, not the evaluator's Date.
  if require("obsidian.bases.summary").is_timestamp(rule.property) then
    ref = "number(" .. ref .. ")"
  end
  local number = tonumber(rule.input)
  if number and (math.abs(number) == math.huge or number ~= number) then
    return nil, "expected a finite number"
  end
  if numeric[op] then
    return ('%s.isType("number") && %s %s %s'):format(ref, ref, op, vim.json.encode(number))
  end
  local text = ref .. ".toString().lower()"
  local needle = vim.json.encode(vim.fn.tolower(rule.input))
  if op == "contains" or op == "does not contain" then
    return (op == "contains" and "" or "!") .. text .. ".contains(" .. needle .. ")"
  end
  local equal = text .. " == " .. needle
  if number then
    equal = ('if(%s.isType("number"), %s == %s, %s)'):format(ref, ref, vim.json.encode(number), equal)
  end
  return op == "equals" and equal or "!(" .. equal .. ")"
end

function M.saved_filters(view, filter, search, columns)
  local all = { view.filters }
  if filter then
    local expressions = {}
    for _, rule in ipairs(filter.rules) do
      local source, err = expression(rule)
      if not source then
        return nil, err
      end
      expressions[#expressions + 1] = source
    end
    all[#all + 1] = { [filter.any and "or" or "and"] = expressions }
  end
  if search then
    local terms = { expression { property = "file.path", operator = "contains", input = search } }
    for _, column in ipairs(columns) do
      local source, err = expression { property = column.property, operator = "contains", input = search }
      if not source then
        return nil, err
      end
      terms[#terms + 1] = source
    end
    all[#all + 1] = { ["or"] = terms }
  end
  if #all > 1 then
    return { ["and"] = all }
  end
  return all[1]
end

function M.prompt(current, properties, submit)
  local filter = vim.deepcopy(current or { any = false, rules = {} })
  local choices = {}
  if current then
    choices[#choices + 1] = { label = "Clear rules", clear = true }
    choices[#choices + 1] = { label = filter.any and "Match all rules" or "Match any rule", toggle = true }
    for i, rule in ipairs(filter.rules) do
      choices[#choices + 1] = { label = "Remove: " .. label(rule), remove = i }
    end
  end
  for _, property in ipairs(properties) do
    choices[#choices + 1] = { label = property, property = property }
  end
  vim.ui.select(choices, {
    prompt = "Filter by property:",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    elseif choice.clear then
      filter.rules = {}
    elseif choice.toggle then
      filter.any = not filter.any
    elseif choice.remove then
      table.remove(filter.rules, choice.remove)
    else
      vim.ui.select(operators, { prompt = choice.property .. ":" }, function(operator)
        if not operator then
          return
        end
        local rule = { property = choice.property, operator = operator }
        table.insert(filter.rules, rule)
        if operator == "is empty" or operator == "is filled" then
          submit(filter)
          return
        end
        vim.ui.input({ prompt = label(rule) .. ": " }, function(input)
          if input == nil then
            return
          end
          if numeric[operator] and not tonumber(input) then
            vim.notify("Bases: a numeric comparison needs a number", vim.log.levels.WARN)
            return
          end
          rule.input = input
          submit(filter)
        end)
      end)
      return
    end
    submit(filter)
  end)
end

return M
