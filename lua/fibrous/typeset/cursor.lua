-- Replace the focused image cell with ordinary text. The terminal can then
-- draw its native cursor there, regardless of how it stacks Kitty placements.
local api = vim.api
local ns = api.nvim_create_namespace("fibrous.typeset.cursor")
local M = {}

function M.watch(buf, contains)
  local mark, last_row, last_col
  local function clear()
    if mark and api.nvim_buf_is_valid(buf) then api.nvim_buf_del_extmark(buf, ns, mark) end
    mark, last_row, last_col = nil, nil, nil
  end
  local function update()
    if api.nvim_get_current_buf() ~= buf then return clear() end
    local pos = api.nvim_win_get_cursor(0)
    local row, col = pos[1] - 1, vim.fn.virtcol(".") - 1
    if not contains(row, col, pos[2]) then return clear() end
    local screen_col = col - vim.fn.winsaveview().leftcol
    if screen_col < 0 then return clear() end
    if mark and row == last_row and screen_col == last_col
        and api.nvim_buf_get_extmark_by_id(buf, ns, mark, {})[1] == row then return end
    mark = api.nvim_buf_set_extmark(buf, ns, row, 0, {
      id = mark, right_gravity = false, priority = 6000, virt_text = { { " ", "Normal" } }, virt_text_win_col = screen_col,
    })
    last_row, last_col = row, screen_col
  end
  local group = api.nvim_create_augroup("FibrousTypesetCursor" .. buf, { clear = true })
  api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI", "WinEnter", "BufEnter", "WinScrolled" },
    { group = group, buffer = buf, callback = update })
  api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, { group = group, buffer = buf, callback = clear })
  update()
  return { update = update, close = function()
    clear()
    api.nvim_del_augroup_by_id(group)
  end }
end

return M
