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
