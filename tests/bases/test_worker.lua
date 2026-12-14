local worker = require "obsidian.bases.worker"

local eq = MiniTest.expect.equality
local T = MiniTest.new_set {
  hooks = {
    pre_case = function()
      worker._set_paths(nil)
    end,
    post_case = function()
      worker._set_paths(nil)
    end,
  },
}

local function evaluate(params, timeout)
  local done, result, err = false, nil, nil
  worker.evaluate(params, function(value, failure)
    result, err, done = value, failure, true
  end)
  eq(
    true,
    vim.wait(timeout or 3000, function()
      return done
    end, 10)
  )
  return result, err
end

local function fixture_paths(timeout)
  local fixture = vim.fs.joinpath(vim.uv.cwd(), "tests", "fixtures", "bases-worker-control.mjs")
  return {
    node = vim.fn.exepath "node",
    worker = fixture,
    dependency = fixture,
    request_timeout = timeout,
  }
end

local rows = {
  {
    note = { status = "active", priority = 2 },
    file = { path = "Projects/One.md", folder = "Projects", name = "One" },
  },
  {
    note = { status = "done", priority = 1 },
    file = { path = "Archive/Two.md", folder = "Archive", name = "Two" },
  },
}

T["evaluates structured filters without JavaScript eval"] = function()
  local result, err = evaluate {
    global_filter = { ["and"] = { 'status == "active"', "priority >= 2" } },
    rows = rows,
  }
  eq(nil, err)
  eq("current", result.state)
  eq(
    { 0 },
    vim.tbl_map(function(match)
      return match.index
    end, result.matches)
  )
end

T["rejects malformed filters once at the offending path before matching rows"] = function()
  for _, key in ipairs { "global_filter", "view_filter" } do
    for _, case in ipairs {
      { { all = { "true" } }, "all" },
      { { ["and"] = { "true" }, extra = "true" }, "extra" },
      { { ["and"] = "true", ["or"] = "false" }, "or" },
      { { "true" }, key },
      { vim.NIL, key },
      { vim.empty_dict(), key },
      { { ["not"] = vim.NIL }, ".not" },
      { { ["or"] = { "true", vim.NIL } }, ".or[2]" },
      { { ["or"] = { "true", { ["not"] = { { any = "false" } } } } }, ".or[2].not[1]" },
      { { ["and"] = { { "true" } } }, ".and[1]" },
      { { ["and"] = { "   " } }, ".and[1]" },
      { { ["and"] = { false } }, ".and[1]" },
      { { ["and"] = { { type = "Literal", value = true } } }, ".and[1]" },
    } do
      local result, err = evaluate { [key] = case[1], rows = rows }
      eq(nil, err)
      eq("unsupported", result.state)
      eq({}, result.matches)
      eq(1, #result.diagnostics)
      local diagnostic = result.diagnostics[1]
      eq("invalid-filter", diagnostic.code)
      eq(1, diagnostic.message:find(key, 1, true))
      eq(true, diagnostic.message:find(case[2], 1, true) ~= nil)
    end
  end
end

T["combines nested global and view filters without evaluating skipped leaves"] = function()
  local result, err = evaluate {
    rows = rows,
    global_filter = { ["not"] = { ["or"] = { 'status == "done"', "priority < 1" } } },
    view_filter = { ["and"] = { 'status == "active"', { ["or"] = { "priority == 2", "nonexistentFunction()" } } } },
  }
  eq(nil, err)
  eq("current", result.state)
  eq(1, #result.matches)
  eq(0, result.matches[1].index)
end

T["reuses vault context without changing row-local formulas or file properties"] = function()
  local result, err = evaluate {
    global_filter = 'file.properties.status == "active" && formula.score == 4',
    formulas = { score = "priority * 2" },
    rows = rows,
  }
  eq(nil, err)
  eq("current", result.state)
  eq(0, result.matches[1].index)
  eq(4, result.matches[1].formulas.score)
end

T["keeps successful formulas when another view needs a narrower filter"] = function()
  local params = {
    rows = {
      { note = { author = "[[Writer]]" }, file = { path = "Book.md" } },
      { file = { path = "Writer.md" } },
    },
    formulas = {
      target = "author.asFile()",
      byline = "formula.target.name",
      path = "file.path",
    },
    view_properties = { "file.path" },
  }
  local result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq({}, result.diagnostics)
  eq({ target = "Writer.md", byline = "Writer", path = "Book.md" }, result.matches[1].formulas)
  eq({ path = "Writer.md" }, result.matches[2].formulas)

  params.view_properties = { "formula.byline" }
  result, err = evaluate(params)
  eq(nil, err)
  eq("unsupported", result.state)
  eq({}, result.matches)
  eq(1, #result.diagnostics)
  eq(true, result.diagnostics[1].message:find("Writer.md", 1, true) ~= nil)

  params.view_filter = "author != null"
  result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq(1, #result.matches)
  eq("Writer", result.matches[1].formulas.byline)
end

T["fails on reached formula dependencies but not short-circuited ones"] = function()
  for _, broken in ipairs { "!nonexistentFunction()", "priority ==", "formula.indirect" } do
    local params = {
      rows = rows,
      formulas = {
        broken = broken,
        indirect = "!formula.broken",
        safe = "if(true, priority, formula.indirect)",
      },
      view_properties = { "formula.safe" },
      global_filter = { ["or"] = { "true", "formula.indirect" } },
      view_filter = "priority > 0 || formula.broken",
    }
    local result, err = evaluate(params)
    eq(nil, err)
    eq("current", result.state)
    eq({}, result.diagnostics)
    eq({ safe = 2 }, result.matches[1].formulas)
    eq({ safe = 1 }, result.matches[2].formulas)

    for _, required in ipairs {
      { view_properties = { "formula.broken" } },
      { view_properties = { "formula.indirect" } },
      { view_properties = {}, global_filter = "formula.indirect || true" },
      { view_filter = { ["not"] = { "formula.indirect" } } },
    } do
      result, err = evaluate(vim.tbl_extend("force", params, required))
      eq(nil, err)
      eq("unsupported", result.state)
      eq({}, result.matches)
      eq(true, #result.diagnostics > 0)
    end

    params.view_properties = nil
    result, err = evaluate(params)
    eq(nil, err)
    eq("unsupported", result.state)
    eq({}, result.matches)
  end
end

T["uses declared property types during evaluation"] = function()
  local result, err = evaluate {
    global_filter = 'due < date("2026-02-01")',
    property_types = { due = "date" },
    rows = {
      {
        note = { due = "2026-01-02" },
        file = { path = "One.md", name = "One" },
      },
    },
  }
  eq(nil, err)
  eq("current", result.state)
  eq(0, result.matches[1].index)
end

T["resolves declared type names case-insensitively with exact-match precedence"] = function()
  local params = {
    property_types = { due = "date", meeting = "date" },
    rows = { { note = { Due = "2026-01-02", MEETING = "2026-01-02T03:04:05" }, file = { path = "Note.md" } } },
    global_filter = "Due.year == 2026 && MEETING.hour == 3",
    formulas = { due = "Due", missing = "due == null" },
  }
  local result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq(1, #result.matches)
  eq({ due = "2026-01-02", missing = true }, result.matches[1].formulas)

  params.property_types.Due = "string"
  params.global_filter = 'Due.isType("string") && MEETING.hour == 3'
  result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq(1, #result.matches)

  params.property_types.Due = nil
  params.rows[1].note.Due = vim.NIL
  params.global_filter = "Due == null"
  result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq(vim.NIL, result.matches[1].formulas.due)
end

T["shares declared types across note file foreign and pinned properties"] = function()
  local properties = {
    Due = "2026-11-15",
    MEETING = "2026-11-15T03:04:05",
    empty = vim.NIL,
    literal = "2026-11-15",
    related = "[[Target]]",
  }
  local formulas = {}
  for name, receiver in pairs {
    note = "note",
    file = "file.properties",
    foreign = 'file("Other.md").properties',
    pinned = "this.file.properties",
  } do
    formulas[name .. "_date"] = receiver .. ".Due.year"
    formulas[name .. "_datetime"] = receiver .. ".MEETING.hour"
    formulas[name .. "_empty"] = receiver .. ".empty == null"
    formulas[name .. "_missing"] = receiver .. ".missing == null"
    formulas[name .. "_text"] = receiver .. '.literal.isType("string")'
    formulas[name .. "_link"] = receiver .. ".related.asFile().path"
  end
  local result, err = evaluate {
    property_types = { due = "date", meeting = "date", empty = "date", missing = "date", literal = "string" },
    rows = {
      { note = properties, file = { path = "Current.md", properties = properties } },
      -- A caller without a separate properties field still gets a typed file context.
      { note = properties, file = { path = "Other.md" } },
      { note = {}, file = { path = "Target.md" } },
    },
    this_file = { path = "Context.md", properties = properties },
    global_filter = 'file.path == "Current.md" && Due == this.file.properties.Due',
    formulas = formulas,
  }
  eq(nil, err)
  eq("current", result.state)
  eq(1, #result.matches)
  for _, name in ipairs { "note", "file", "foreign", "pinned" } do
    local values = result.matches[1].formulas
    eq(2026, values[name .. "_date"])
    eq(3, values[name .. "_datetime"])
    eq(true, values[name .. "_empty"])
    eq(true, values[name .. "_missing"])
    eq(true, values[name .. "_text"])
    eq("Target.md", values[name .. "_link"])
  end
  eq("2026-11-15", properties.Due)
end

T["preserves YAML value types when non-date declarations disagree"] = function()
  local properties = {
    amount = "10",
    checked = "false",
    labels = "one",
    label = 12,
    flag = false,
    amounts = { 1, 2 },
  }
  local original = vim.deepcopy(properties)
  local formulas, expected = {}, {}
  for name, receiver in pairs {
    note = "note",
    file = "file.properties",
    foreign = 'file("Other.md").properties',
    pinned = "this.file.properties",
  } do
    for property, value in pairs(properties) do
      local key = name .. "_" .. property
      formulas[key] = receiver .. "." .. property
      expected[key] = value
    end
    formulas[name .. "_sum"] = receiver .. ".amount + 2"
    expected[name .. "_sum"] = "102"
    formulas[name .. "_converted_sum"] = "number(" .. receiver .. ".amount) + 2"
    expected[name .. "_converted_sum"] = 12
    formulas[name .. "_converted_list"] = "list(" .. receiver .. ".labels)"
    expected[name .. "_converted_list"] = { "one" }
    formulas[name .. "_number"] = receiver .. '.amount.isType("number")'
    expected[name .. "_number"] = false
    formulas[name .. "_boolean"] = receiver .. '.checked.isType("boolean")'
    expected[name .. "_boolean"] = false
    formulas[name .. "_list"] = receiver .. '.labels.isType("list")'
    expected[name .. "_list"] = false
    formulas[name .. "_text"] = receiver .. '.label.isType("string")'
    expected[name .. "_text"] = false
  end
  local result, err = evaluate {
    property_types = {
      amount = "number",
      checked = "boolean",
      labels = "list",
      label = "string",
      flag = "string",
      amounts = "number",
    },
    rows = {
      { note = properties, file = { path = "Current.md", properties = properties } },
      { note = properties, file = { path = "Other.md" } },
    },
    this_file = { path = "Context.md", properties = properties },
    global_filter = 'file.path == "Current.md"',
    formulas = formulas,
  }
  eq(nil, err)
  eq("current", result.state)
  eq(1, #result.matches)
  eq(expected, result.matches[1].formulas)
  eq(original, properties)
end

T["uses each file's own null and case-specific type hints"] = function()
  local result, err = evaluate {
    property_types = { due = "date", Due = "string" },
    rows = {
      { note = { due = vim.NIL }, file = { path = "Empty.md" } },
      { note = { due = "2026-11-15", Due = "2026-11-15" }, file = { path = "Dated.md" } },
    },
    this_file = { path = "Context.md", properties = { due = vim.NIL } },
    global_filter = 'file.path == "Empty.md"',
    formulas = {
      empty = "file.properties.due == null && this.file.properties.due == null",
      foreign = 'file("Dated.md").properties.due.year',
      exact = 'file("Dated.md").properties.Due.isType("string")',
    },
  }
  eq(nil, err)
  eq("current", result.state)
  eq({ empty = true, foreign = 2026, exact = true }, result.matches[1].formulas)
end

T["preserves explicit null and missing declared dates in filters and formulas"] = function()
  local params = {
    property_types = { due = "date", meeting = "date" },
    rows = {
      { note = { due = vim.NIL, meeting = vim.NIL }, file = { path = "Empty.md" } },
      { note = {}, file = { path = "Missing.md" } },
      { note = { due = "2026-01-02", meeting = "2026-01-02T03:04:05" }, file = { path = "Dated.md" } },
    },
    formulas = { due = "due", meeting = "note.meeting", empty = "due == null", present = "!!due" },
  }
  local result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq(3, #result.matches)
  for index = 1, 2 do
    eq({ due = vim.NIL, meeting = vim.NIL, empty = true, present = false }, result.matches[index].formulas)
  end
  eq("2026-01-02", result.matches[3].formulas.due)
  eq("2026-01-02T03:04:05", result.matches[3].formulas.meeting)
  eq(false, result.matches[3].formulas.empty)
  eq(true, result.matches[3].formulas.present)

  params.global_filter = "due == null && meeting == null"
  result, err = evaluate(params)
  eq(nil, err)
  eq("current", result.state)
  eq(
    { 0, 1 },
    vim.tbl_map(function(match)
      return match.index
    end, result.matches)
  )
end

T["recognizes wikilink scalars and list items without changing ordinary values"] = function()
  for _, types in ipairs { {}, { related = "string", mixed = "list" } } do
    local result, err = evaluate {
      property_types = types,
      rows = {
        {
          note = {
            related = "[[B]]",
            mixed = { "[[B|Alias]]", "plain", 3, false, vim.NIL },
            prose = "see [[B]] here",
            bare = "B",
            malformed = "[[B]",
          },
          file = { path = "A.md" },
        },
        { note = {}, file = { path = "B.md", properties = { related = "[[A]]" } } },
      },
      this_file = { path = "Context.md", properties = { related = "[[B]]" } },
      global_filter = 'related == link("B") && mixed.contains(link("B"))',
      formulas = {
        target = "related.asFile().path",
        file_target = "file.properties.related.asFile().path",
        context_target = "this.file.properties.related.asFile().path",
        other_target = 'file("B.md").properties.related.asFile().path',
        link_items = 'mixed.map(value.isType("link"))',
        plain = 'prose.isType("string") && bare.isType("string") && malformed.isType("string")',
        serialized = "mixed",
      },
    }
    eq(nil, err)
    eq("current", result.state)
    eq(1, #result.matches)
    eq(0, result.matches[1].index)
    eq({
      target = "B.md",
      file_target = "B.md",
      context_target = "B.md",
      other_target = "A.md",
      link_items = { true, false, false, false, false },
      plain = true,
      serialized = { "B", "plain", 3, false, vim.NIL },
    }, result.matches[1].formulas)
  end
end

T["resolves exact paths ahead of aliases independently of file order"] = function()
  local candidates = {
    { file = { path = "Target.md" } },
    { file = { path = "Nested/Target.md" } },
    { file = { path = "A/Guide.markdown" } },
    { file = { path = "Z/Guide.qmd" } },
    { file = { path = "Files/Report.qmd" } },
  }
  for _, ordered in ipairs { candidates, vim.fn.reverse(vim.deepcopy(candidates)) } do
    local result, err = evaluate {
      rows = ordered,
      global_filter = 'file.path == "Target.md"',
      formulas = {
        root = 'link("Target.md").asFile().path',
        root_without_extension = 'link("Target").asFile().path',
        nested = 'link("Nested/Target").asFile().path',
        ambiguous = 'link("Guide").asFile() == null',
        explicit_extension = 'link("Guide.qmd").asFile().path',
        unique = 'link("Files/Report").asFile().path',
      },
    }
    eq(nil, err)
    eq("current", result.state)
    eq(1, #result.matches)
    eq({
      root = "Target.md",
      root_without_extension = "Target.md",
      nested = "Nested/Target.md",
      ambiguous = true,
      explicit_extension = "Z/Guide.qmd",
      unique = "Files/Report.qmd",
    }, result.matches[1].formulas)
  end
end

T["pins distinct this.file contexts"] = function()
  local projects = evaluate {
    global_filter = "file.folder == this.file.folder",
    this_file = { path = "Projects/Context.md", folder = "Projects" },
    rows = rows,
  }
  local archive = evaluate {
    global_filter = "file.folder == this.file.folder",
    this_file = { path = "Archive/Context.md", folder = "Archive" },
    rows = rows,
  }
  eq(0, projects.matches[1].index)
  eq(1, archive.matches[1].index)
end

T["matches both this and this.file against links for each pinned note"] = function()
  local candidates = {}
  for _, name in ipairs { "X", "Y" } do
    local author = "[[" .. name .. "|Alias]]"
    candidates[#candidates + 1] = {
      note = { author = author, authors = { author } },
      file = { path = "By " .. name .. ".md", links = { { path = name } } },
    }
    candidates[#candidates + 1] = { file = { path = name .. ".md" } }
  end
  for index, name in ipairs { "X", "Y" } do
    for _, reference in ipairs { "this", "this.file" } do
      local result, err = evaluate {
        rows = candidates,
        this_file = { path = name .. ".md", properties = { title = name } },
        global_filter = "author == " .. reference,
        view_filter = ("authors.contains(%s) && file.hasLink(%s)"):format(reference, reference),
        formulas = {
          reverse = "this == author",
          title = "this.file.properties.title",
          pinned = "this",
          same = "this == this.file",
          literal = '"this"',
        },
      }
      eq(nil, err)
      eq("current", result.state)
      eq(1, #result.matches)
      eq((index - 1) * 2, result.matches[1].index)
      eq(
        { reverse = true, title = name, pinned = name .. ".md", same = true, literal = "this" },
        result.matches[1].formulas
      )
    end
  end
end

T["uses the current file when no containing note is pinned"] = function()
  local result, err = evaluate {
    rows = rows,
    global_filter = "file == this && this.file.properties.status == status",
    formulas = { path = "this.path" },
  }
  eq(nil, err)
  eq("current", result.state)
  eq(2, #result.matches)
  for index, match in ipairs(result.matches) do
    eq(rows[index].file.path, match.formulas.path)
  end
end

T["keeps unsupported evaluation distinct from empty results"] = function()
  local empty = evaluate { global_filter = 'status == "missing"', rows = rows }
  eq("current", empty.state)
  eq(0, #empty.matches)

  local unsupported = evaluate { global_filter = "status ==", rows = rows }
  eq("unsupported", unsupported.state)
  eq(0, #unsupported.matches)
  eq(true, #unsupported.diagnostics > 0)
end

T["rejects runtime errors in expressions structured filters and formulas"] = function()
  for _, params in ipairs {
    { global_filter = "nonexistentFunction()" },
    { global_filter = { ["not"] = { "nonexistentFunction()" } } },
    { global_filter = { ["and"] = { "true", { ["or"] = { "nonexistentFunction()", "true" } } } } },
    { global_filter = "true", view_filter = "nonexistentFunction()" },
    { formulas = { broken = "nonexistentFunction()" } },
    { formulas = { broken = "nonexistentFunction()" }, global_filter = { ["not"] = "formula.broken" } },
  } do
    params.rows = rows
    local result, err = evaluate(params)
    eq(nil, err)
    eq("unsupported", result.state)
    eq({}, result.matches)
    eq("runtime-error", result.diagnostics[1].code)
    eq(true, result.diagnostics[1].message:find("nonexistentFunction", 1, true) ~= nil)
  end
  local recovered, err = evaluate { rows = rows }
  eq(nil, err)
  eq("current", recovered.state)
  eq(2, #recovered.matches)
end

T["rejects evaluated errors before expression operators can coerce them"] = function()
  for _, expression in ipairs {
    "!nonexistentFunction()",
    "true && nonexistentFunction()",
    "nonexistentFunction() || true",
    "nonexistentFunction() && false",
    "if(nonexistentFunction(), true, false)",
    "list(1).filter(!nonexistentFunction())",
  } do
    for _, location in ipairs { "global_filter", "view_filter", "formula" } do
      local params = { rows = rows }
      if location == "formula" then
        params.formulas = { broken = expression, dependent = "!formula.broken" }
      else
        params[location] = expression
      end
      local result, err = evaluate(params)
      eq(nil, err)
      eq("unsupported", result.state)
      eq({}, result.matches)
      eq("runtime-error", result.diagnostics[1].code)
      eq(true, result.diagnostics[1].message:find("nonexistentFunction", 1, true) ~= nil)
    end
  end
end

T["does not evaluate short-circuited expression branches"] = function()
  for _, case in ipairs {
    { "false && nonexistentFunction()", false },
    { "true || nonexistentFunction()", true },
    { "if(true, true, nonexistentFunction())", true },
    { "if(false, nonexistentFunction(), false)", false },
    { "[].filter(nonexistentFunction()).isEmpty()", true },
  } do
    local result, err = evaluate { rows = rows, global_filter = case[1] }
    eq(nil, err)
    eq("current", result.state)
    eq({}, result.diagnostics)
    eq(case[2] and 2 or 0, #result.matches)
    result, err = evaluate { rows = rows, formulas = { safe = case[1] } }
    eq(nil, err)
    eq("current", result.state)
    eq({}, result.diagnostics)
    eq(case[2], result.matches[1].formulas.safe)
  end
  -- A row with an evaluated error must not make later requests fail.
  local result, err = evaluate { rows = rows, global_filter = "true" }
  eq(nil, err)
  eq("current", result.state)
  eq(2, #result.matches)
end

T["preserves structured-filter short circuiting around unused errors"] = function()
  for _, filter in ipairs {
    { ["and"] = { "false", "nonexistentFunction()" } },
    { ["not"] = { "false", "nonexistentFunction()" } },
    { ["or"] = { "true", "nonexistentFunction()" } },
  } do
    local result, err = evaluate { global_filter = filter, rows = rows }
    eq(nil, err)
    eq("current", result.state)
    eq({}, result.diagnostics)
    eq(filter["and"] and 0 or 2, #result.matches)
  end
end

T["reports a missing evaluator runtime"] = function()
  worker._set_paths {
    node = "/missing/node",
    worker = "/missing/worker.mjs",
    dependency = "/missing/package.json",
  }
  local status = worker.status()
  eq(false, status.available)
  eq("missing_runtime", status.error.kind)
end

T["cancels delayed callbacks and ignores late responses"] = function()
  worker._set_paths(fixture_paths(500))
  local keeper, keeper_err, calls
  worker.evaluate({ fixture = "delay", delay = 120 }, function(result, err)
    keeper, keeper_err = result, err
  end)
  local cancel = worker.evaluate({ fixture = "delay", delay = 50 }, function()
    calls = (calls or 0) + 1
  end)
  cancel()

  eq(
    true,
    vim.wait(1000, function()
      return keeper ~= nil or keeper_err ~= nil
    end, 10)
  )
  eq(nil, keeper_err)
  eq("delay", keeper.fixture)
  eq(nil, calls)

  local result, err = evaluate { fixture = "recovered" }
  eq(nil, err)
  eq("recovered", result.fixture)
end

T["cancelling the only blocked request restarts the worker"] = function()
  worker._set_paths(fixture_paths(1000))
  local calls = 0
  local cancel = worker.evaluate({ fixture = "hang" }, function()
    calls = calls + 1
  end)
  cancel()

  local result, err = evaluate({ fixture = "recovered" }, 2000)
  eq(nil, err)
  eq("recovered", result.fixture)
  eq(0, calls)
end

T["times out a blocked worker, fails queued work, and recovers"] = function()
  worker._set_paths(fixture_paths(500))
  local completed = {}
  worker.evaluate({ fixture = "hang" }, function(_, err)
    completed.hang = err
  end)
  worker.evaluate({ fixture = "queued" }, function(_, err)
    completed.queued = err
  end)

  eq(
    true,
    vim.wait(2000, function()
      return completed.hang ~= nil and completed.queued ~= nil
    end, 10)
  )
  eq("timeout", completed.hang.kind)
  eq(true, completed.hang.message:find("500ms", 1, true) ~= nil)
  eq("worker_failure", completed.queued.kind)
  eq(true, completed.queued.message:find("restarted", 1, true) ~= nil)

  local result, err = evaluate({ fixture = "recovered" }, 2000)
  eq(nil, err)
  eq("recovered", result.fixture)
end

T["cleans up after worker crashes and starts a replacement"] = function()
  worker._set_paths(fixture_paths(1000))
  local _, crash = evaluate({ fixture = "crash" }, 2000)
  eq("worker_failure", crash.kind)
  eq(true, crash.message:find("code 7", 1, true) ~= nil)
  eq(true, crash.message:find("controlled fixture crash", 1, true) ~= nil)

  local result, err = evaluate({ fixture = "recovered" }, 2000)
  eq(nil, err)
  eq("recovered", result.fixture)
end

T["stopping fails active requests without reviving cancelled callbacks"] = function()
  worker._set_paths(fixture_paths(1000))
  local stopped, cancelled_calls
  worker.evaluate({ fixture = "delay", delay = 500 }, function(_, err)
    stopped = err
  end)
  local cancel = worker.evaluate({ fixture = "delay", delay = 500 }, function()
    cancelled_calls = (cancelled_calls or 0) + 1
  end)
  cancel()
  worker.stop()

  eq(
    true,
    vim.wait(1000, function()
      return stopped ~= nil
    end, 10)
  )
  eq("worker_failure", stopped.kind)
  eq("Bases evaluator stopped", stopped.message)
  vim.wait(50, function()
    return cancelled_calls ~= nil
  end, 10)
  eq(nil, cancelled_calls)
end

T["shares only the current normalized snapshot and rehydrates after restart"] = function()
  local encode, sent = vim.json.encode, {}
  vim.json.encode = function(value, ...)
    if type(value) == "table" and value.method == "evaluate" then
      sent[#sent + 1] = value.params
    end
    return encode(value, ...)
  end
  local ok, err = pcall(function()
    local params = {
      rows = { { file = { path = "A.md" }, note = { due = "2026-01-01" } } },
      indexed_links = true,
      formulas = { typed = 'due.isType("date")', here = "this.file.name" },
      this_file = { path = "First.md" },
      property_types = {},
    }
    local function run()
      local result, failure = evaluate(params)
      eq(nil, failure)
      return result.matches[1].formulas
    end
    eq({ typed = false, here = "First" }, run())
    params.this_file = { path = "Next.md" }
    eq({ typed = false, here = "Next" }, run())
    eq(sent[1].snapshot_id, sent[2].snapshot_id)
    eq(nil, sent[2].rows)
    params.property_types.due = "date"
    eq(true, run().typed)
    params.rows = vim.deepcopy(params.rows)
    eq(true, run().typed)
    worker.stop()
    eq(true, run().typed)
    for _, i in ipairs { 1, 3, 4, 5 } do
      eq(true, sent[i].rows ~= nil and sent[i].snapshot_id ~= nil)
    end
  end)
  vim.json.encode = encode
  assert(ok, err)
end

T["rejects stale and misordered patches without partially updating the snapshot"] = function()
  local function request(id, params)
    params.snapshot_kind = "ordinary"
    params.snapshot_id = id
    params.formulas = { priority = "priority" }
    return evaluate(params)
  end
  local initial = request(1, { rows = rows })
  eq(2, initial.matches[1].formulas.priority)
  local changed = vim.deepcopy(rows)
  changed[1].note.priority = 3
  changed[2].note.priority = 4
  local _, stale = request(2, { rows = changed, row_indices = { 0, 1 }, base_snapshot_id = 0 })
  eq("Stale vault snapshot patch", stale.message)
  local _, duplicate = request(2, { rows = changed, row_indices = { 0, 0 }, base_snapshot_id = 1 })
  eq("Vault snapshot row mismatch", duplicate.message)
  local wrong = { changed[1], changed[1] }
  local _, mismatch = request(2, { rows = wrong, row_indices = { 0, 1 }, base_snapshot_id = 1 })
  eq("Vault snapshot row mismatch", mismatch.message)
  eq(2, request(1, {}).matches[1].formulas.priority)
  eq(3, request(2, { rows = changed, row_indices = { 0, 1 }, base_snapshot_id = 1 }).matches[1].formulas.priority)
  local _, retired = request(1, {})
  eq("Unknown vault snapshot", retired.message)
end

T["queues typed row replacements against the last sent version without waiting for replies"] = function()
  local responses = {}
  local links = {}
  for n = 1, 3 do
    local current = {
      { file = { path = "A.md", links = links }, note = { due = ("202%d-01-01"):format(n) } },
    }
    worker.evaluate({
      rows = current,
      indexed_links = true,
      property_types = { due = "date" },
      formulas = { year = "due.year", foreign = 'file("A.md").properties.due.year' },
    }, function(result, failure)
      responses[n] = result or failure
    end)
  end
  require("tests.helpers").wait(function()
    return vim.tbl_count(responses) == 3
  end, { desc = "queued snapshot results" })
  for n, result in ipairs(responses) do
    eq("current", result.state)
    eq({ year = 2020 + n, foreign = 2020 + n }, result.matches[1].formulas)
  end
end

T["partial cells cannot mask syntax errors in reached dependencies"] = function()
  local params = {
    rows = rows,
    view_only = true,
    view_properties = { "formula.display" },
    optional_formulas = { "formula.display" },
    formulas = { broken = "1 +", display = "if(false, formula.broken, 42)" },
  }
  eq("current", evaluate(params).state)
  for _, name in ipairs { "broken", "missing" } do
    params.formulas.display = "formula." .. name
    local result = evaluate(params)
    eq("unsupported", result.state)
    eq(true, result.diagnostics[1].message:find(name, 1, true) ~= nil)
  end
end

T["errors on reached references to undefined formulas, including in filters"] = function()
  local result =
    evaluate { rows = rows, global_filter = "formula.missing == null", view_only = true, view_properties = {} }
  eq("unsupported", result.state)
  eq(true, result.diagnostics[1].message:find("Unknown formula: missing", 1, true) ~= nil)
end

return T
