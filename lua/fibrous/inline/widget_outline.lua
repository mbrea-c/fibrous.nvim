-- Screen-space floats for the active widget. All coordinates are zero-based cells.
local clip = require("fibrous.inline.clip")
local width = require("fibrous.inline.width")
local surface = require("fibrous.inline.widget_surface")
local api = vim.api
local M = {}

function M.plan(box, cols, rows, occupied)
  local strips = {}
  if not box or box.w < 1 or box.h < 1 then return strips end
  local x, y, right, bottom = box.x, box.y, box.x + box.w, box.y + box.h
  local left_ok, right_ok = x > 0, right < cols
  local top, low = math.max(0, y - 1), math.min(rows - 1, bottom)
  local left, last = math.max(0, x - 1), math.min(cols - 1, right)

  local function strip(col, row, text, height)
    if height > 0 then
      strips[#strips + 1] = { x = col, y = row, text = text, h = height }
    end
  end
  local function horizontal(row, start, finish)
    local line = start
    if last > left then line = line .. ("─"):rep(last - left - 1) .. finish end
    strip(left, row, line, 1)
  end
  local function full()
    horizontal(top, "╭", "╮")
    if low > top then horizontal(low, "╰", "╯") end
    strip(left, top + 1, "│", low - top - 1)
    if last > left then strip(last, top + 1, "│", low - top - 1) end
    return strips
  end

  if not left_ok and not right_ok then return full() end
  local function side_clear(col)
    for row = y, bottom - 1 do
      if occupied(col, row) then return false end
    end
    return true
  end
  local clear = (not left_ok or side_clear(left)) and (not right_ok or side_clear(last))
  if clear then
    local ink = 0
    for col = left, last do
      if occupied(col, top) then ink = ink + 1 end
      if low ~= top and occupied(col, low) then ink = ink + 1 end
      if ink > 2 then break end
    end
    -- When only one side fits, avoid covering text with an inset side.
    if ink <= 2 and (left_ok or side_clear(left)) and (right_ok or side_clear(last)) then
      return full()
    end
    if left_ok then strip(left, y, "│", box.h) end
    if right_ok then strip(last, y, "│", box.h) end
  else
    if left_ok then strip(left, top, "╭", 1) end
    if right_ok then strip(last, top, "╮", 1) end
    if low > top then
      if left_ok then strip(left, low, "╰", 1) end
      if right_ok then strip(last, low, "╯", 1) end
    end
  end
  return strips
end

-- The Unicode Box Drawing block includes solid, dashed, double and rounded
-- chrome. ASCII punctuation also occurs in labels and source text.
local function has_ink(ch)
  if ch == " " then return false end
  if #ch == 3 and ch:byte(1) == 0xe2 then
    local b = ch:byte(2)
    if b == 0x94 or b == 0x95 then return false end
  end
  return true
end

-- Most rows are ASCII. Expand multibyte rows only once per perimeter probe,
-- marking both cells of a wide glyph. The canvas never contains literal tabs.
local function ink_at(line)
  if not line:find("[^ -~]") then
    return function(x)
      local byte = line:byte(x + 1)
      return byte ~= nil and byte ~= 32
    end
  end
  local ink, col = {}, 0
  for ch in width.clusters(line) do
    local next_col = col + width.char(ch)
    if has_ink(ch) then
      for x = col, next_col - 1 do ink[x] = true end
    end
    col = next_col
  end
  return function(x) return ink[x] end
end

function M.attach(owner, buf)
  local slots, under = {}, {}
  local function trim(count)
    for i = #slots, count + 1, -1 do
      local win = slots[i].win
      if api.nvim_win_is_valid(win) then api.nvim_win_close(win, true) end
      slots[i] = nil
    end
  end
  local function draw(strips, zindex, sample)
    -- Sample the whole perimeter before moving any float over its underlay.
    for _, strip in ipairs(strips) do strip.spans = surface.spans(strip, sample) end
    for i, strip in ipairs(strips) do
      local slot = slots[i]
      local valid = slot and api.nvim_win_is_valid(slot.win)
      local size = width.str(strip.text)
      if not valid then
        slot = { buf = api.nvim_create_buf(false, true) }
        vim.bo[slot.buf].bufhidden = "wipe"
        slots[i] = slot
      end
      if slot.text ~= strip.text or slot.h ~= strip.h then
        local lines = {}
        for row = 1, strip.h do lines[row] = strip.text end
        api.nvim_buf_set_lines(slot.buf, 0, -1, false, lines)
        slot.spans = nil
      end
      if not valid or slot.x ~= strip.x or slot.y ~= strip.y or slot.w ~= size
        or slot.h ~= strip.h or slot.z ~= zindex then
        local config = { relative = "editor", row = strip.y, col = strip.x, width = size,
          height = strip.h, zindex = zindex }
        if valid then
          api.nvim_win_set_config(slot.win, config)
        else
          config.focusable, config.mouse, config.noautocmd = false, false, true
          config.border, config.style = "none", "minimal"
          slot.win = api.nvim_open_win(slot.buf, false, config)
          surface.style(slot.win)
          vim.w[slot.win].fibrous_widget_outline = owner
        end
      end
      surface.paint(slot, strip.spans)
      slot.text, slot.h, slot.w, slot.x, slot.y, slot.z = strip.text, strip.h, size, strip.x, strip.y, zindex
    end
    trim(#strips)
  end

  local function clear()
    trim(0)
    under = {}
  end
  local function show(box)
    if not box then clear() return end
    local info = vim.fn.getwininfo(owner)[1]
    local config = api.nvim_win_get_config(owner)
    local origin = clip.text_origin(owner, config.border)
    local ox, oy = origin[2] + info.textoff, origin[1] + info.winbar
    local viewport = { x = info.leftcol, y = info.topline - 1, w = info.width - info.textoff,
      h = info.height }
    local rect = clip.intersect(box, viewport)
    rect.x, rect.y = rect.x + ox - viewport.x, rect.y + oy - viewport.y
    local screen = { x = 0, y = 0, w = vim.o.columns, h = vim.o.lines - vim.o.cmdheight }
    rect = clip.intersect(rect, screen)
    local lines, sampled = {}, {}
    local function occupied(x, y)
      if x >= ox and x < ox + viewport.w and y >= oy and y < oy + viewport.h then
        if not lines[y] then
          local row = viewport.y + y - oy
          local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
          lines[y] = ink_at(line)
        end
        return lines[y](viewport.x + x - ox)
      end
      -- Outside the canvas we can overlap native chrome or another window.
      -- If our old strip is still on this cell, use the saved underlay.
      local cell = vim.fn.screenstring(y + 1, x + 1)
      local key = y * screen.w + x
      local ink = has_ink(cell)
      local prev = under[key]
      if prev and prev.glyph == cell then ink = prev.ink end
      sampled[key] = ink
      return ink
    end
    local strips = M.plan(rect, screen.w, screen.h, occupied)
    local next_under = {}
    for _, strip in ipairs(strips) do
      local right, bottom = strip.x + width.str(strip.text), strip.y + strip.h
      if strip.x < ox or strip.y < oy or right > ox + viewport.w or bottom > oy + viewport.h then
        for dy = 0, strip.h - 1 do
          local x, y = strip.x, strip.y + dy
          for glyph in width.clusters(strip.text) do
            if x < ox or x >= ox + viewport.w or y < oy or y >= oy + viewport.h then
              local key = y * screen.w + x
              if sampled[key] == nil then occupied(x, y) end
              next_under[key] = { glyph = glyph, ink = sampled[key] }
            end
            x = x + 1
          end
        end
      end
    end
    under = next_under
    if #strips == 0 then clear() return end
    local sample = surface.sampler(owner, { x = rect.x - 1, y = rect.y - 1, w = rect.w + 2, h = rect.h + 2 })
    draw(strips, math.max(51, (config.zindex or 0) + 1), sample)
  end
  return { show = show, clear = clear }
end

return M
