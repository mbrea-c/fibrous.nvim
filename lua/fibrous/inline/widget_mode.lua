-- Spatial navigation on the focused Fibrous canvas. Positions and distances below
-- are display cells. Convert to buffer byte columns only when placing the cursor.
local clip = require("fibrous.inline.clip")
local targets = require("fibrous.targets")
local M = { enabled = true }
local event = "FibrousWidgetModeChanged"

function M.toggle()
  M.enabled = not M.enabled
  vim.api.nvim_exec_autocmds("User", { pattern = event, modeline = false })
  vim.api.nvim_echo({ { "Fibrous widget mode " .. (M.enabled and "on" or "off") } }, false, {})
  return M.enabled
end

-- Neovim keymaps are buffer-local. A raw buffer can also be displayed in an
-- ordinary window, so lend the mapping to its buffer only while our window
-- has focus. Keep exact buffer-local mappings supplied by the app or user.
local windows = {}
local binding
local function unbind()
  if not binding then return end
  local old = binding
  binding = nil
  if vim.api.nvim_buf_is_valid(old.buf) then
    vim.api.nvim_buf_call(old.buf, function()
      if vim.fn.maparg(old.key, "n", false, true).callback == old.callback then
        vim.keymap.del("n", old.key, { buffer = old.buf })
      end
    end)
  end
end

local function bind_focused()
  local win, buf = vim.api.nvim_get_current_win(), vim.api.nvim_get_current_buf()
  if binding and binding.win == win and binding.buf == buf then return end
  unbind()
  if windows[win] ~= buf then return end
  local key = vim.g.fibrous_widget_mode_key
  if key == nil then key = "<Leader>w" end
  if type(key) ~= "string" or key == "" then return end
  key = vim.fn.keytrans(vim.keycode(key))
  if vim.fn.maparg(key, "n", false, true).buffer == 1 then return end
  local function toggle()
    if windows[vim.api.nvim_get_current_win()] ~= vim.api.nvim_get_current_buf() then
      -- A :noautocmd focus change bypassed WinLeave. Replay with the ordinary
      -- window's mapping after releasing ours.
      unbind()
      vim.api.nvim_feedkeys(vim.keycode(key), "im", false)
      return
    end
    M.toggle()
  end
  vim.keymap.set("n", key, toggle, { buffer = buf, desc = "Fibrous: toggle widget mode" })
  binding = { win = win, buf = buf, key = key, callback = toggle }
end

local key_group = vim.api.nvim_create_augroup("FibrousWidgetKey", { clear = true })
vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter", "VimEnter" }, { group = key_group, callback = bind_focused })
vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, { group = key_group, callback = unbind })

function M.register_window(win, buf)
  windows[win] = buf
  if vim.api.nvim_get_current_win() == win then bind_focused() end
  return function()
    if windows[win] == buf then
      windows[win] = nil
      if binding and binding.win == win then unbind() end
    end
  end
end

local function clamp(value, start, size)
  return math.max(start, math.min(value, start + size - 1))
end

local function intersection(box, bounds)
  local part = clip.intersect(box, bounds)
  if part.w > 0 and part.h > 0 then return part end
end

local function place_cursor(winid, x, y, viewport)
  local byte = vim.fn.virtcol2col(winid, y + 1, x + 1)
  local pos = { y + 1, math.max(0, byte - 1) }
  if not clip.contains(viewport, x, y) then
    vim.api.nvim_win_set_cursor(winid, pos)
    return
  end

  -- Placing the cursor on an already visible edge must not scroll it away.
  -- Save the window-local values so inherited margins stay inherited.
  local clearance = {
    scrolloff = math.min(y - viewport.y, viewport.y + viewport.h - 1 - y),
    sidescrolloff = math.min(x - viewport.x, viewport.x + viewport.w - 1 - x),
  }
  local opts, saved = vim.wo[winid], {}
  for name, cells in pairs(clearance) do
    if opts[name] > cells then
      saved[name] = opts[0][name]
      opts[0][name] = 0
    end
  end
  local ok, err = pcall(vim.api.nvim_win_set_cursor, winid, pos)
  for name, value in pairs(saved) do opts[0][name] = value end
  if not ok then error(err) end
end

local function target_at(boxes, x, y)
  for i = #boxes, 1, -1 do
    if clip.contains(boxes[i].box, x, y) then return boxes[i] end
  end
end

-- A native motion has already chosen a cell. Snap by display distance within
-- its new viewport, independently of the layout branch it came from.
local function nearest_cell(boxes, x, y)
  if target_at(boxes, x, y) then return x, y end
  local distance, hit_x, hit_y
  for _, target in ipairs(boxes) do
    local box = target.box
    local nx, ny = clamp(x, box.x, box.w), clamp(y, box.y, box.h)
    local score = (nx - x) ^ 2 + (ny - y) ^ 2
    if not distance or score < distance then
      distance, hit_x, hit_y = score, nx, ny
    end
  end
  return hit_x, hit_y
end

-- At the fork between two targets, only a row can be crossed horizontally
-- and only a column vertically. A deeper fork is local to the current group.
local function branch_rank(from, to, axis, sign)
  if not from or not to then return 0, 0 end
  while from.depth > to.depth do from = from.parent end
  while to.depth > from.depth do to = to.parent end
  if from == to then return from.depth, 0 end -- nested controls or inline spans
  while from.parent ~= to.parent do
    from, to = from.parent, to.parent
  end
  local steps = sign * (to.index - from.index)
  if from.axis == axis and steps > 0 then return from.parent.depth, steps end
end

-- Finish the local group before looking farther out. Within the next sibling
-- group, favor the remembered line of travel, then the nearest occupied box.
local function better(depth, steps, aligned, distance, best)
  if depth ~= best.depth then return depth > best.depth end
  if steps ~= best.steps then return steps < best.steps end
  if aligned ~= best.aligned then return aligned end
  return distance < best.distance
end

local function directional(boxes, x, y, key, preferred_x, preferred_y)
  local current = target_at(boxes, x, y)
  local vertical = key == "j" or key == "k"
  local sign = (key == "j" or key == "l") and 1 or -1
  local axis = vertical and "col" or "row"
  local aim_x, aim_y = vertical and preferred_x or x, vertical and y or preferred_y
  local best = { depth = -1 }
  for _, target in ipairs(boxes) do
    local box = target.box
    local nx, ny = clamp(aim_x, box.x, box.w), clamp(aim_y, box.y, box.h)
    local forward = sign * (vertical and ny - y or nx - x)
    if forward > 0 and not (current and target.node == current.node and target.span == current.span) then
      local depth, steps = branch_rank(current and current.branch, target.branch, axis, sign)
      if depth then
        local aligned = (vertical and nx == aim_x) or (not vertical and ny == aim_y)
        local distance = (nx - aim_x) ^ 2 + (ny - aim_y) ^ 2
        if better(depth, steps, aligned, distance, best) then
          best.depth, best.steps, best.aligned, best.distance = depth, steps, aligned, distance
          best.x, best.y = nx, ny
        end
      end
    end
  end
  return best.x, best.y
end

-- Later boxes win hit-testing. A child at the start of a card or an inline
-- link at the start of a button must not steal its parent's activation.
local function landing(boxes, first_fragment, hit_x, hit_y)
  local target = target_at(boxes, hit_x, hit_y)
  local spans = first_fragment[target.node]
  local part = spans and spans[target.span] or target
  local area = part.anchor
  for y = area.y, area.y + area.h - 1 do
    local x = area.x
    while x < area.x + area.w do
      local next_x = x
      for i = part.index + 1, #boxes do
        local box = boxes[i].box
        if clip.contains(box, x, y) then next_x = math.max(next_x, box.x + box.w) end
      end
      if next_x == x then return x, y end
      x = next_x
    end
  end
  return hit_x, hit_y
end

local title = { { " WIDGET ", "FibrousWidgetMode" } }

-- A popup may focus a borderless scrolling child. Use the closest free
-- Fibrous border so the badge stays clear of the child's controls.
local function border_for_indicator(win)
  local seen = {}
  while win and not seen[win] and vim.api.nvim_win_is_valid(win) do
    seen[win] = true
    local config = vim.api.nvim_win_get_config(win)
    local top = type(config.border) == "table" and config.border[2]
    if type(top) == "table" then top = top[1] end
    if top and top ~= "" and not config.title then return win end
    win = vim.w[win].fibrous_anchor
  end
end

local function show_indicator(winid, group)
  local frame = border_for_indicator(winid)
  if frame then
    vim.api.nvim_win_set_config(frame, { title = title, title_pos = "right" })
    return function()
      if vim.api.nvim_win_is_valid(frame) and vim.deep_equal(vim.api.nvim_win_get_config(frame).title, title) then
        vim.api.nvim_win_set_config(frame, { title = "" })
      end
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local label = "WIDGET"
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { label })
  local width = vim.api.nvim_win_get_width(winid)
  local badge = vim.api.nvim_open_win(buf, false, {
    relative = "win", win = winid, anchor = "NE", row = 0, col = width,
    width = math.min(width, #label), height = 1, border = "none",
    style = "minimal", focusable = false, noautocmd = true,
    zindex = math.max(99, (vim.api.nvim_win_get_config(winid).zindex or 0) + 1),
  })
  vim.wo[badge].winhighlight = "Normal:FibrousWidgetMode,NormalFloat:FibrousWidgetMode"
  local resize = vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      if not vim.api.nvim_win_is_valid(winid) or not vim.api.nvim_win_is_valid(badge) then return end
      local current = vim.api.nvim_win_get_width(winid)
      if current ~= width then
        width = current
        vim.api.nvim_win_set_config(badge, {
          relative = "win", win = winid, anchor = "NE", row = 0, col = width, width = math.min(width, #label),
        })
      end
    end,
  })
  return function()
    vim.api.nvim_del_autocmd(resize)
    if vim.api.nvim_win_is_valid(badge) then vim.api.nvim_win_close(badge, true) end
  end
end

---@param winid integer
---@param target FlushTarget
---@param subwins SubwinManager?
---@param cursor_cell fun(): integer?, integer?
---@param group integer
---@return {snap: fun(): boolean, layout: fun(damage: any), teardown: fun()}
function M.attach(winid, target, subwins, cursor_cell, group)
  local buf = target.bufnr
  local saved_maps, hide_indicator
  local preferred_x, preferred_y, last_x, last_y

  local outline = require("fibrous.inline.widget_outline").attach(winid, buf)
  local selection, selection_tree, queued, lookup

  local function include(part, box)
    local right = math.max(part.x + part.w, box.x + box.w)
    local bottom = math.max(part.y + part.h, box.y + box.h)
    part.x, part.y = math.min(part.x, box.x), math.min(part.y, box.y)
    part.w, part.h = right - part.x, bottom - part.y
  end

  -- Reuse the navigation walk on a keypress. Only look up the current target
  -- again when layout or the viewport changes independently of navigation.
  local function queue_outline(needs_lookup)
    lookup = lookup or needs_lookup
    if queued then return end
    local token = {}
    queued = token
    vim.schedule(function()
      if queued ~= token then return end
      queued = nil
      if not saved_maps or vim.api.nvim_get_current_win() ~= winid then return end
      if lookup then
        lookup = nil
        local y, x = cursor_cell()
        selection = nil
        if y then
          local spans = {}
          targets.visit_boxes(target.tree, function(node, box, run)
            if box.w <= 0 or box.h <= 0 then return end
            if run then
              local pieces = spans[node] or {}
              spans[node] = pieces
              if pieces[run.id] then include(pieces[run.id], box)
              else pieces[run.id] = vim.tbl_extend("force", {}, box) end
              if clip.contains(box, x, y) then selection = { node = node, rect = pieces[run.id] } end
            elseif clip.contains(box, x, y) then
              selection = { node = node, rect = box }
            end
          end, subwins and subwins.visit_subwindow, true)
        end
        selection_tree = target.tree
      end
      outline.show(selection and selection.rect)
    end)
  end

  local function layout(damage)
    if not saved_maps then return end
    local box = selection and selection.rect
    local node = selection and selection.node
    local changed = selection_tree ~= target.tree and (not node or not node.fiber or node.fiber._node ~= node)
    if changed or damage == nil or (damage and (not box or
      (damage.bot >= box.y - 1 and damage.top <= box.y + box.h))) then
      queue_outline(true)
    end
  end

  local function move(key, count)
    local y, x = cursor_cell()
    if not y then return end
    local vertical = key == "j" or key == "k"
    if not key or x ~= last_x or y ~= last_y then preferred_x, preferred_y = x, y end

    local info = vim.fn.getwininfo(winid)[1]
    local viewport = { x = vim.fn.winsaveview().leftcol, y = info.topline - 1,
      w = info.width - info.textoff, h = info.botline - info.topline + 1 }
    local boxes, first_fragment = {}, {}
    targets.visit_boxes(target.tree, function(node, box, run, content, branch)
      if box.w <= 0 or box.h <= 0 then return end
      local visible = intersection(box, viewport)
      -- A native motion has already positioned the viewport. Only a directional
      -- step may select a widget beyond its edge.
      if not visible and not key then return end
      local anchor = visible or box
      if content then anchor = intersection(anchor, content) or anchor end
      local part = { rect = box, box = key and box or visible, node = node, span = run and run.id,
        branch = branch, anchor = anchor, index = #boxes + 1 }
      boxes[part.index] = part
      if run and visible then
        local spans = first_fragment[node] or {}
        first_fragment[node] = spans
        spans[run.id] = spans[run.id] or part
      end
    end, subwins and subwins.visit_subwindow, true, key and { depth = 0 })
    local old_y, old_x = y, x
    for _ = 1, count do
      local hit_x, hit_y
      if key then
        hit_x, hit_y = directional(boxes, x, y, key, preferred_x, preferred_y)
      else
        hit_x, hit_y = nearest_cell(boxes, x, y)
      end
      if not hit_x then break end
      local nx, ny = landing(boxes, first_fragment, hit_x, hit_y)
      if key then
        if vertical then preferred_y = hit_y else preferred_x = hit_x end
      end
      if x == nx and y == ny then break end
      x, y = nx, ny
    end
    if y ~= old_y or x ~= old_x then
      place_cursor(winid, x, y, viewport)
    end
    last_y, last_x = cursor_cell()
    local hit = target_at(boxes, x, y)
    selection = hit
    if hit and hit.span then
      hit.rect = vim.tbl_extend("force", {}, hit.rect)
      for _, part in ipairs(boxes) do
        if part.node == hit.node and part.span == hit.span then include(hit.rect, part.rect) end
      end
    end
    selection_tree, lookup = target.tree, nil
    queue_outline(false)
  end

  -- CursorMoved can be deferred while Neovim drains typeahead. Also settle
  -- the last native motion before using its destination in a mapped command.
  local function snap()
    if not saved_maps or vim.api.nvim_get_current_win() ~= winid then return false end
    local y, x = cursor_cell()
    if y ~= last_y or x ~= last_x then move(nil, 1) end
    return true
  end

  -- Only override these keys while widget mode is active. Ordinary Normal
  -- mode gets the app's and user's mappings, including buffer-local callbacks.
  local function leave()
    if not saved_maps then return end
    local restore = saved_maps
    saved_maps, preferred_x, preferred_y, last_x, last_y = nil, nil, nil, nil, nil
    queued, lookup, selection, selection_tree = nil, nil, nil, nil
    outline.clear()
    hide_indicator()
    hide_indicator = nil
    if vim.api.nvim_win_is_valid(winid) then vim.w[winid].fibrous_widget_mode = nil end
    vim.cmd("redrawstatus")
    if not vim.api.nvim_buf_is_valid(buf) then return end
    vim.api.nvim_buf_call(buf, function()
      for key, mapping in pairs(restore) do
        if vim.fn.maparg(key, "n", false, true).callback == mapping.callback then
          vim.keymap.del("n", key, { buffer = buf })
          if mapping.previous.buffer == 1 then vim.fn.mapset("n", false, mapping.previous) end
        end
      end
    end)
  end

  local function bind(key, callback, desc)
    saved_maps[key] = { previous = vim.fn.maparg(key, "n", false, true), callback = callback }
    vim.keymap.set("n", key, callback, { buffer = buf, nowait = true, desc = desc })
  end

  local function refresh()
    if not M.enabled or vim.api.nvim_get_current_win() ~= winid
      or vim.api.nvim_get_current_buf() ~= buf or vim.api.nvim_get_mode().mode ~= "n" then
      leave()
      return
    end
    if saved_maps then return end
    saved_maps = {}
    for _, key in ipairs({ "h", "j", "k", "l" }) do
      bind(key, function()
        snap()
        move(key, vim.v.count1)
      end, "fibrous: move to widget")
    end
    hide_indicator = show_indicator(winid, group)
    vim.w[winid].fibrous_widget_mode = true
    vim.cmd("redrawstatus")
    -- A buffer mount attaches its interaction before its first layout.
    if target.tree then snap() else vim.schedule(snap) end
  end

  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = function()
    if saved_maps then queue_outline(false) end
  end })
  vim.api.nvim_create_autocmd("User", { group = group, pattern = event, callback = refresh })
  vim.api.nvim_create_autocmd({ "WinEnter", "BufEnter", "ModeChanged" }, {
    group = group, buffer = buf, callback = refresh,
  })
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, { group = group, buffer = buf, callback = leave })
  -- Scroll events can include a child whose visible widgets are projected onto
  -- this canvas. Ignore other windows, including our four display-only floats.
  vim.api.nvim_create_autocmd({ "WinScrolled", "WinResized", "VimResized" }, {
    group = group, callback = function(args)
      if not saved_maps then return end
      if args.event == "VimResized" then queue_outline(true) return end
      local function affects_selection(win)
        while win and vim.api.nvim_win_is_valid(win) do
          if win == winid then return true end
          win = vim.w[win].fibrous_anchor
        end
      end
      for key, value in pairs(vim.v.event) do
        if key == "windows" then
          for _, w in ipairs(value) do
            if affects_selection(w) then queue_outline(true) return end
          end
        elseif affects_selection(tonumber(key)) then
          queue_outline(true)
          return
        end
      end
    end,
  })
  refresh()

  local unregister = M.register_window(winid, buf)
  return { snap = snap, layout = layout, teardown = function()
    unregister()
    leave()
  end }
end

return M
