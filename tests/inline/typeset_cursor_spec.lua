describe("typeset cursor in the TUI", function()
  it("exposes one cell on both a canvas image and a virtual-text page", function()
    local log = vim.fn.tempname()
    require("fibrous.bench.termdraw").measure({
      cols = 40, rows = 10, frames = 2, rtp = { vim.fn.getcwd() },
      init = ([[
        vim.opt.virtualedit = "all"
        local api = vim.api
        local cell = require("fibrous.image.kitty").cell
        local strip = cell(0, 0) .. cell(0, 1) .. cell(0, 2)
        api.nvim_buf_set_lines(0, 0, -1, false, {strip, ""})
        api.nvim_buf_set_extmark(0, api.nvim_create_namespace("cursor fixture"), 1, 0, {
          virt_text = {{strip, "Normal"}}, virt_text_pos = "overlay",
        })
        require("fibrous.typeset.cursor").watch(api.nvim_get_current_buf(), function(row, col)
          return row < 2 and col < 3
        end)
        _G.FRAME = function(row)
          if row == 1 then api.nvim_win_set_cursor(0, {1, #cell(0, 0)})
          else vim.fn.setpos(".", {0, 2, 1, 1}) end
          api.nvim_exec_autocmds("CursorMoved", {buffer = 0})
          vim.cmd("redraw!")
          local function code(y, x) return vim.fn.screenchar(y, x) end
          vim.fn.writefile({ table.concat({code(row, 1), code(row, 2), code(row, 3),
            code(3 - row, 2)}, ",") }, %q, "a")
        end
      ]]):format(log),
    })
    local captures = vim.fn.readfile(log)
    vim.fn.delete(log)
    local placeholder = 0x10eeee
    local expected = table.concat({placeholder, 32, placeholder, placeholder}, ",")
    assert.same({expected, expected}, captures)
  end)
end)
