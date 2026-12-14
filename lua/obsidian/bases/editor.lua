local api = vim.api
local M = {}

local namespace = api.nvim_create_namespace "obsidian.bases.editor"
local attached = {}
local complete = "v:lua.require'obsidian.bases.completion'.complete"

---@param buf integer
function M.attach(buf)
  if not api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" then
    return
  end
  local options = vim.bo[buf]
  if options.filetype == "" and options.syntax == "" then
    api.nvim_buf_call(buf, function()
      vim.cmd.setfiletype "yaml"
    end)
  end
  if options.filetype ~= "yaml" then
    return
  end
  if attached[buf] then
    attached[buf]()
    return
  end

  local group = api.nvim_create_augroup("obsidian.bases.editor." .. buf, { clear = true })
  local completion_option
  for _, option in ipairs { "omnifunc", "completefunc" } do
    if options[option] == "" then
      completion_option = option
      options[option] = complete
      api.nvim_create_autocmd("InsertEnter", {
        buffer = buf,
        group = group,
        callback = function()
          if options[option] == complete then
            require("obsidian.bases.completion").prepare(buf)
          end
        end,
      })
      break
    end
  end

  local timer, process
  local generation = 0
  local function cancel()
    generation = generation + 1
    if timer and not timer:is_closing() then
      timer:close()
    end
    if process then
      pcall(process.kill, process, 15)
      process = nil
    end
  end

  local function refresh()
    cancel()
    local current = generation
    timer = vim.defer_fn(function()
      if generation ~= current or not api.nvim_buf_is_loaded(buf) then
        return
      end
      local tick = api.nvim_buf_get_changedtick(buf)
      local function publish(diagnostics)
        if generation == current and api.nvim_buf_is_loaded(buf) and tick == api.nvim_buf_get_changedtick(buf) then
          process = nil
          vim.diagnostic.set(namespace, buf, diagnostics)
        end
      end
      local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
      process = require("obsidian.bases.validation").check(lines, publish)
    end, 300)
  end

  attached[buf] = refresh
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP", "BufWritePost" }, {
    buffer = buf,
    group = group,
    callback = refresh,
  })
  api.nvim_create_autocmd({ "BufUnload", "BufFilePost", "FileType" }, {
    buffer = buf,
    group = group,
    callback = function(event)
      if event.event ~= "BufUnload" and options.filetype == "yaml" and api.nvim_buf_get_name(buf):match "%.base$" then
        return
      end
      cancel()
      attached[buf] = nil
      if completion_option and options[completion_option] == complete then
        options[completion_option] = ""
      end
      vim.diagnostic.reset(namespace, buf)
      api.nvim_del_augroup_by_id(group)
    end,
  })
  refresh()
end

return M
