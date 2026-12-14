local vim_uri = require("obsidian.compat").uri
local api = require("obsidian").api

local function file_location(path)
  return {
    uri = vim_uri.from_fname(path),
    range = {
      start = { line = 0, character = 0 },
      ["end"] = { line = 0, character = 0 },
    },
  }
end

---@param params lsp.DefinitionParams
---@param handler fun(_:any, locations: lsp.Location[])
return function(params, handler)
  local bufnr = vim_uri.to_buf(params.textDocument.uri)
  local inline = package.loaded["obsidian.bases.inline"]
  local inline_path = inline and inline.definition_path(bufnr, params.position)
  if inline_path then
    return handler(nil, { file_location(inline_path) })
  end

  local workspace = package.loaded["obsidian.bases.workspace"]
  local row = workspace and workspace.row_at_position(bufnr, params.position)
  if row then
    return handler(nil, { file_location(row.path) })
  end

  local link, _, range = api.cursor_link(bufnr, params.position)
  if not link then
    return handler(nil, {})
  end
  require("obsidian.lsp.handlers._definition").follow_link(link, handler, {
    range = range,
    bufnr = bufnr,
    cursor_row = params.position.line + 1,
  })
end
