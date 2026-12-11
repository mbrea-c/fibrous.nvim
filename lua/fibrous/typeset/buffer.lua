-- The buffer has one empty line per display row, so native scrolling works
-- over the whole document. Only nearby pages own image data and extmarks.
local api = vim.api
local image = require("fibrous.image")
local kitty = require("fibrous.image.kitty")
local ns = api.nvim_create_namespace("fibrous.typeset.pages")
local M = {}

local function release(page, buf)
  if api.nvim_buf_is_valid(buf) then
    for _, mark in ipairs(page.marks) do
      api.nvim_buf_del_extmark(buf, ns, mark)
    end
  end
  image.release(page.spec)
end

function M.clear(s)
  if s.cursor then s.cursor.close(); s.cursor = nil end
  for _, page in pairs(s.visible) do
    release(page, s.body)
  end
  s.visible = {}
end

local function resize(buf, wanted)
  local count = api.nvim_buf_line_count(buf)
  if wanted == count then
    return
  end
  local extra = {}
  for i = 1, wanted - count do
    extra[i] = ""
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, math.min(count, wanted), -1, false, extra)
  vim.bo[buf].modifiable = false
end

local function place(buf, top, spec, row_text)
  local marks = {}
  image.retain(spec)
  for row = 0, spec.rows - 1 do
    if not row_text[row] then
      local cells = {}
      for col = 0, spec.cols - 1 do
        cells[#cells + 1] = kitty.cell(row, col)
      end
      row_text[row] = table.concat(cells)
    end
    marks[#marks + 1] = api.nvim_buf_set_extmark(buf, ns, top + row, 0, {
      virt_text = { { row_text[row], spec.hl } },
      virt_text_pos = "overlay",
    })
  end
  return { spec = spec, marks = marks }
end

local function bind_links(s, win)
  -- The page consists of virtual text over empty lines. Let the native cursor
  -- visit its display columns without padding the entire document.
  vim.wo[win][0].virtualedit = "all"
  local function activate(row, col)
    local result = s.result
    if not result or not result.links then return end
    for index, page in pairs(s.visible) do
      if row >= page.top and row < page.top + page.spec.rows and page.path == result.pages[index] then
        for _, box in ipairs(result.links[index] or {}) do
          if col >= box.x and col < box.x + box.w and row >= page.top + box.y
              and row < page.top + box.y + box.h then
            require("fibrous.typeset.links").open(result, box.url, s.on_link, 0)
            return
          end
        end
      end
    end
  end
  vim.keymap.set("n", "<CR>", function()
    if api.nvim_get_current_win() == win then activate(vim.fn.line(".") - 1, vim.fn.virtcol(".") - 1) end
  end, { buffer = s.body, desc = "Open typeset link" })
  vim.keymap.set("n", "<LeftRelease>", function()
    local mouse = vim.fn.getmousepos()
    if mouse.winid == win and mouse.line > 0 then
      local info = vim.fn.getwininfo(win)[1]
      activate(mouse.line - 1, mouse.wincol - 1 - info.textoff + vim.fn.winsaveview().leftcol)
    end
  end, { buffer = s.body, desc = "Open typeset link under pointer" })
end

function M.draw(s)
  local win = vim.fn.win_findbuf(s.body)[1]
  if not win or s.closed then
    return
  end
  if s.body_win ~= win then bind_links(s, win) end
  s.body_win = win
  local result = s.result
  if image.provider().provider ~= "kitty" or not result then
    M.clear(s)
    resize(s.body, 1)
    return
  end
  -- The terminal clips the committed placement at the right edge during a resize.
  -- Only a newly rendered page changes its scale or line stride.
  local cols, rows = result.cols, result.rows
  local offsets = result.offsets
  local function at(row)
    local lo, hi = 1, #result.pages
    while lo < hi do
      local mid = math.ceil((lo + hi) / 2)
      if offsets[mid] <= row then
        lo = mid
      else
        hi = mid - 1
      end
    end
    return lo
  end
  resize(s.body, result.total_rows)
  local top = vim.fn.getwininfo(win)[1].topline
  local first = math.max(1, at(top - 1) - 1)
  local last = math.min(#result.pages, at(top + api.nvim_win_get_height(win) - 2) + 1)
  for index, page in pairs(s.visible) do
    -- Keep one already-loaded neighbour past the preload band. A one-row
    -- reversal at its edge can then reuse the image and its extmarks.
    local stale = page.path ~= result.pages[index]
    if index < first - 1 or index > last + 1 or (stale and (index < first or index > last)) then
      release(page, s.body)
      s.visible[index] = nil
    end
  end
  for index = first, last do
    local prev = s.visible[index]
    local path = result.pages[index]
    rows = result.heights[index]
    local offset = offsets[index]
    if
      not prev
      or prev.path ~= path
      or prev.spec.cols ~= cols
      or prev.spec.rows ~= rows
      or prev.top ~= offset
    then
      local file = assert(io.open(path, "rb"))
      local bytes = file:read("*a")
      file:close()
      local spec = assert(image.spec({ data = bytes, cols = cols, rows = rows }))
      if
        not prev
        or prev.spec.id ~= spec.id
        or prev.spec.b64 ~= spec.b64
        or prev.top ~= offset
        or prev.spec.rows ~= rows
        or prev.spec.cols ~= cols
      then
        result.row_text = result.row_text or {}
        local page = place(s.body, offset, spec, result.row_text)
        page.top = offset
        if prev then
          release(prev, s.body)
        end
        s.visible[index] = page
      end
      s.visible[index].path = path
    end
  end
  if not s.cursor then
    s.cursor = require("fibrous.typeset.cursor").watch(s.body, function(row, col)
      for _, page in pairs(s.visible) do
        if row >= page.top and row < page.top + page.spec.rows and col < page.spec.cols then return true end
      end
      return false
    end)
  else
    s.cursor.update()
  end
end

-- Dedicated natively scrolling viewport used by document editors. The parent
-- owns its buffer, current immutable result and scroll synchronization.
function M.component(_, props)
  props.viewport.on_link = props.on_link
  return {
    comp = require("fibrous.inline.components").raw_buffer,
    props = {
      bufnr = props.viewport.body,
      grow = 1,
      height = 1,
      wrap = false,
      render = "always",
      capture_cursor = true,
    },
  }
end
return M
