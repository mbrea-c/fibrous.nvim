-- Resolve the surface under a screen-space outline strip. Fibrous paints a
-- canvas with buffer highlight spans, including mirrors of child canvases.
local api = vim.api
local clip = require("fibrous.inline.clip")
local width = require("fibrous.inline.width")
local M = {}
local ns = api.nvim_create_namespace("fibrous_widget_outline")
local groups = {}

-- winhighlight is implemented as a window-local highlight namespace. A link
-- there can refer to a definition in the global colorscheme.
local function resolver(win)
  local local_ns = api.nvim_get_hl_ns({ winid = win })
  local cache = {}
  local function get(name)
    if not name then return {} end
    if cache[name] then return cache[name] end
    local opts = { name = name, link = false, create = false }
    local hl = local_ns > 0 and api.nvim_get_hl(local_ns, opts) or {}
    cache[name] = hl
    if hl.link then hl = get(hl.link)
    elseif not next(hl) then hl = api.nvim_get_hl(0, opts) end
    cache[name] = hl
    return hl
  end
  return get
end

local function background(hl)
  if hl.reverse or hl.standout then return hl.fg, hl.ctermfg end
  return hl.bg, hl.ctermbg
end

local function surface(win, cfg, info, pos, area)
  local get = resolver(win)
  local base = get(cfg.relative == "" and "Normal" or "NormalFloat")
  local bg, term = background(base)
  local x = pos[2] + info.textoff
  local y = pos[1] + info.winbar
  local rows = {}
  return function(col, row)
    if col < x or col >= x + info.width - info.textoff or row < y or row >= y + info.height then
      local top, bottom = row == area.y, row == area.y + area.h - 1
      local left, right = col == area.x, col == area.x + area.w - 1
      local i = top and (left and 1 or right and 3 or 2)
        or bottom and (left and 7 or right and 5 or 6) or (left and 8 or 4)
      local edge_spec = type(cfg.border) == "table" and cfg.border[i]
      local group = type(edge_spec) == "table" and edge_spec[2] or "FloatBorder"
      local edge, edge_term = background(get(group))
      return edge or bg, edge_term or term
    end
    local line = info.topline - 1 + row - y
    local runs = rows[line]
    if not runs then
      local buf = info.bufnr
      local text = api.nvim_buf_get_lines(buf, line, line + 1, false)[1] or ""
      runs = {}
      rows[line] = runs
      if #text > 0 then
        local marks = api.nvim_buf_get_extmarks(buf, -1, { line, 0 }, { line, #text }, {
          details = true, overlap = true, type = "highlight",
        })
        for _, mark in ipairs(marks) do
          local d = mark[4]
          local rgb, cterm
          if type(d.hl_group) == "table" then
            for _, name in ipairs(d.hl_group) do
              local a, b = background(get(name))
              rgb, cterm = a or rgb, b or cterm
            end
          else
            rgb, cterm = background(get(d.hl_group))
          end
          if d.end_row and (rgb or cterm) then
            local first = mark[2] < line and 0 or width.str(text:sub(1, mark[3]))
            local last = d.end_row > line and math.huge or width.str(text:sub(1, d.end_col))
            runs[#runs + 1] = { first, last, rgb, cterm, d.priority or 0 }
          end
        end
      end
    end
    local at = info.leftcol + col - x
    local rgb, cterm, priority = bg, term, -1
    for _, run in ipairs(runs) do
      if at >= run[1] and at < run[2] and run[5] >= priority then
        rgb, cterm, priority = run[3] or bg, run[4] or term, run[5]
      end
    end
    return rgb, cterm
  end
end

function M.sampler(owner, box)
  local multigrid = false
  for _, ui in ipairs(api.nvim_list_uis()) do multigrid = multigrid or ui.ext_multigrid end
  local windows = {}
  for _, win in ipairs(api.nvim_tabpage_list_wins(0)) do
    if not vim.w[win].fibrous_widget_outline then
      local cfg = api.nvim_win_get_config(win)
      if not cfg.hide and not cfg.external and (cfg.relative ~= "" or multigrid or win == owner) then
        local pos = api.nvim_win_get_position(win)
        local origin = clip.text_origin(win, cfg.border)
        local w, h = api.nvim_win_get_width(win), api.nvim_win_get_height(win)
        local function border(i)
          local ch = type(cfg.border) == "table" and cfg.border[i]
          if type(ch) == "table" then ch = ch[1] end
          return ch and ch ~= "" and 1 or 0
        end
        local area = { x = pos[2], y = pos[1], w = origin[2] - pos[2] + w + border(4),
          h = origin[1] - pos[1] + h + border(6) }
        local part = clip.intersect(area, box)
        if part.w > 0 and part.h > 0 then
          windows[#windows + 1] = { win = win, cfg = cfg, area = area, origin = origin }
        end
      end
    end
  end
  table.sort(windows, function(a, b)
    local za, zb = a.cfg.zindex or 0, b.cfg.zindex or 0
    if za ~= zb then return za > zb end
    if a.win == owner or b.win == owner then return a.win == owner end
    return a.win > b.win
  end)
  local normal = api.nvim_get_hl(0, { name = "Normal", link = false })
  local ink = api.nvim_get_hl(0, { name = "FibrousWidgetMode", link = false })
  local previous_bg, previous_term, previous_blend, previous_name
  local function group(bg, term, blend)
    blend = blend or 0
    bg, term = bg or normal.bg, term or normal.ctermbg
    if previous_name and previous_bg == bg and previous_term == term and previous_blend == blend then return previous_name end
    local name = ("FibrousOutline_%s_%s_%d"):format(bg or "default", term or "default", blend)
    local prev = groups[name]
    if not prev or not vim.deep_equal(prev, ink) then
      api.nvim_set_hl(ns, name, { fg = ink.fg, ctermfg = ink.ctermfg, bold = ink.bold, bg = bg, ctermbg = term, blend = blend })
      groups[name] = ink
    end
    previous_bg, previous_term, previous_blend, previous_name = bg, term, blend, name
    return name
  end
  return function(x, y)
    for _, layer in ipairs(windows) do
      if clip.contains(layer.area, x, y) then
        if not layer.sample then
          layer.sample = surface(layer.win, layer.cfg, vim.fn.getwininfo(layer.win)[1], layer.origin, layer.area)
        end
        return group(layer.sample(x, y))
      end
    end
    -- Neovim blends a float with the editor grid. This preserves native
    -- matches, statuslines and split separators beneath these cells.
    return group(nil, nil, 100)
  end
end

-- Each run supplies only one contiguous range of cells in the strip buffer.
-- Keep extmarks intact when the geometry changes over identical surfaces.
function M.spans(strip, sample)
  local spans = {}
  for dy = 0, strip.h - 1 do
    local x, byte, prev = strip.x, 0, nil
    for glyph in width.clusters(strip.text) do
      local hl = sample(x, strip.y + dy)
      if hl ~= prev then
        spans[#spans + 1] = { dy, byte, byte, hl }
        prev = hl
      end
      byte, x = byte + #glyph, x + 1
      spans[#spans][3] = byte
    end
  end
  return spans
end

function M.paint(slot, spans)
  if vim.deep_equal(slot.spans, spans) then return end
  api.nvim_buf_clear_namespace(slot.buf, ns, 0, -1)
  for _, s in ipairs(spans) do
    api.nvim_buf_set_extmark(slot.buf, ns, s[1], s[2], { end_col = s[3], hl_group = s[4] })
  end
  slot.spans = spans
end

function M.style(win)
  api.nvim_set_hl(ns, "NormalFloat", { link = "Normal" })
  api.nvim_win_set_hl_ns(win, ns)
  vim.wo[win].winblend = 1 -- enable per-cell blend values
end

return M
