-- Cross-layer regressions: real files, shared index, Node evaluator, and query model.
local definition = require "obsidian.bases.definition"
local files = require "obsidian.index.files"
local property_types = require "obsidian.properties.types"
local query = require "obsidian.bases.query"
local worker = require "obsidian.bases.worker"
local h = require "tests.helpers"

local eq = MiniTest.expect.equality
local root, original_obsidian
local T = MiniTest.new_set {
  hooks = {
    pre_case = function()
      original_obsidian = Obsidian
      files.clear()
      property_types.clear()
      worker._set_paths(nil)
      root = vim.fn.tempname()
      vim.fn.mkdir(root .. "/.obsidian", "p")
      root = assert(vim.uv.fs_realpath(root))
      Obsidian = {
        dir = root,
        opts = { sync = { config_dir = ".obsidian" }, file = { ignore_filters = {} } },
      }
    end,
    post_case = function()
      worker.stop()
      files.clear()
      property_types.clear()
      vim.fn.delete(root, "rf")
      Obsidian = original_obsidian
    end,
  },
}

local function write(path, lines)
  vim.fn.writefile(lines, root .. "/" .. path)
end

local function evaluate(lines)
  local parsed, err = definition.parse(lines, { identity = "pipeline-test", revision = 1 })
  assert(parsed, err)
  local result
  local instance = query.new(parsed, { vault = root }, function(value)
    if value.status ~= "refreshing" then
      result = value
    end
  end)
  instance:refresh()
  h.wait(function()
    return result ~= nil
  end, { timeout = 5000, desc = "real Bases query result" })
  instance:dispose()
  eq("ready", result.status)
  eq("complete", result.completeness)
  return result
end

T["sorts declared datetimes and date formulas by instant before limiting"] = function()
  write(".obsidian/types.json", { '{"types":{"due":"datetime"}}' })
  local earlier, later = "2026-01-02T00:30:00+02:00", "2026-01-01T23:00:00Z"
  write("Earlier.md", { "---", 'Due: "' .. earlier .. '"', "---" })
  write("Later.md", { "---", 'Due: "' .. later .. '"', "---" })
  for _, property in ipairs { "Due", "note.Due", "formula.instant" } do
    for _, direction in ipairs { "ASC", "DESC" } do
      local result = evaluate {
        "formulas:",
        "  instant: Due",
        "views:",
        "  - type: table",
        "    order: [file.name, Due]",
        "    limit: 1",
        "    sort:",
        "      - property: " .. property,
        "        direction: " .. direction,
      }
      eq(1, #result.rows)
      eq(direction == "ASC" and "Earlier.md" or "Later.md", result.rows[1].file.path)
      -- Normalization must not replace the raw expected value used by editing.
      eq(direction == "ASC" and earlier or later, result.rows[1].note.Due)
      eq(result.rows[1].note.Due, result.rows[1].cells[2])
    end
  end
end

T["keeps equal instants stable and preserves the null sort position"] = function()
  write(".obsidian/types.json", { '{"types":{"due":"date"}}' })
  write("A.md", { "---", 'due: "2026-01-02T00:30:00+02:00"', "---" })
  write("B.md", { "---", 'due: "2026-01-01T22:30:00Z"', "---" })
  write("Missing.md", { "body" })
  write("Null.md", { "---", "due: null", "---" })
  for _, direction in ipairs { "ASC", "DESC" } do
    local result = evaluate {
      "views:",
      "  - type: table",
      "    sort:",
      "      - property: note.due",
      "        direction: " .. direction,
    }
    local paths = vim.tbl_map(function(row)
      return row.file.path
    end, result.rows)
    eq(
      direction == "ASC" and { "A.md", "B.md", "Missing.md", "Null.md" } or { "Missing.md", "Null.md", "A.md", "B.md" },
      paths
    )
  end
end

T["counts internal links without counting external URLs"] = function()
  write("External.md", {
    "[web](https://example.com)",
    "[upper](HTTPS://example.com)",
    "[mail](mailto:reader@example.com)",
    "[app](obsidian://open?vault=Elsewhere)",
    "[network](//example.com/page)",
    "![remote](https://example.com/image.png)",
  })
  write("Internal.md", {
    "[[Missing]]",
    "[existing](Target.md)",
    "![[Missing.png]]",
  })
  write("Target.md", { "no outgoing links" })
  local result = evaluate {
    "filters: file.links.length > 0",
    "formulas:",
    "  links: file.links.length",
    "  embeds: file.embeds.length",
    "views:",
    "  - type: table",
  }
  eq(1, #result.rows)
  local row = result.rows[1]
  eq("Internal.md", row.file.path)
  eq(3, row.formulas.links)
  eq(1, row.formulas.embeds)
  eq("Missing", row.file.links[1].path)
  eq(nil, row.file.links[1].resolvedPath)
  eq("Target.md", row.file.links[2].resolvedPath)
end

T["keeps creation times across metadata changes for notes attachments and context fallbacks"] = function()
  local function milliseconds(time)
    return time.sec * 1000 + math.floor(time.nsec / 1000000)
  end
  local function create_then_change(path)
    write(path, { "content" })
    -- Ensure a metadata change occurs after creation on filesystems exposing
    -- birth time. The portable fallback is covered separately in test_fs.lua.
    vim.wait(25, function()
      return false
    end)
    assert(vim.uv.fs_chmod(root .. "/" .. path, 384))
    local stat = assert(vim.uv.fs_stat(root .. "/" .. path))
    local born = stat.birthtime
    local created = born and (born.sec ~= 0 or born.nsec ~= 0) and born or stat.ctime
    return milliseconds(created), milliseconds(stat.mtime)
  end
  local created, modified = {}, {}
  for _, path in ipairs { "Note.md", "Attachment.bin" } do
    created[path], modified[path] = create_then_change(path)
  end
  local result = evaluate {
    "formulas:",
    "  created: 'file.ctime.format(\"x\")'",
    "views:",
    "  - type: table",
  }
  eq(2, #result.rows)
  for _, row in ipairs(result.rows) do
    eq(created[row.file.path], row.file.ctime)
    eq(modified[row.file.path], row.file.mtime)
    eq(created[row.file.path], tonumber(row.formulas.created))
  end
  -- These files are created after the cached index snapshot, so context_file
  -- must use its Markdown and generic-file fallback paths, not indexed rows.
  for _, path in ipairs { "Context.md", "Context.base" } do
    local expected = create_then_change(path)
    local context = require("obsidian.bases.source").context_file(root .. "/" .. path, { vault = root })
    eq(expected, context.ctime)
  end
end

T["shares only equivalent in-flight snapshots, with independent subscribers"] = function()
  write("A.md", { "---", "rank: 1", "---" })
  local def = assert(definition.parse { "views:", "  - type: table", "    order: [rank]" })
  local evaluate = worker.evaluate
  local requests, results = {}, {}
  local function start(name, context)
    local q = query.new(def, { vault = root, path = context }, function(r)
      results[name] = r.status
    end)
    q:refresh()
    return q
  end
  worker.evaluate = function(params, cb)
    local request = { params = params, callback = cb, cancelled = false }
    requests[#requests + 1] = request
    return function()
      request.cancelled = true
    end
  end
  local ok, err = pcall(function()
    local first = start "first"
    local second = start "second"
    h.wait(function()
      return #requests > 0
    end)
    eq(1, #requests)
    eq(nil, requests[1].params.rows[1].cache)
    eq(nil, requests[1].params.rows[1].revision)
    eq(nil, requests[1].params.rows[1].path)
    eq(1, requests[1].params.rows[1].note.rank)
    local pinned = start("pinned", root .. "/A.md")
    eq(2, #requests)
    first:dispose()
    eq(false, requests[1].cancelled)
    requests[1].callback { state = "current", matches = { { index = 0 } } }
    eq("refreshing", results.first)
    eq("ready", results.second)
    eq("note", second.current.rows[1].cache.kind)
    pinned:dispose()
    eq(true, requests[2].cancelled)
    second:dispose()
  end)
  worker.evaluate = evaluate
  assert(ok, err)
end

T["does not reuse a prepared snapshot after a watched change or a buffer edit"] = function()
  write("Step.md", { "---", "rank: 1", "---" })
  local path = root .. "/Step.md"
  local function rank()
    return evaluate({ "views:", "  - type: table" }).rows[1].note.rank
  end
  eq(1, rank())
  write("Step.md", { "---", "rank: 2", "---" })
  require("obsidian.lsp.watchfiles").handle { { type = "changed", path = path } }
  eq(2, rank())
  local buf = vim.fn.bufadd(path)
  vim.fn.bufload(buf)
  for n = 3, 4 do
    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "rank: " .. n })
    eq(n, rank())
  end
  vim.api.nvim_buf_delete(buf, { force = true })
  eq(2, rank())
end

T["formats timestamps only for display and summarizes typed values after limiting"] = function()
  write("A.md", { "---", "amount: 5", "done: true", "category: x", "---" })
  write("B.md", { "---", "amount: 0", "done: false", "category: x", "---" })
  write("C.md", { "---", "amount: 99", "done: true", "category: y", "---" })
  local result = evaluate {
    "formulas:",
    "  double: amount * 2",
    "views:",
    "  - type: table",
    "    limit: 2",
    "    order: [file.name, file.mtime, amount, formula.double, done, category]",
    "    summaries:",
    "      amount: Sum",
    "      done: Checked",
    "      category: Unique",
    "      formula.double: Average",
    "      file.name: Filled",
    "      file.mtime: Earliest",
  }
  local first = result.rows[1]
  eq("number", type(first.file.mtime))
  local stamp = os.date("%Y-%m-%d %H:%M", math.floor(first.file.mtime / 1000))
  eq(stamp, first.cells[2])
  eq({ "Filled: 2", "Earliest: " .. stamp, "Sum: 5", "Average: 5", "Checked: 1", "Unique: 1" }, result.summary_cells)
end

T["resolves same-spelling wiki properties and Markdown links to their sibling"] = function()
  vim.fn.mkdir(root .. "/Nested")
  write("Target.md", { "root" })
  write("Nested/Target.md", { "sibling" })
  write("Nested/Source.md", { "---", 'owner: "[[Target.md]]"', "---", "[sibling](Target.md)" })
  local result = evaluate {
    [[filters: 'file.name == "Source"']],
    "formulas:",
    "  jump: owner",
    "  path: owner.asFile().path",
    "views:",
    "  - type: table",
    "    order: [formula.jump, formula.path]",
  }
  local row = result.rows[1]
  eq("Nested/Target.md", row.formulas.path)
  eq("Nested/Target.md", row.formula_links["formula.jump"].targets[1].path)
end

T["indexed and computed links follow an exact Markdown path before alternate extensions"] = function()
  vim.fn.mkdir(root .. "/Nested")
  write("A.md", { "root" })
  write("Nested/A.qmd", { "sibling" })
  write("Nested/Source.md", { "[[A]] [[A.qmd]]" })
  local result = evaluate {
    [[filters: 'file.name == "Source"']],
    "formulas:",
    [[  resolved: 'link("A").asFile().path']],
    [[  sibling: 'link("./A").asFile().path']],
    "views: [{type: table, order: [formula.resolved, formula.sibling]}]",
  }
  eq({ "A.md", "Nested/A.qmd" }, result.rows[1].cells)
  eq("A.md", result.rows[1].file.links[1].resolvedPath)
  eq("Nested/A.qmd", result.rows[1].file.links[2].resolvedPath)
end

T["computed links use folded exact paths before aliases and never invent attachment stems"] = function()
  vim.fn.mkdir(root .. "/Nested")
  write("target.md", { "root" })
  write("Nested/Target.md", { "sibling" })
  write("Cover.png", { "attachment" })
  write("Nested/Source.md", { "[[Target]]", "[[Cover]]" })
  local result = evaluate {
    [[filters: 'file.name == "Source"']],
    "formulas:",
    [[  jump: 'link("Target")']],
    [[  match: 'file.hasLink("Target")']],
    [[  absent: 'link("Cover").asFile() == null']],
    [[  cover: 'link("Cover.png").asFile().path']],
    [[  sibling: 'link("./Target").asFile().path']],
    [[  root: 'link("/Target").asFile().path']],
    [[  known: 'file("/target.md").asLink("Root")']],
    [[  roundtrip: 'formula.known.asFile().path']],
    "views:",
    "  - type: table",
    "    order: [formula.match, formula.absent, formula.cover, formula.sibling, formula.root, formula.jump, formula.known, formula.roundtrip]",
  }
  local row = result.rows[1]
  eq({ "true", "true", "Cover.png", "Nested/Target.md", "target.md", "Target", "Root", "target.md" }, row.cells)
  eq("target.md", row.formula_links["formula.known"].targets[1].path)
  eq("Nested/Target.md", row.formula_links["formula.jump"].targets[1].path)
end

T["hasLink respects the index even when a relative target looks like another root file"] = function()
  vim.fn.mkdir(root .. "/Nested")
  write("Target.md", { "root" })
  write("Nested/Target.md", { "sibling" })
  write("Nested/Source.md", { "[sibling](Target.md)", "[missing](/Source.md)" })
  local result = evaluate {
    [[filters: 'file.name == "Source"']],
    "formulas:",
    [[  root: 'file.hasLink(file("/Target.md"))']],
    [[  sibling: 'file.hasLink(file("Nested/Target.md"))']],
    [[  missing: 'file.links[1].asFile() == null']],
    [[  self: 'file.hasLink(file)']],
    "views:",
    "  - type: table",
    "    order: [formula.root, formula.sibling, formula.missing, formula.self]",
  }
  eq({ "false", "true", "true", "false" }, result.rows[1].cells)
end

T["uses typed custom summaries after limiting and excluding hidden groups"] = function()
  write(".obsidian/types.json", { '{"types":{"due":"date"}}' })
  for i, hours in ipairs { 1, 999, 4, 100 } do
    write(i .. ".md", {
      "---",
      "hours: " .. hours,
      "due: 2025-12-01",
      "done: " .. tostring(i == 1),
      "category: " .. (i == 2 and "hidden" or "active"),
      "---",
    })
  end
  local result = evaluate {
    "summaries:",
    "  AverageHours: values.mean().round(3)",
    "  CountDone: values.filter(value == true).length",
    "  Year: values[0].year",
    "  Unused: invalid(",
    "views:",
    "  - type: table",
    "    limit: 3",
    "    groupBy: {property: category}",
    "    groupOrder: [active]",
    "    order: [hours, done, due, file.name]",
    "    summaries: {hours: AverageHours, done: CountDone, due: Year, file.name: Filled}",
  }
  eq({ "AverageHours: 2.5", "CountDone: 1", "Year: 2025", "Filled: 2" }, result.summary_cells)
end

T["does not turn a YAML block header comment into an outgoing link"] = function()
  write("Source.md", { "---", "summary: | # was [[Ghost]]", "  before", "  # [[Real]]", "---" })
  write("Ghost.md", { "old" })
  write("Real.md", { "new" })
  local result = evaluate { [[filters: 'file.backlinks.length > 0']], "views: [{type: table}]" }
  eq(1, result.matched_count)
  eq("Real.md", result.rows[1].file.path)
end

T["hasProperty distinguishes absent and explicitly empty tag and alias lists"] = function()
  write("None.md", { "#inline" })
  write("Empty.md", { "---", "tags: []", "aliases: []", "---", "#inline" })
  write("Full.md", { "---", "tags: [work]", "aliases: [Book]", "---" })
  local result =
    evaluate { [[filters: 'file.hasProperty("tags") && file.hasProperty("aliases")']], "views: [{type: table}]" }
  eq(2, result.matched_count)
  eq("Empty.md", result.rows[1].file.path)
  eq({}, result.rows[1].file.properties.tags)
  eq({}, result.rows[1].file.properties.aliases)
  eq({ "inline" }, result.rows[1].file.tags)
  eq("Full.md", result.rows[2].file.path)
  local compact = require("obsidian.cache.note").build(root .. "/Empty.md", root)
  eq(nil, compact.properties)
end

T["only follows YAML value links, never comment links or link-shaped keys"] = function()
  write("Source.md", { "---", 'author: "[[B#Heading]]" # was [[C]]', "# [[C]]", "---", "[body](D.md)" })
  for _, path in ipairs { "B.md", "C.md", "D.md" } do
    write(path, { "# Heading" })
  end
  local result = evaluate {
    [[filters: 'file.name == "Source" && file.hasLink("B") && file.hasLink("D") && !file.hasLink("C")']],
    "views: [{type: table, order: [file.links]}]",
  }
  eq(1, result.matched_count)
  eq(2, #result.rows[1].file.links)
  result = evaluate { [[filters: 'file.backlinks.length > 0']], "views: [{type: table}]" }
  eq(2, result.matched_count)
end

return T
