local validation = require "obsidian.bases.validation"
local eq = MiniTest.expect.equality
local T = MiniTest.new_set()

T["validates Base shapes without rejecting plugin-specific views and options"] = function()
  local diagnostics, expressions = validation.inspect {
    "formulas: {total: 'note.cost * 2'}",
    "properties: {formula.total: {displayName: Amount}}",
    "views:",
    "  - type: custom",
    "    extra: keep",
    "    groupBy: {property: note.status, direction: asc}",
    "    groupOrder: [todo, done, null]",
    "    order: [file.name, formula.total]",
  }
  eq({}, diagnostics)
  eq("note.cost * 2", expressions[1].source)
end

T["reports the bad field for invalid schema and malformed YAML"] = function()
  for _, case in ipairs {
    { { "views: []" }, 0, "non-empty list" },
    { { "views: [{type: table}, bad]" }, 0, "views[2]" },
    { { "views:", "  - type: table", "    limit: -1" }, 2, "views[1].limit" },
    { { "views:", "  - type: table", "    order: [x" }, 2, "missing closing ]" },
    { { "views:", "  - type: table", "    order: [x, 1]" }, 2, "order[2]" },
    { { "views:", "  - type: table", "    sort: [file.name]" }, 2, "sort[1]" },
    { { "views:", "  - type: table", "    groupBy: done" }, 2, "groupBy" },
    { { "views:", "  - type: table", "    type: list", "    name: Title" }, 2, "duplicate key" },
    { { "views: [{type: table}]", "filters: {all: yes}" }, 1, "and, or, not" },
    { { "views: [{type: table}]", "formulas: [bad]" }, 1, "mapping" },
    { { "views: [{type: table}]", "formulas: {foo: false}" }, 1, "formulas.foo" },
    { { "views: [{type: table}]", "properties: {status: foo}" }, 1, "properties.status" },
  } do
    local items = validation.inspect(case[1])
    eq(1, #items)
    eq(case[2], items[1].lnum)
    eq(true, items[1].message:find(case[3], 1, true) ~= nil)
  end
end

T["oversized expression batches warn without starting a process"] = function()
  local diagnostics
  local process = validation.check({ "views: [{type: table}]", "filters: " .. ("x"):rep(128 * 1024) }, function(items)
    diagnostics = items
  end)
  eq(nil, process)
  eq(1, #diagnostics)
  eq(vim.diagnostic.severity.WARN, diagnostics[1].severity)
  eq(true, diagnostics[1].message:find("128 KiB", 1, true) ~= nil)
end

T["checks typed manual groups and formula references only in the selected view"] = function()
  local parse = require("obsidian.bases.definition").parse
  for _, pair in ipairs { "open, open", "false, false", "null, null", "1, 1" } do
    local lines = { "views:", "  - groupOrder: [" .. pair .. "]", "  - groupOrder: [1, '1', false, null]" }
    local errors = validation.inspect(lines)
    eq(1, #errors)
    eq("views[1].groupOrder[2]: duplicate group value", errors[1].message)
    eq(errors, parse(lines).diagnostics)
    eq({}, parse(lines, { view = 2 }).diagnostics)
  end
  local lines = { "views:", "  - order: [formula.no_such_formula]", "  - name: Good" }
  eq("views[1].order[1]: unknown formula: formula.no_such_formula", validation.inspect(lines)[1].message)
  eq({}, parse(lines, { view = "Good" }).diagnostics)
end

return T
