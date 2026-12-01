local function shape(box, occupied, cols, rows)
  local strips = require("fibrous.inline.widget_outline").plan(box, cols or 20, rows or 12, function(x, y)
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

  it("keeps both corner marks in each side gutter at the top of the screen", function()
    local frame = shape({ x = 4, y = 0, w = 5, h = 3 }, { [1] = { [3] = true } })
    assert.equal(4, #frame)
    assert.same({ x = 3, y = 0, h = 1, text = "╭" }, frame[1])
  end)

  it("fits the full frame inside the screen when both side gutters are unavailable", function()
    local frame = shape({ x = 0, y = 3, w = 20, h = 1 }, { [3] = { [0] = true } })
    assert.equal("╭" .. ("─"):rep(18) .. "╮", frame[1].text)
    assert.equal(0, frame[1].x)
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
