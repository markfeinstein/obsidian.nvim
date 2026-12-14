-- Table summaries use typed values, never the formatted or clipped cells.
local M = {}

function M.is_timestamp(property)
  return property == "file.mtime" or property == "file.ctime"
end

function M.datetime(milliseconds, format)
  local time = math.floor(milliseconds / 1000)
  local ok, formatted = pcall(require("obsidian.date").format, time, format or "%Y-%m-%d %H:%M")
  if ok and type(formatted) == "string" then
    return formatted
  end
  return os.date("%Y-%m-%d %H:%M", time)
end

local function empty(value)
  return value == nil or value == vim.NIL or value == "" or (type(value) == "table" and not next(value))
end

local numeric = { Sum = true, Average = true, Min = true, Max = true, Median = true, Range = true, Stddev = true }
local counts = { Checked = true, Unchecked = true, Empty = true, Filled = true, Unique = true }

local function aggregate(rows, property, name, value_at, date_format)
  if not counts[name] and not numeric[name] and name ~= "Earliest" and name ~= "Latest" then
    return nil
  end
  local n, total, mean, squares = 0, 0, 0, 0
  local low, high, dates
  local seen, numbers = {}, {}
  for _, row in ipairs(rows) do
    local value = value_at(row, property)
    local date = row.sort_keys and row.sort_keys[property]
    if M.is_timestamp(property) then
      date = value
    end
    if counts[name] then
      if name == "Unique" then
        if not empty(value) then
          local key = vim.json.encode(date or value)
          if not seen[key] then
            seen[key] = true
            n = n + 1
          end
        end
      elseif
        (name == "Checked" and value == true)
        or (name == "Unchecked" and value == false)
        or (name == "Empty" and empty(value))
        or (name == "Filled" and not empty(value))
      then
        n = n + 1
      end
    else
      local x = date or value
      local is_date = date ~= nil
      if
        type(x) == "number"
        and (is_date and (name == "Earliest" or name == "Latest" or name == "Range") or not is_date and numeric[name])
      then
        if dates ~= nil and dates ~= is_date then
          return nil
        end
        dates = is_date
        n = n + 1
        total = total + x
        local delta = x - mean
        mean = mean + delta / n
        squares = squares + delta * (x - mean)
        low = math.min(low or x, x)
        high = math.max(high or x, x)
        if name == "Median" then
          numbers[n] = x
        end
      end
    end
  end
  if counts[name] then
    return n
  elseif name == "Sum" then
    return total
  elseif n == 0 then
    return "—"
  elseif name == "Earliest" or name == "Latest" then
    return M.datetime(name == "Earliest" and low or high, date_format)
  elseif name == "Range" then
    return dates and (("%g s"):format((high - low) / 1000)) or (high - low)
  elseif name == "Median" then
    table.sort(numbers)
    return (numbers[math.ceil(n / 2)] + numbers[math.floor(n / 2) + 1]) / 2
  elseif name == "Stddev" then
    return math.sqrt(squares / n)
  elseif name == "Average" then
    return mean
  end
  return name == "Min" and low or high
end

function M.for_view(view)
  if (not view.type or view.type == "table") and type(view.summaries) == "table" and not vim.islist(view.summaries) then
    return view.summaries
  end
end

local function inputs(rows, property, value_at)
  local items = {}
  for i, row in ipairs(rows) do
    local value = value_at(row, property)
    local date = row.sort_keys and row.sort_keys[property]
    if M.is_timestamp(property) then
      date = value
    end
    items[i] = date and { date = date } or { value = value == nil and vim.NIL or value }
  end
  return items
end

function M.cells(view, columns, rows, groups, diagnostics, value_at, date_format, expressions)
  if view.summaries == nil then
    return
  end
  local summaries = M.for_view(view)
  if not summaries then
    diagnostics[#diagnostics + 1] = "summaries require a table view with a property-to-summary mapping"
    return
  end
  if groups then
    rows = {}
    for _, group in ipairs(groups) do
      vim.list_extend(rows, group.rows)
    end
  end
  local cells, any, jobs = {}, false, {}
  for i, column in ipairs(columns) do
    local name = summaries[column.property]
    cells[i] = ""
    local valid = rows
    if name and vim.startswith(column.property, "formula.") then
      valid = vim.tbl_filter(function(row)
        return not (row.formula_errors and row.formula_errors[column.property])
      end, rows)
    end
    local label = tostring(name) .. (#valid < #rows and " (partial)" or "")
    if type(name) == "string" and expressions and expressions[name] ~= nil then
      jobs[#jobs + 1] = {
        column = i,
        name = label,
        expression = expressions[name],
        values = inputs(valid, column.property, value_at),
      }
    elseif name then
      local value = aggregate(valid, column.property, name, value_at, date_format)
      if value == nil then
        diagnostics[#diagnostics + 1] = ("unsupported summary %q for %s"):format(tostring(name), column.property)
      else
        cells[i] = label .. ": " .. tostring(value)
        any = true
      end
    end
  end
  return any and cells or nil, jobs
end

function M.finish(result, jobs, replies, err)
  for i, job in ipairs(jobs) do
    local reply = replies and replies[i]
    if reply and reply.text then
      result.summary_cells = result.summary_cells or vim.tbl_map(function()
        return ""
      end, result.columns)
      result.summary_cells[job.column] = job.name .. ": " .. reply.text
    else
      local message = err and err.message or reply and reply.error or "no result"
      result.completeness = "partial"
      result.diagnostics[#result.diagnostics + 1] = ("summary %q for %s: %s"):format(
        job.name,
        result.columns[job.column].property,
        message
      )
    end
  end
end

return M
