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

return T
