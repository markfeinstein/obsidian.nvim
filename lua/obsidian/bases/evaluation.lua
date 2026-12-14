-- Share only in-flight evaluations of the exact same immutable snapshot.
-- Do not cache answers: expressions can depend on now() and today().
local worker = require "obsidian.bases.worker"
local pending = {}
-- Source rows are immutable; a new index generation, overlay or backlink
-- requirement produces a different list. Don't retain retired snapshots.
local packed = setmetatable({}, { __mode = "k" })
local M = {}

local function subscribe(job, callback)
  job.listeners[callback] = true
  return function()
    job.listeners[callback] = nil
    if pending[job] and not next(job.listeners) then
      pending[job] = nil
      if job.cancel then
        job.cancel()
      end
    end
  end
end

function M.evaluate(rows, identity, params, callback)
  for job in pairs(pending) do
    if job.rows == rows and job.identity == identity and vim.deep_equal(params, job.params) then
      return subscribe(job, callback)
    end
  end

  local job = { rows = rows, identity = identity, params = params, listeners = {} }
  pending[job] = true
  local cancel = subscribe(job, callback)
  -- Keep cache entries (tasks, headings, source spans), absolute paths and
  -- revisions on the Lua side. Match indexes still address the original rows.
  if not packed[rows] then
    packed[rows] = vim.tbl_map(function(row)
      return { note = row.note, file = row.file }
    end, rows)
  end
  local payload = vim.tbl_extend("force", params, { indexed_links = true, rows = packed[rows] })
  job.cancel = worker.evaluate(payload, function(result, err)
    pending[job] = nil
    for _, listener in ipairs(vim.tbl_keys(job.listeners)) do
      if job.listeners[listener] then
        require("obsidian.util").fire_callback("Bases evaluation", listener, result, err)
      end
    end
  end)
  return cancel
end

return M
