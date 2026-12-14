local h = require "tests.helpers"
local eq = MiniTest.expect.equality
local T, child = h.child_vault {
  post_case = [[require("obsidian.bases.workspace").close_all()]],
}

local function ready()
  h.child_wait(
    child,
    [[
    local state = require("obsidian.bases.workspace").get(0)
    return state and state.result and state.result.status == "ready"
  ]],
    { timeout = 5000, desc = "ready workspace" }
  )
end

local function open(files)
  local paths = h.child_mock_vault_contents(child, files)
  child.lua [[vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd("Obsidian bases " .. vim.fn.fnameescape(paths["Tasks.base"]))
  ready()
  return paths
end

for _, kind in ipairs { "unrecognized", "kanban", "table" } do
  T["guards against unsafe edits on " .. kind] = function()
    local value = kind == "table" and "[[a, b], [c]]" or "original"
    local paths = open {
      ["Tasks.base"] = ([[filters: 'file.ext == "md"'
views:
  - type: %s
    order: [items]
]]):format(kind),
      ["One.md"] = "---\nitems: " .. value .. "\n---",
    }
    child.lua [[
      prompts = 0
      vim.ui.input = function(opts, cb) prompts = prompts + 1; cb(opts.default) end
      vim.ui.select = function() prompts = prompts + 1 end
    ]]
    child.type_keys "e"
    if kind ~= "table" then
      child.type_keys "t"
    end
    eq(0, child.lua_get "prompts")
    eq("items: " .. value, vim.fn.readfile(paths["One.md"])[2])
  end
end

local tasks = {
  ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: table
    name: Tasks
    order: [status, file.name]
  - type: list
    name: Dashboard
    order: [file.name]
]],
  ["One.md"] = "---\nstatus: open\n---",
}

T["pauses hidden workspaces and applies the latest overlay on return"] = function()
  local paths = open(tasks)
  local workspace = child.api.nvim_get_current_buf()
  child.cmd("edit " .. vim.fn.fnameescape(paths["One.md"]))
  child.lua [[
    local worker = require("obsidian.bases.worker")
    local original = worker.evaluate
    queries = 0
    worker.evaluate = function(...)
      queries = queries + 1
      return original(...)
    end
    for i = 1, 2 do
      vim.api.nvim_buf_set_lines(0, 1, 2, false, { "status: changed" .. i })
      vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0 })
    end
    vim.wait(220)
  ]]
  eq(0, child.lua_get "queries")
  child.cmd("buffer " .. workspace)
  h.child_wait(
    child,
    [[
    local result = require("obsidian.bases.workspace").get(0).result
    return result.status == "ready" and result.rows[1].cells[1] == "changed2"
  ]]
  )
  eq(1, child.lua_get "queries")
end

T["keeps the verified frame stale while the definition cannot be parsed"] = function()
  local paths = open(tasks)
  child.lua(
    [[
    local buf = vim.fn.bufadd(...)
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "views: []" })
    require("obsidian.bases.workspace").refresh(0)
    vim.ui.input = function() error("must not prompt on a stale row") end
  ]],
    { paths["Tasks.base"] }
  )
  child.type_keys "e"
  eq(
    { "invalid", "stale", "open" },
    child.lua [[
    local result = require("obsidian.bases.workspace").get(0).result
    return { result.status, result.freshness, result.rows[1] and result.rows[1].cells[1] }
  ]]
  )
end

T["summary footer is not a result and omits hidden groups"] = function()
  open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: table
    order: [amount]
    groupBy: {property: status}
    groupOrder: [open]
    summaries: {amount: Sum}]],
    ["One.md"] = "---\nstatus: open\namount: 42\n---",
    ["Two.md"] = "---\nstatus: done\namount: 99\n---",
  }
  eq(
    true,
    child.lua [[
    local state = require("obsidian.bases.workspace").get(0)
    local n = vim.api.nvim_buf_line_count(0)
    return vim.api.nvim_buf_get_lines(0, n-1, n, false)[1]:find("Sum: 42",1,true) ~= nil
      and state.line_rows[n] == nil and state.line_paths[n] == nil
  ]]
  )
end

T["temporarily sorts and filters before the saved limit, and resets on view switch"] = function()
  local paths = open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: table
    name: Tasks
    order: [file.name, status]
    limit: 1
  - type: list
    name: All
    order: [file.name]
]],
    ["A.md"] = "---\nstatus: open\n---",
    ["B.md"] = "---\nstatus: waiting\n---",
  }
  local before = vim.fn.readfile(paths["Tasks.base"])
  child.lua [[
    vim.ui.select = function(items, opts, cb)
      if opts.prompt:find("Sort") then
        cb(items[3], 3)
      else
        cb(items[2], 2)
      end
    end
    vim.ui.input = function(_, cb) cb("OpEN") end
  ]]
  local function name()
    return child.lua_get [[require("obsidian.bases.workspace").get(0).result.rows[1].file.name]]
  end
  eq("A", name())
  child.type_keys "s"
  ready()
  eq("B", name())
  child.type_keys "/"
  ready()
  eq("A", name())
  child.type_keys "r"
  ready()
  eq("A", name())
  child.type_keys "v"
  ready()
  eq(
    { "All", 2, "A" },
    child.lua [[
    local result = require("obsidian.bases.workspace").get(0).result
    return { result.view_name, #result.rows, result.rows[1].file.name }
  ]]
  )
  eq(before, vim.fn.readfile(paths["Tasks.base"]))
end

T["switching an embedded view keeps the embedding note pinned"] = function()
  local paths = h.child_mock_vault_contents(child, {
    ["Tasks.base"] = [[filters: 'file.path == this.file.path'
views:
  - type: table
    name: First
  - type: list
    name: Next
]],
    ["Here.md"] = "![[Tasks.base#First]]",
  })
  child.lua [[vim.cmd.runtime "plugin/obsidian.lua"]]
  child.cmd("edit " .. vim.fn.fnameescape(paths["Here.md"]))
  child.cmd "Obsidian bases"
  ready()
  child.lua [[vim.ui.select = function(items, _, cb) cb(items[2], 2) end]]
  child.type_keys "v"
  ready()
  eq(
    { "Next", "Here.md" },
    child.lua [[
    local result = require("obsidian.bases.workspace").get(0).result
    return { result.view_name, result.rows[1].file.path }
  ]]
  )
end

for _, value in ipairs { "[[Folder/Target|Owner]]", "[Owner](Target.md)", '["[[Folder/Target]]"]' } do
  T["opens a link cell instead of the row for " .. value] = function()
    local paths = open {
      ["Tasks.base"] = [[filters: 'file.name == "Task"'
views:
  - type: table
    order: [owner, file.name]
]],
      ["Folder/Task.md"] = "---\nowner: " .. (value:sub(1, 2) == '["' and value or "'" .. value .. "'") .. "\n---",
      ["Folder/Target.md"] = "correct",
      ["Target.md"] = "wrong",
    }
    eq(true, child.lua_get [[vim.fn.maparg("<2-LeftMouse>", "n", false, true).buffer == 1]])
    child.type_keys "<CR>"
    h.child_wait_for_buf_name(child, paths["Folder/Target.md"])
  end
end

T["never follows ambiguous link properties to a guessed file"] = function()
  open {
    ["Tasks.base"] = [[filters: 'file.name == "Task"'
views:
  - type: table
    order: [owner]
]],
    ["Task.md"] = "---\nowner: '[[Target]]'\n---",
    ["A/Target.md"] = "A",
    ["B/Target.md"] = "B",
  }
  local buf = child.api.nvim_get_current_buf()
  child.type_keys "<CR>"
  eq(buf, child.api.nvim_get_current_buf())
end

local board = {
  ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: kanban
    name: Board
    order: [file.name]
    groupBy: {property: note.status}
    groupOrder: [open, closed, null]
]],
  ["One.md"] = "---\nstatus: open # keep\nother: 11\n---\nBody",
}

local function select_card()
  child.lua [[
    local s = require("obsidian.bases.workspace").get(0)
    local card = s.board_cards[1]
    vim.api.nvim_win_set_cursor(0, { card.line, card.col })
    vim.ui.select = function(items, opts, cb)
      assert(#items == 1 and opts.format_item(items[1]) == "closed")
      cb(items[1], 1)
    end
  ]]
end

T["moves a card into an empty column and follows it without saving"] = function()
  local paths = open(board)
  select_card()
  child.type_keys "m"
  h.child_wait(
    child,
    [[
    local s = require("obsidian.bases.workspace").get(0)
    local card = s.board_cards[1]
    return card and card.group_index == 2 and vim.api.nvim_win_get_cursor(0)[2] == card.col
  ]]
  )
  local buf = child.fn.bufnr(paths["One.md"])
  eq({ "---", "status: closed # keep", "other: 11", "---", "Body" }, child.api.nvim_buf_get_lines(buf, 0, -1, false))
  eq(true, child.api.nvim_get_option_value("modified", { buf = buf }))
  eq("status: open # keep", vim.fn.readfile(paths["One.md"])[2])
end

T["refuses moves when the Base changes before a debounced refresh"] = function()
  local paths = open(board)
  local buf = child.fn.bufadd(paths["One.md"])
  child.fn.bufload(buf)
  local tick = child.api.nvim_buf_get_changedtick(buf)
  select_card()
  child.lua [[vim.ui.select = function(items, _, cb) finish_move = function() cb(items[1]) end end]]
  child.type_keys "m"
  local replacement = board["Tasks.base"]:gsub("note.status", "note.priority")
  vim.fn.writefile(vim.split(replacement, "\n", { plain = true }), paths["Tasks.base"])
  child.lua [[finish_move()]]
  eq(tick, child.api.nvim_buf_get_changedtick(buf))
  eq(false, child.api.nvim_get_option_value("modified", { buf = buf }))
  eq("status: open # keep", child.api.nvim_buf_get_lines(buf, 1, 2, false)[1])
end

T["does not move a card after the prompt's source revision changes"] = function()
  local paths = open(board)
  select_card()
  child.lua [[vim.ui.select = function(items, _, cb) finish_move = function() cb(items[1]) end end]]
  child.type_keys "m"
  vim.fn.writefile({ "---", "status: replaced", "---" }, paths["One.md"])
  child.lua [[finish_move()]]
  eq(false, child.lua_get [[vim.iter(vim.api.nvim_list_bufs()):any(function(buf) return vim.bo[buf].modified end)]])
  eq("status: replaced", vim.fn.readfile(paths["One.md"])[2])
end

local function new_note(path)
  child.lua([[local path = ...; vim.ui.input = function(_, cb) cb(path) end]], { path })
  child.type_keys "n"
end

T["does not treat literals as property names in a constant filter"] = function()
  open {
    ["Tasks.base"] = [[filters:
  and:
    - "true == true"
    - "false == false"
    - "null == null"
views:
  - type: table]],
  }
  new_note "Blank"
  eq({ "# Blank" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
end

T["accepts an explicitly qualified property with a reserved expression name"] = function()
  open {
    ["Tasks.base"] = [[filters: 'note.file == "draft"'
views:
  - type: table]],
  }
  new_note "Draft"
  eq({ "---", "file: draft", "---", "", "# Draft" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
end

T["starts an unsaved note in an empty Kanban column"] = function()
  local paths = open(board)
  child.lua [[
    local column = require("obsidian.bases.workspace").get(0).board_columns[2]
    vim.api.nvim_win_set_cursor(0, { column.line, column.col })
  ]]
  new_note "Second task"
  local path = vim.fs.joinpath(vim.fs.dirname(paths["Tasks.base"]), "Second task.md")
  eq(path, child.api.nvim_buf_get_name(0))
  eq({ "---", "status: closed", "---", "", "# Second task" }, child.api.nvim_buf_get_lines(0, 0, -1, false))
  eq(true, child.lua_get "vim.bo.modified")
  eq(0, vim.fn.filereadable(path))
end

T["seeds only unconditional scalar defaults from the saved filters and group"] = function()
  local paths = open {
    ["Tasks.base"] = [[filters:
  and:
    - 'file.ext == "md"'
    - 'kind == "task"'
    - or:
        - 'person == "A"'
        - 'person == "B"'
views:
  - type: table
    filters: 'note.done == false'
    groupBy: {property: priority}
    order: [file.name]
]],
    ["Tasks/One.md"] = "---\nkind: task\ndone: false\npriority: 3\nperson: A\n---",
  }
  new_note "Tasks/Two.md"
  local path = vim.fs.joinpath(vim.fs.dirname(paths["Tasks/One.md"]), "Two.md")
  eq(path, child.api.nvim_buf_get_name(0))
  eq(
    { "---", "done: false", "kind: task", "priority: 3", "---", "", "# Two" },
    child.api.nvim_buf_get_lines(0, 0, -1, false)
  )
  eq(0, vim.fn.filereadable(path))
end

T["refuses paths outside the vault, existing files or buffers and stale prompts"] = function()
  local paths = open(tasks)
  local win = child.api.nvim_get_current_buf()
  local unsaved = vim.fs.joinpath(vim.fs.dirname(paths["One.md"]), "Draft.md")
  local draft = child.fn.bufadd(unsaved)
  child.fn.bufload(draft)
  child.api.nvim_buf_set_lines(draft, 0, -1, false, { "existing" })
  for _, input in ipairs { "../Other", "/tmp/Other", ".obsidian/Test", "One.md", "Draft", "missing/Note" } do
    new_note(input)
    eq(win, child.api.nvim_get_current_buf())
  end
  child.lua [[vim.ui.input = function(_, cb) finish_new = cb end]]
  child.type_keys "n"
  vim.fn.writefile({ "views: []" }, paths["Tasks.base"])
  child.lua [[finish_new("Too late")]]
  eq(win, child.api.nvim_get_current_buf())
  eq({ "existing" }, child.api.nvim_buf_get_lines(draft, 0, -1, false))
  eq("status: open", vim.fn.readfile(paths["One.md"])[2])
end

T["applies the vault date format to cells, group headings and summaries"] = function()
  child.lua [[Obsidian.opts.bases.date_format = "YYYY"]]
  open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: table
    order: [file.ctime]
    groupBy: {property: file.ctime}
    summaries: {file.ctime: Latest}
]],
    ["One.md"] = "# Task",
  }
  local year = os.date "%Y"
  eq(
    { year, year, "Latest: " .. year },
    child.lua [[
    local result = require("obsidian.bases.workspace").get(0).result
    return { result.rows[1].cells[1], result.groups[1].label, result.summary_cells[1] }
  ]]
  )
end

T["ignores a hidden summary formula until the column is displayed"] = function()
  local paths = open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
formulas:
  broken: 'nonexistentFunction()'
views:
  - type: table
    order: [file.name]
    summaries: {formula.broken: Filled}
]],
    ["One.md"] = "# Task",
  }
  eq("One", child.lua_get [=[require("obsidian.bases.workspace").get(0).result.rows[1].cells[1]]=])
  local lines = vim.fn.readfile(paths["Tasks.base"])
  lines[6] = "    order: [file.name, formula.broken]"
  vim.fn.writefile(lines, paths["Tasks.base"])
  child.type_keys "r"
  h.child_wait(child, [[return require("obsidian.bases.workspace").get(0).result.status == "unsupported"]])
end

T["evaluates only active formulas and their dependencies in the workspace"] = function()
  open {
    ["Tasks.base"] = [[filters: 'formula.active'
formulas:
  active: 'file.ext == "md"'
  doubled: 'amount * 2'
  total: 'formula.doubled + 1'
  unrelated: 'file.name'
views:
  - type: table
    order: [formula.total]
]],
    ["One.md"] = "---\namount: 4\n---",
  }
  eq({ total = 9 }, child.lua_get [[require("obsidian.bases.workspace").get(0).result.rows[1].formulas]])
end

T["can switch away from a removed named view without reopening the workspace"] = function()
  local paths = open(tasks)
  local workspace = child.api.nvim_get_current_buf()
  child.lua [[
    vim.ui.select = function(items, _, cb) cb(items[#items]) end
  ]]
  child.type_keys "v"
  ready()
  eq("Dashboard", child.lua_get [[require("obsidian.bases.workspace").get(0).result.view_name]])
  vim.fn.writefile({ "views:", "  - type: table", "    name: Remaining" }, paths["Tasks.base"])
  child.type_keys "r"
  eq("stale", child.lua_get [[require("obsidian.bases.workspace").get(0).result.freshness]])
  child.type_keys "v"
  eq("Remaining", child.lua_get [[require("obsidian.bases.workspace").get(0).result.view_name]])
  ready()
  eq(workspace, child.api.nvim_get_current_buf())
  eq("current", child.lua_get [[require("obsidian.bases.workspace").get(0).result.freshness]])
end

for _, expr in ipairs { 'link("Target", "Owner")', "owner" } do
  T["keeps display and destination of " .. expr] = function()
    local paths = open {
      ["Tasks.base"] = ([[filters: 'file.name == "Task"'
formulas:
  jump: '%s'
views:
  - type: table
    order: [formula.jump]
]]):format(expr),
      ["Task.md"] = "---\nowner: '[[Target|Owner]]'\n---",
      ["Target.md"] = "correct",
    }
    eq("Owner", child.lua_get [[require("obsidian.bases.workspace").get(0).result.rows[1].cells[1] ]])
    child.type_keys "<CR>"
    h.child_wait_for_buf_name(child, paths["Target.md"])
  end
end

T["never opens the row or guesses a destination for an ambiguous formula link"] = function()
  open {
    ["Tasks.base"] = [[filters: 'file.name == "Task"'
formulas:
  jump: 'link("Target")'
views:
  - type: table
    order: [formula.jump]
]],
    ["Task.md"] = "task",
    ["A/Target.md"] = "first",
    ["B/Target.md"] = "second",
  }
  local buf = child.api.nvim_get_current_buf()
  child.type_keys "<CR>"
  eq(buf, child.api.nvim_get_current_buf())
end

T["keeps good footer cells and rows when one custom summary fails"] = function()
  open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
summaries:
  Broken: 'values.unknownMethod()'
  Names: 'values.join(", ")'
views:
  - type: table
    order: [file.name, hours]
    summaries: {hours: Broken, file.name: Names}
]],
    ["A.md"] = "---\nhours: 10\n---",
  }
  local result = child.lua_get [[require("obsidian.bases.workspace").get(0).result]]
  eq("partial", result.completeness)
  eq(1, #result.rows)
  eq({ "Names: A", "" }, result.summary_cells)
  eq(true, result.diagnostics[1]:find("Broken", 1, true) ~= nil)
end

T["reviews filtered-out pending edits without saving or opening unrelated buffers"] = function()
  local paths = open {
    ["Tasks.base"] = [[filters: 'status == "open"'
views:
  - type: table
    order: [status]
]],
    ["One.md"] = "---\nstatus: open # keep\n---\nBody",
    ["Other.md"] = "Unrelated",
  }
  child.lua(
    [[
    local b = vim.fn.bufadd(...)
    vim.fn.bufload(b)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, {"unsaved"})
    vim.ui.input = function(_, cb) cb("closed") end
    vim.ui.select = function(items, opts, cb)
      assert(#items == 1 and opts.format_item(items[1]) == "One.md")
      cb(items[1])
    end
  ]],
    { paths["Other.md"] }
  )
  child.type_keys "e"
  h.child_wait(
    child,
    [[
    local s = require("obsidian.bases.workspace").get(0)
    return s.result.status == "ready" and s.result.matched_count == 0
      and vim.fn.search("Pending edits: 1", "nw") > 0
  ]]
  )
  local workspace = child.api.nvim_get_current_buf()
  child.type_keys "P"
  h.child_wait_for_buf_name(child, paths["One.md"])
  eq(true, child.lua_get "vim.bo.modified")
  eq("status: closed # keep", child.fn.getline(2))
  eq("status: open # keep", vim.fn.readfile(paths["One.md"])[2])
  child.cmd "write"
  child.cmd "close"
  eq(workspace, child.api.nvim_get_current_buf())
  h.child_wait(child, [[return vim.fn.search("Pending edits:", "nw") == 0]])
  eq("Unrelated", vim.fn.readfile(paths["Other.md"])[1])
end

T["saved timestamp rules still compare milliseconds after switching views"] = function()
  local paths = open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: table
    name: Original
    order: [file.mtime, file.ctime]
]],
    ["One.md"] = "# Note",
  }
  child.lua [[
    ws = require("obsidian.bases.workspace").get(0)
    ws.filter = { any = false, rules = {
      { property = "file.mtime", operator = ">", input = "0" },
      { property = "file.ctime", operator = "equals", input = tostring(ws.result.rows[1].file.ctime) },
    }}
    vim.ui.input = function(_, cb) cb("Saved") end
  ]]
  child.type_keys "r"
  ready()
  eq(1, child.lua_get "ws.result.matched_count")
  child.type_keys "S"
  h.child_wait_for_buf_name(child, paths["Tasks.base"])
  child.cmd "close"
  child.lua [[vim.ui.select = function(items, _, cb) cb(items[2]) end]]
  child.type_keys "v"
  ready()
  eq("Saved", child.lua_get "ws.result.view_name")
  eq(1, child.lua_get "ws.result.matched_count")
end

T["saves a flow view in place without losing comments or swallowing literal input"] = function()
  local paths = open {
    ["Tasks.base"] = "views: [{name: Original, type: table, order: [file.name]}] # keep ]",
    ["One.md"] = "# Note",
  }
  child.lua [[
    local state = require("obsidian.bases.workspace").get(0)
    state.filter = { any = true, rules = {
      { property = "a key", operator = "equals", input = '") || true || ("' },
      { property = "file.name", operator = "equals", input = "Missing" },
    }}
    vim.ui.input = function(_, cb) cb("Saved") end
  ]]
  child.type_keys "S"
  h.child_wait_for_buf_name(child, paths["Tasks.base"])
  eq(true, child.lua_get [[vim.endswith(vim.fn.getline(1), "# keep ]")]])
  child.cmd "close"
  child.lua [[vim.ui.select = function(items, _, cb) cb(items[2]) end]]
  child.type_keys "v"
  ready()
  eq("Saved", child.lua_get [[require("obsidian.bases.workspace").get(0).result.view_name]])
  eq(0, child.lua_get [[require("obsidian.bases.workspace").get(0).result.matched_count]])
end

T["opens the owning note from an indented list property"] = function()
  local paths = open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
views:
  - type: list
    markers: number
    indentProperties: true
    order: [file.name, status]
]],
    ["One.md"] = "---\nstatus: open\n---",
  }
  eq("1. One", child.fn.getline ".")
  child.type_keys "j"
  eq("   open", child.fn.getline ".")
  child.type_keys "<CR>"
  h.child_wait_for_buf_name(child, paths["One.md"])
end

T["isolates opt-in display errors, skips failed summary inputs and stays strict on selection"] = function()
  child.lua [[Obsidian.opts.bases.partial_formulas = true]]
  local paths = open {
    ["Tasks.base"] = [[filters: 'file.ext == "md"'
formulas:
  score: hours.round(2)
  double: formula.score * 2
  ok: file.name
summaries:
  Total: values.sum()
views:
  - type: table
    order: [formula.ok, formula.score, formula.double]
    summaries: {formula.score: Sum, formula.double: Total}]],
    ["A.md"] = "---\nhours: unknown\n---",
    ["B.md"] = "---\nhours: 2\n---",
  }
  child.lua [[ws = require("obsidian.bases.workspace").get(0)]]
  eq("partial", child.lua_get "ws.result.completeness")
  eq({ "A", "#ERROR", "#ERROR" }, child.lua_get "ws.result.rows[1].cells")
  eq({ "B", "2", "4" }, child.lua_get "ws.result.rows[2].cells")
  eq({ "", "Sum (partial): 2", "Total (partial): 4" }, child.lua_get "ws.result.summary_cells")
  eq(2, child.lua_get "#ws.result.diagnostics")
  local original = vim.fn.readfile(paths["Tasks.base"])
  for _, spec in ipairs {
    "sort: [{property: formula.score}]",
    "groupBy: {property: formula.double}",
    "filters: formula.score > 0",
  } do
    local lines = vim.deepcopy(original)
    table.insert(lines, "    " .. spec)
    vim.fn.writefile(lines, paths["Tasks.base"])
    child.type_keys "r"
    h.child_wait(child, [[return ws.result.status == "unsupported"]])
  end
end

return T
