---
title: "Commands"
tags:
  - commands
  - reference
---

## Deprecation of legacy commands

Currently commands are available in two formats, for example:

- `ObsidianExtractNote` (legacy format)
- `Obsidian extract_note`

> [!warning]
> The legacy format of commands will no longer be maintained from version 4.0.0.

You can clean the `Obsidian` namespace by passing the following into the setup function:

```lua
require("obsidian").setup {
  legacy_commands = false,
}
```

## Completion for sub-commands

For real completion as you type, add following snippet to your config, this will not play well with custom cmdline completion implementations like blink.cmp or nvim-cmp, it is recommended you use [mini.cmdline](https://nvim-mini.org/mini.nvim/readmes/mini-cmdline.html), or explore how the plugins above can be avoided from being triggered in this context, and share the solution, so that the following snippet can become the default.

```lua
vim.api.nvim_create_autocmd("CmdlineChanged", {
  callback = function()
    local cmdline = vim.fn.getcmdline()
    if vim.fn.getcmdtype() ~= ":" then
      return
    end
    if not cmdline:match "^Obsidian[A-Za-z0-9]*$" then
      return
    end
    vim.fn.wildtrigger()
  end,
})
```

## Bases workspace

`:Obsidian bases [file.base[#View]]` opens an experimental local Bases workspace. With no argument, the command opens the linked or fenced Base under the cursor when available. Complete a file path and then type `#` to complete a named view. Inside the workspace, press `?` for actions, `v` to switch views, `f` to build a filter, `c` to choose columns or `p` to preview a note. Use `:Obsidian bases --raw` to edit the source definition with diagnostics and completion.

`:Obsidian bases --pick` searches filenames and named views with a result preview. To preview a new `.base` before saving it, run `:Obsidian bases` in its buffer. In the workspace, `S` prepares a new named view and `P` reviews pending changes. `:Obsidian bases --pending` also finds these buffers after closing the workspace. Nothing is written automatically.

`:Obsidian bases-inline` accepts `enable`, `disable`, `toggle` and `refresh` for the current note. On an embed, use `focus`, `collapse`, `expand` or `reset` to control its panel.

The local evaluator requires Node.js plus `npm install --ignore-scripts` in an existing plugin checkout, or `npm ci --ignore-scripts` for a clean, lockfile-based install. See [[Bases]] for supported syntax, safeguards, and current limitations.

## See also

[[Actions]] · [[Bases]] · [[Keymaps]] · [[Completion]]
