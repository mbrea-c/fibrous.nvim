local ui = require("fibrous.inline.components")
local typeset = require("fibrous.typeset")
local render = require("fibrous.typeset.render")
local image = require("fibrous.image")
local syntax = require("fibrous.typeset.syntax")

local function Page(ctx, props)
  local memo = ctx.use_ref()
  if memo.path ~= props.path then
    local file = assert(io.open(props.path, "rb"))
    memo.data = file:read("*a")
    file:close()
    memo.path = props.path
  end
  local regions
  if props.links then
    regions = {}
    for i, box in ipairs(props.links) do
      regions[i] = { id = box.target, role = "link", x = box.x, y = box.y, w = box.w, h = box.h,
        on_click = function()
          require("fibrous.typeset.links").open(props.result, box.url, props.on_link, props.owner.rect.y)
        end }
    end
  end
  return { comp = ui.image, props = { data = memo.data, cols = props.cols, rows = props.rows, regions = regions } }
end

-- One viewport observer per buffer, regardless of the number of transcript entries.
local observers = {}
local function schedule(group)
  if group.pending then
    return
  end
  group.pending = true
  vim.schedule(function()
    group.pending = false
    if observers[group.buf] ~= group then
      return
    end
    local win = vim.fn.win_findbuf(group.buf)[1]
    local view = win and vim.fn.getwininfo(win)[1]
    if view then
      for update in pairs(group.listeners) do
        update(view.topline - 1, view.height)
      end
      group.cursor.update()
    end
  end)
end
local function observe(buf, box)
  local group = observers[buf]
  if not group then
    group = { buf = buf, listeners = {} }
    observers[buf] = group
    group.id = vim.api.nvim_create_augroup("FibrousTypeset" .. buf, { clear = true })
    vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized", "BufWinEnter", "ColorScheme" }, {
      group = group.id,
      callback = function()
        schedule(group)
      end,
    })
    group.cursor = require("fibrous.typeset.cursor").watch(buf, function(row, col, byte)
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
      if line:sub(byte + 1, byte + 4) ~= vim.fn.nr2char(0x10eeee) then return false end
      for _, owner in pairs(group.listeners) do
        local rect = owner.rect
        if rect and row >= rect.y and row < rect.y + rect.h and col >= rect.x and col < rect.x + rect.w then
          return true
        end
      end
      return false
    end)
    group.unsubscribe = image.on_change(function()
      schedule(group)
    end)
  end
  group.listeners[box.update] = box
  schedule(group)
  return function()
    group.listeners[box.update] = nil
    if not next(group.listeners) then
      observers[buf] = nil
      group.cursor.close()
      group.unsubscribe()
      vim.api.nvim_del_augroup_by_id(group.id)
    end
  end
end

local function window(result, top, height)
  if not result or top >= result.total_rows or top + height <= 0 then
    return 0, 0
  end
  local function index(row)
    local lo, hi = 1, #result.offsets
    while lo < hi do
      local mid = math.ceil((lo + hi) / 2)
      if result.offsets[mid] <= row then
        lo = mid
      else
        hi = mid - 1
      end
    end
    return lo
  end
  return math.max(1, index(top) - 1), math.min(#result.pages, index(top + height - 1) + 1)
end

return function(ctx, props)
  local box = ctx.use_ref()
  if not box.preview then
    box.preview = props.preview or typeset.new()
  end
  local handle = props.preview or box.preview
  local status = typeset.use_status(ctx, handle)
  local tick = ctx.use_state(0)
  local function notify()
    tick.set(tick.get() + 1)
  end
  box.handle = handle
  box.surface_hl = props.surface_hl
  box.editor = not props.style or not props.style.colors or props.style.colors == "Editor"
  if not box.layout then
    box.update = function(top, height)
      local rect = box.rect
      if not rect then
        return
      end
      top = top - rect.y
      box.top, box.height = top, height
      local near = top < rect.h + height and top + 2 * height > 0
      box.handle.prefetch = top >= rect.h or top + height <= 0
      local result = box.handle.item and box.handle.item.result
      local first, last = window(result, top, height)
      local normal = render.editor_colors(box.surface_hl)
      local signature = table.concat(
        { near and 1 or 0, rect.w, first, last, image.epoch(), normal.fg or 0, normal.bg or 0, box.editor and syntax.revision or 0 },
        "/"
      )
      if signature ~= box.signature then
        box.signature, box.near, box.width = signature, near, rect.w
        notify()
      end
    end
    box.layout = function(buf, rect)
      if box.rect and box.buf == buf and vim.deep_equal(box.rect, rect) then
        return
      end
      box.rect = rect
      if box.buf ~= buf then
        if box.stop then
          box.stop()
        end
        box.buf, box.stop = buf, observe(buf, box)
      end
      schedule(observers[buf])
    end
  end
  ctx.use_effect(function()
    return function()
      if box.stop then
        box.stop()
        box.stop = nil
      end
      if props.preview then
        handle:detach()
      else
        handle:dispose()
      end
    end
  end, { handle })
  local width = math.max(1, math.min(296, box.width or 1))
  local cell = image.cell_px()
  local normal = render.editor_colors(box.surface_hl)
  ctx.use_effect(function()
    if box.near then
      handle:request({
        text = props.text,
        cwd = props.base_dir or vim.fn.getcwd(),
        seed = props.seed or "preview",
        anchors = false,
        remote_images = props.remote_images,
        prefetch = handle.prefetch,
        layout = render.options(width, cell, props.paper or "Dynamic", props.style or {}, props.surface_hl, props.leading_marker_hl),
      })
    else
      handle:detach()
    end
  end, {
    handle,
    box.near or false,
    width,
    cell.w,
    cell.h,
    image.epoch(),
    props.text,
    props.base_dir or false,
    props.remote_images or false,
    props.seed or false,
    props.leading_marker_hl or false,
    props.style or false,
    props.paper or false,
    normal.fg or false,
    normal.bg or false,
    box.editor and syntax.revision or false,
  })
  local children = {}
  local result = handle.item and handle.item.result
  ctx.use_effect(function()
    if box.buf and observers[box.buf] then schedule(observers[box.buf]) end
  end, { result or false })
  if result and result.offsets then
    local first, last = window(result, box.top or 0, box.height or 24)
    local used = 0
    for i = first, last do
      if i > 0 then
        local offset = result.offsets[i]
        if offset > used then
          children[#children + 1] = { comp = ui.col, props = { height = offset - used } }
        end
        children[#children + 1] = {
          comp = Page,
          key = result.pages[i],
          memo = true,
          props = { path = result.pages[i], cols = result.cols, rows = result.heights[i],
            result = result, owner = box, links = result.links and result.links[i], on_link = props.on_link },
        }
        used = offset + result.heights[i]
      end
    end
    if used < result.total_rows then
      children[#children + 1] = { comp = ui.col, props = { height = result.total_rows - used } }
    end
  elseif not box.near and status.result and status.result.total_rows then
    children[1] = { comp = ui.col, props = { height = status.result.total_rows } }
  else
    children[1] = props.fallback
      or { comp = ui.markdown, props = { text = props.text, source = props.source, on_link = props.on_link } }
    if status.error then
      children[2] = {
        comp = ui.label,
        props = { text = status.error.message:match("[^\n]+"), style = { text_hl = "DiagnosticWarn" } },
      }
    end
  end
  return { comp = ui.col, props = { on_viewport_layout = box.layout, grow = props.grow }, children = children }
end
