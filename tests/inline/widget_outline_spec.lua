local function shape(box, occupied, cols, rows)
  local bounds = { x = 0, y = 0, w = cols or 20, h = rows or 12 }
  local strips = require("fibrous.inline.widget_outline").plan(box, bounds, function(x, y)
    assert.truthy(x >= 0 and x < bounds.w and y >= 0 and y < bounds.h)
    return occupied[y] and occupied[y][x] or false
  end)
  return strips
end

describe("widget selection outline", function()
  local box = { x = 4, y = 3, w = 5, h = 3 }
  it("uses one budget across both horizontal edges and checks the side columns", function()
    local ink = { [2] = { [4] = true }, [6] = { [8] = true } }
    local full = shape(box, ink)
    assert.equal(4, #full)
    assert.equal("╭─────╮", full[1].text)
    ink[2][5] = true
    local sides = shape(box, ink)
    assert.equal(2, #sides)
    assert.equal(3, sides[1].h)
    ink[4] = { [3] = true }
    local corners = shape(box, ink)
    assert.equal(4, #corners)
    for _, strip in ipairs(corners) do assert.equal(1, vim.fn.strdisplaywidth(strip.text) * strip.h) end
    ink[2], ink[6] = nil, nil
    assert.equal("╭", shape(box, ink)[1].text)
  end)

  it("clips missing corners at the original screen edges", function()
    local frame = shape({ x = 4, y = 0, w = 5, h = 3 }, { [1] = { [3] = true } })
    assert.same({
      { x = 3, y = 3, h = 1, text = "╰" }, { x = 9, y = 3, h = 1, text = "╯" },
    }, frame)
    frame = shape({ x = 0, y = 3, w = 20, h = 1 }, { [3] = { [0] = true } })
    assert.same({
      { x = 0, y = 2, h = 1, text = ("─"):rep(20) },
      { x = 0, y = 4, h = 1, text = ("─"):rep(20) },
    }, frame)
    frame = shape({ x = 18, y = 10, w = 4, h = 5 }, {})
    assert.same({
      { x = 17, y = 9, h = 1, text = "╭──" }, { x = 17, y = 10, h = 2, text = "│" },
    }, frame)
  end)

  it("keeps a top-row toolbar control between its side floats in a real TUI", function()
    local path = vim.fn.tempname()
    require("fibrous.bench.termdraw").drive({
      rtp = { vim.fn.getcwd() },
      init = ([[
        vim.o.showtabline = 0
        local api = vim.api
        local ui = require("fibrous.inline.components")
        local h = require("fibrous.inline.mount").buffer(function()
          return { comp = ui.row, children = {
            { comp = ui.label, props = { text = "Paper  " } },
            { comp = ui.checkbox, props = { label = "Lock", checked = true } },
          } }
        end, {}, { winid = api.nvim_get_current_win(), mode = "fixed" })
        h.focus()
        vim.keymap.set("n", "Q", function()
          local marks = {}
          for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
            if vim.w[w].fibrous_widget_outline then
              local pos = api.nvim_win_get_position(w)
              local glyph = api.nvim_buf_get_lines(api.nvim_win_get_buf(w), 0, 1, false)[1]
              marks[#marks+1] = { pos[1], glyph }
            end
          end
          vim.fn.writefile({ vim.json.encode(marks) }, %q)
        end)
      ]]):format(path),
      steps = { { send = "Q", wait_ms = 120 } },
    })
    local marks = vim.json.decode(vim.fn.readfile(path)[1])
    vim.fn.delete(path)
    local sides, bottom = 0, false
    for _, mark in ipairs(marks) do
      if mark[1] == 0 then
        assert.equal("│", mark[2])
        sides = sides + 1
      elseif mark[1] == 1 then
        bottom = mark[2]:find("─", 1, true) ~= nil
      end
    end
    assert.equal(2, sides)
    assert.is_true(bottom)
  end)

  it("traces decorative borders inside and outside a floating canvas", function()
    local api = vim.api
    local buf = api.nvim_create_buf(false, true)
    local win = api.nvim_open_win(buf, false, { relative = "editor", row = 3, col = 5,
      width = 9, height = 4, border = "double", style = "minimal" })
    api.nvim_buf_set_lines(buf, 0, -1, false, { " ╭┄┄┄┄┄╮", " ╎hello┃", " ╎world┃", " ╰━━━━━╯" })
    local outline = require("fibrous.inline.widget_outline").attach(win, buf)
    local function top_edge(box)
      vim.cmd.redraw()
      outline.show(box)
      for _, w in ipairs(api.nvim_tabpage_list_wins(0)) do
        if vim.w[w].fibrous_widget_outline == win then
          local line = api.nvim_buf_get_lines(api.nvim_win_get_buf(w), 0, 1, false)[1]
          if line:find("─", 1, true) then return true end
        end
      end
      return false
    end
    local inside = top_edge({ x = 2, y = 1, w = 5, h = 2 })
    outline.clear()
    local outside = top_edge({ x = 0, y = 0, w = 9, h = 4 })
    outline.clear()
    api.nvim_win_close(win, true)
    api.nvim_buf_delete(buf, { force = true })
    assert.is_true(inside)
    assert.is_true(outside)
  end)

  it("shows the selection foreground on each underlying surface color in the terminal", function()
    local api = vim.api
    local original = api.nvim_get_current_buf()
    local buf = api.nvim_create_buf(false, true)
    api.nvim_set_current_buf(buf)
    local init = vim.fn.tempname()
    vim.fn.writefile(vim.split([[
      vim.o.termguicolors = true
      local api = vim.api
      api.nvim_set_hl(0, "Normal", { bg = 0x101820 })
      api.nvim_set_hl(0, "PanelTest", { bg = 0x384050 })
      api.nvim_set_hl(0, "AccentTest", { bg = 0x704020 })
      api.nvim_set_hl(0, "FibrousWidgetMode", { fg = 0x00ee55, bg = 0x449911 })
      api.nvim_buf_set_lines(0, 0, -1, false, { "", "", "", (" "):rep(24) })
      vim.fn.matchaddpos("AccentTest", { { 4, 9, 6 } })
      local b = api.nvim_create_buf(false, true)
      local w = api.nvim_open_win(b, true, { relative = "editor", row = 4, col = 6,
        width = 12, height = 5, style = "minimal", border = "none" })
      vim.wo[w].winhighlight = "NormalFloat:PanelTest"
      api.nvim_buf_set_lines(b, 0, -1, false, { "           ", "  entry", "", "", "" })
      api.nvim_buf_set_extmark(b, api.nvim_create_namespace("accent"), 0, 4,
        { end_col = 7, hl_group = "AccentTest" })
      local outline = require("fibrous.inline.widget_outline").attach(w, b)
      vim.keymap.set("n", "Q", function() outline.show({ x = 2, y = 1, w = 5, h = 1 }) end)
      vim.keymap.set("n", "R", function() outline.show({ x = 2, y = 0, w = 5, h = 3 }) end)
    ]], "\n"), init)
    -- Read the child TUI's composited colors from a terminal buffer. Inspecting
    -- its default screen grid directly would read beneath the floating panel.
    api.nvim__inspect_cell(1, 0, 0)
    local job = vim.fn.jobstart({ vim.v.progpath, "--clean", "-n", "--cmd", "set rtp^=" .. vim.fn.getcwd(),
      "-c", "luafile " .. init }, { term = true })
    local function cell(x, y)
      vim.cmd.redraw()
      return api.nvim__inspect_cell(1, y or 4, x)
    end
    local function colors()
      return { cell(8)[2].background, cell(10)[2].background }
    end
    local ready = vim.wait(2500, function() return cell(10)[2].background == 0x704020 end)
    local before = colors()
    vim.fn.chansend(job, "Q")
    local shown = vim.wait(2500, function() return cell(8)[1] == "─" end)
    local after, fg = colors(), cell(8)[2].foreground
    local external_bg = cell(9, 3)[2].background
    vim.fn.chansend(job, "R")
    local outside = vim.wait(2500, function() return cell(9, 3)[1] == "─" end)
    local external_after = cell(9, 3)[2].background
    vim.fn.jobstop(job)
    api.nvim_set_current_buf(original)
    api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(init)
    assert.is_true(ready)
    assert.is_true(shown)
    assert.same({ 0x384050, 0x704020 }, before)
    assert.same(before, after)
    assert.equal(0x00ee55, fg)
    assert.is_true(outside)
    assert.same({ 0x704020, 0x704020 }, { external_bg, external_after })
  end)

  it("leaves the floats alone on unrelated updates and follows a stationary target's resize", function()
    local path = vim.fn.tempname()
    local result = require("fibrous.bench.termdraw").drive({
      rtp = { vim.fn.getcwd() },
      init = ([[
        local ui = require("fibrous.inline.components")
        local tick
        local function counter(ctx)
          local state = ctx.use_state(0)
          tick = function() state.set(state.get() + 1) end
          return { comp = ui.label, props = { text = tostring(state.get()) } }
        end
        local h = require("fibrous.inline.mount").floating(function(_, props)
          return { comp = ui.col, props = { gap = 2 }, children = {
            { comp = ui.row, children = {
              { comp = ui.label, props = { text = "go", width = props.width, widget_mode_target = true } },
            } },
            { comp = counter },
          } }
        end, { width = 5 }, { width = 22, height = 8 })
        h.focus()
        local writes, saved = 0, vim.api.nvim_win_set_config
        vim.api.nvim_win_set_config = function(win, config)
          if vim.w[win].fibrous_widget_outline then writes = writes + 1 end
          return saved(win, config)
        end
        vim.keymap.set("n", ",a", tick)
        vim.keymap.set("n", ",b", function() h.set_props({ width = 12 }) end)
        vim.keymap.set("n", "Q", function()
          local ids, left, right = {}, math.huge, 0
          for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            if vim.w[w].fibrous_widget_outline then
              local buf = vim.api.nvim_win_get_buf(w)
              ids[#ids+1] = { w, vim.api.nvim_buf_get_changedtick(buf) }
              local x = vim.api.nvim_win_get_position(w)[2]
              left = math.min(left, x)
              right = math.max(right, x + vim.api.nvim_win_get_width(w))
            end
          end
          vim.fn.writefile({ vim.json.encode({ ids, writes, right - left }) }, %q, "a")
        end)
      ]]):format(path),
      steps = { { send = "Q", wait_ms = 100 }, { wait_ms = 120 }, { send = ",a", wait_ms = 120 },
        { send = "Q", wait_ms = 100 }, { send = ",b", wait_ms = 120 }, { send = "Q", wait_ms = 80 } },
    })
    local seen = vim.tbl_map(vim.json.decode, vim.fn.readfile(path))
    vim.fn.delete(path)
    assert.equal(3, #seen)
    assert.truthy(#seen[1][1] > 0)
    assert.equal(0, result.steps[2].bytes)
    assert.same(seen[1], seen[2])
    assert.equal(7, seen[3][3] - seen[1][3])
  end)

  it("transfers the visible outline to a child canvas and clears it outside Fibrous", function()
    local path = vim.fn.tempname()
    require("fibrous.bench.termdraw").drive({
      rtp = { vim.fn.getcwd() },
      init = ([[
        local mount = require("fibrous.inline.mount")
        local ui = require("fibrous.inline.components")
        local editor = vim.api.nvim_get_current_win()
        local function label(text, target)
          return { comp = ui.label, props = { text = text, width = 7, widget_mode_target = target } }
        end
        local h = mount.floating(function()
          return { comp = ui.col, children = {
            label("one", true), label(" ", false),
            { comp = ui.container, props = { height = 4, widget_mode_opaque = true },
              children = { label("inner", true), label(" ", false), label("second", true) } },
          } }
        end, {}, { width = 22, height = 8 })
        h.focus()
        local parent = vim.api.nvim_get_current_win()
        local function sample()
          vim.cmd.redraw()
          local owner = vim.api.nvim_get_current_win()
          local name = owner == parent and "parent" or owner == editor and "editor" or "child"
          local count, first = 0, nil
          for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            if vim.w[w].fibrous_widget_outline then
              assert(vim.w[w].fibrous_widget_outline == owner, "stale owner")
              local pos = vim.api.nvim_win_get_position(w)
              local glyph = vim.fn.screenstring(pos[1] + 1, pos[2] + 1)
              assert(("╭╮╰╯─│"):find(glyph, 1, true) and glyph ~= "", "unexpected glyph " .. glyph)
              local config = vim.api.nvim_win_get_config(w)
              assert(not config.focusable and not config.mouse)
              first = math.min(first or pos[1], pos[1])
              count = count + 1
            end
          end
          return { name, count, first or -1 }
        end
        local path = %q
        vim.keymap.set("n", "Q", function()
          local ok, value = pcall(sample)
          vim.fn.writefile({ vim.json.encode(ok and value or (value .. " " .. vim.v.errmsg)) }, path, "a")
        end)
        vim.keymap.set("n", ",x", function() vim.api.nvim_set_current_win(editor) end)
        vim.keymap.set("n", "Z", function() vim.api.nvim_set_current_win(parent) end)
        vim.keymap.set("n", "T", require("fibrous.inline.widget_mode").toggle)
      ]]):format(path),
      steps = vim.tbl_map(function(keys) return { send = keys, wait_ms = 120 } end,
        { "Q", "j", "\r", "Q", "j", "Q", "\027", "Q", "T", "Q", "T", "Q", ",x", "Q", "Z", "Q" }),
    })
    local seen = vim.tbl_map(vim.json.decode, vim.fn.readfile(path))
    vim.fn.delete(path)
    local states = {}
    for _, s in ipairs(seen) do
      assert.equal("table", type(s), vim.inspect(s))
      states[#states + 1] = { s[1], s[2] > 0 }
    end
    assert.same({ { "parent", true }, { "child", true }, { "child", true }, { "parent", true },
      { "parent", false }, { "parent", true }, { "editor", false }, { "parent", true } }, states)
    assert.truthy(seen[3][3] > seen[2][3])
  end)
end)
