local M = {}

-- Use destinations from the same rendered revision as the visible pixels.
function M.open(result, url, on_link, top)
  if on_link then return on_link(url) end
  if url:sub(1, 1) == "#" then
    local id = vim.uri_decode(url:sub(2))
    local line = result.link_data.headings[id]
    for _, anchor in ipairs(result.anchors) do
      if anchor.line == line then
        local row = math.min(vim.api.nvim_buf_line_count(0), top + math.max(1, math.floor(anchor.row + 0.5)))
        vim.fn.winrestview({ lnum = row, topline = row, col = 0 })
        return
      end
    end
    vim.notify("Heading not found: " .. url, vim.log.levels.WARN)
    return
  end
  if not url:match("^[%a][%w+.-]*:") then
    local path, suffix = url:match("^([^?#]*)(.*)$")
    path = vim.uri_decode(path)
    if not vim.startswith(path, "/") then path = vim.fs.joinpath(result.base_dir, path) end
    url = vim.uri_from_fname(path) .. suffix
  end
  local ok, process, err = pcall(vim.ui.open, url)
  if not ok or err then vim.notify(tostring(err or process), vim.log.levels.WARN) end
end

return M
