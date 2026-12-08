-- Screen-space floats for the active widget. All coordinates are zero-based cells.
local clip = require("fibrous.inline.clip")
local width = require("fibrous.inline.width")
local surface = require("fibrous.inline.widget_surface")
local api = vim.api
local M = {}

-- Intersect each original edge with the drawable area. A partially visible
-- widget has no replacement corners at the viewport or screen boundary.
function M.plan(box, bounds, occupied)
  local strips = {}
  if not box or box.w < 1 or box.h < 1 or bounds.w < 1 or bounds.h < 1 then return strips end
  local left, right = box.x - 1, box.x + box.w
  local top, bottom = box.y - 1, box.y + box.h
  local xmax, ymax = bounds.x + bounds.w - 1, bounds.y + bounds.h - 1
  local first, last = math.max(left, bounds.x), math.min(right, xmax)
  local y1, y2 = math.max(box.y, bounds.y), math.min(bottom - 1, ymax)
  if first > last then return strips end
  local has_left, has_right = first == left, last == right
  local has_top, has_bottom = top >= bounds.y and top <= ymax, bottom >= bounds.y and bottom <= ymax

  local function strip(x, y, glyphs, h)
    strips[#strips + 1] = { x = x, y = y, text = glyphs, h = h }
  end
  local function horizontal(y, lcorner, rcorner)
    local start, finish = has_left and lcorner or "", has_right and rcorner or ""
    local count = last - first + 1 - (has_left and 1 or 0) - (has_right and 1 or 0)
    strip(first, y, start .. ("─"):rep(count) .. finish, 1)
  end
  local function corners(y, lcorner, rcorner)
    if has_left then strip(left, y, lcorner, 1) end
    if has_right then strip(right, y, rcorner, 1) end
  end

  for y = y1, y2 do
    if (has_left and occupied(left, y)) or (has_right and occupied(right, y)) then
      if has_top then corners(top, "╭", "╮") end
      if has_bottom then corners(bottom, "╰", "╯") end
      return strips
    end
  end
  local ink = 0
  if has_left or has_right then
    for x = first, last do
      if has_top and occupied(x, top) then ink = ink + 1 end
      if has_bottom and occupied(x, bottom) then ink = ink + 1 end
      if ink > 2 then break end
    end
  end
  if ink <= 2 then
    if has_top then horizontal(top, "╭", "╮") end
    if has_bottom then horizontal(bottom, "╰", "╯") end
  end
  if y2 >= y1 then
    if has_left then strip(left, y1, "│", y2 - y1 + 1) end
    if has_right then strip(right, y1, "│", y2 - y1 + 1) end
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
    local visible = clip.intersect(box, viewport)
    if visible.w == 0 or visible.h == 0 then clear() return end
    local rect = { x = box.x + ox - viewport.x, y = box.y + oy - viewport.y, w = box.w, h = box.h }
    local screen = { x = 0, y = 0, w = vim.o.columns, h = vim.o.lines - vim.o.cmdheight }
    local bounds = clip.intersect(screen, { x = ox - 1, y = oy - 1, w = viewport.w + 2, h = viewport.h + 2 })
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
    local strips = M.plan(rect, bounds, occupied)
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
    local perimeter = { x = rect.x - 1, y = rect.y - 1, w = rect.w + 2, h = rect.h + 2 }
    local sample = surface.sampler(owner, clip.intersect(perimeter, bounds))
    draw(strips, math.max(51, (config.zindex or 0) + 1), sample)
  end
  return { show = show, clear = clear }
end

return M
