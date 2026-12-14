-- Detect only unclaimed filetypes; don't replace a user's *.base mapping.
local function attach_base(args)
  require("obsidian.bases.editor").attach(args.buf)
end

vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufFilePost" }, {
  group = vim.api.nvim_create_augroup("obsidian.bases.authoring", { clear = true }),
  pattern = "*.base",
  callback = attach_base,
})
-- A plugin manager may source this plugin after the read event.
if vim.api.nvim_buf_get_name(0):match "%.base$" then
  attach_base { buf = vim.api.nvim_get_current_buf() }
end

vim.api.nvim_create_user_command("Obsidian", function(data)
  if not Obsidian or not Obsidian.opts then
    require("obsidian.log").err "obsidian.nvim did not finish setup"
    return
  end
  local commands = require "obsidian.commands"
  if #data.fargs == 0 then
    commands.show_menu(data)
    return
  end
  commands.handle_command(data)
end, {
  nargs = "*",
  complete = function(arg_lead, cmdline, cursor_pos)
    if not Obsidian or not Obsidian.opts then
      require("obsidian.log").err_once "obsidian.nvim did not finish setup"
      return
    end
    local commands = require "obsidian.commands"
    return commands.get_completions(arg_lead, cmdline, cursor_pos)
  end,
  range = 2,
})
