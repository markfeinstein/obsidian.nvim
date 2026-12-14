local files = require "obsidian.index.files"
local query = require "obsidian.bases.query"
local refs = require "obsidian.parse.refs"
local vault_scope = require "obsidian.bases.scope"

local M = {}

-- Use the indexed resolution, not the active note or the display text (which
-- may be truncated, aliased or reference a different workspace).
function M.follow(row, property, scope, open)
  local value = query.value_at(row, property)
  local links = {}
  local computed = row.formula_links and row.formula_links[property]
  if computed then
    for _, target in ipairs(computed.targets) do
      links[#links + 1] = {
        label = target.label,
        path = target.path and vim.fs.joinpath(scope.vault, target.path),
      }
    end
  end
  local metadata = property == "file.links" or property == "file.backlinks" or property == "file.embeds"
  for _, item in ipairs(computed and {} or type(value) == "table" and value or { value }) do
    if metadata and type(item) == "table" then
      links[#links + 1] =
        { label = item.path, path = item.resolvedPath and vim.fs.joinpath(scope.vault, item.resolvedPath) }
    elseif type(item) == "string" and not vim.startswith(property, "file.") then
      local ref = refs.parse(vim.trim(item))
      if ref and (ref.kind == "wiki" or ref.kind == "markdown") then
        links[#links + 1] = {
          label = item,
          path = row.link_targets and row.link_targets[ref.kind .. ":" .. ref.target],
        }
      end
    end
  end
  local function follow(link)
    if not link then
      return
    end
    local path = link.path
    local eligible = files.path_filter(vault_scope.index_opts(scope))
    if path and eligible(path) and (vim.fn.filereadable(path) == 1 or vim.fn.bufloaded(path) == 1) then
      open(path)
    else
      vim.notify("Bases: link is missing, ambiguous or outside this vault", vim.log.levels.WARN)
    end
  end
  if #links == 0 then
    return false
  elseif #links == 1 then
    follow(links[1])
  else
    vim.ui.select(links, {
      prompt = "Open link:",
      format_item = function(link)
        return link.label
      end,
    }, follow)
  end
  return true
end

return M
