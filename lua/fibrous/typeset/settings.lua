local api = vim.api
local ui = require("fibrous.inline.components")
local mount = require("fibrous.inline.mount")
local config = require("fibrous.typeset.style")
local render = require("fibrous.typeset.render")
local paper = require("fibrous.typeset.paper")
local M = {}

local automatic = "Automatic"
local font_presets = vim.list_extend({ automatic }, require("fibrous.typeset.fonts").generic)
local fonts =
  { { "Body font", "body_font" }, { "Heading font", "heading_font" }, { "Code font", "code_font" } }

local function popup_width()
  return math.max(1, math.min(50, vim.o.columns - 4))
end

function M.open(style, callbacks)
  local original = vim.deepcopy(style)
  local current = original
  local function change(value)
    current = vim.deepcopy(value)
    callbacks.change(current)
  end
  local draft = vim.deepcopy(original)
  local applied, previewed = false, false
  local size = draft.font_size and tostring(draft.font_size) or automatic
  local opts = { width = popup_width(), mode = "scroll", border = "rounded", zindex = 80 }
  local choices = font_presets
  local allow_unlisted = true
  local message, handle, resize_autocmd
  local font_status = "Loading fonts…"

  local function fit()
    local usable = vim.o.lines - vim.o.cmdheight
    local rows = api.nvim_buf_line_count(handle.bufnr)
    local height = math.max(1, math.min(rows, usable - 2))
    local row = math.max(0, math.floor((usable - height - 2) / 2))
    local col = math.max(0, math.floor((vim.o.columns - opts.width - 2) / 2))
    if opts.height ~= height or opts.row ~= row or opts.col ~= col
      or api.nvim_win_get_width(handle.winid) ~= opts.width then
      opts.height, opts.row, opts.col = height, row, col
      handle.relayout()
    end
    -- Neovim can keep the old scroll offset after the whole form fits again.
    if rows <= height and vim.fn.getwininfo(handle.winid)[1].topline > 1 then
      api.nvim_win_call(handle.winid, function() vim.fn.winrestview({ topline = 1 }) end)
    end
  end

  local function redraw()
    opts.width = popup_width()
    handle.set_props({})
    fit()
  end

  local function preview()
    if draft.colors == "Paper" then
      draft.paper_effects = paper.settings(draft.paper_effects)
    end
    if previewed or draft.colors == "Paper" then
      local style = vim.deepcopy(original)
      style.colors, style.paper_effects = draft.colors, vim.deepcopy(draft.paper_effects)
      if not vim.deep_equal(style, current) then
        previewed = true
        change(style)
      end
    end
    redraw()
  end

  local function close()
    handle.unmount()
  end

  local function apply()
    local number = tonumber(size)
    if size ~= automatic and not config.valid_size(number) then
      message = "Enter a positive size in points."
      redraw()
      return
    end
    applied = true
    draft.font_size = number
    if not vim.deep_equal(draft, current) then
      change(draft)
    end
    close()
  end

  local function field(label, value, options, free_text, select)
    local stacked = opts.width < 30
    local field_width = math.max(1, opts.width - (stacked and 2 or 16))
    return {
      comp = stacked and ui.col or ui.row,
      props = { gap = stacked and 0 or 1 },
      children = {
        { comp = ui.label, props = { text = label, width = 13 } },
        {
          comp = ui.dropdown,
          props = {
            value = value,
            options = options,
            width = field_width,
            free_text = free_text,
            max_height = 5,
            on_select = select,
          },
        },
      },
    }
  end

  local function checkbox(label, key)
    return {
      comp = ui.checkbox,
      props = {
        label = label,
        checked = draft[key] == true or (key == "heading_numbering" and draft[key] == nil and draft.colors == "Paper"),
        on_toggle = function(checked)
          draft[key] = checked
          redraw()
        end,
      },
    }
  end

  local function form()
    local rows = {}
    for _, spec in ipairs(fonts) do
      local key = spec[2]
      rows[#rows + 1] = field(spec[1], draft[key] or automatic, choices, allow_unlisted, function(value)
        if value == automatic or value == "" then
          draft[key] = nil
        else
          draft[key] = value
        end
      end)
    end
    local sizes = { automatic, "9", "10", "11", "12", "14", "16", "18", "20", "24" }
    if not vim.tbl_contains(sizes, size) then
      sizes[#sizes + 1] = size
    end
    rows[#rows + 1] = field("Size (pt)", size, sizes, true, function(value)
      size = value
    end)
    rows[#rows + 1] = field("Colors", draft.colors, config.colors, false, function(value)
      draft.colors = value
      preview()
    end)
    if draft.colors == "Paper" then
      draft.paper_effects = draft.paper_effects or paper.settings()
      rows[#rows + 1] =
        { comp = ui.label, props = { text = "Paper settings", style = { text_hl = "Title" } } }
      rows[#rows + 1] = field("Printer DPI", tostring(draft.paper_effects.printer_dpi or paper.default_dpi),
        vim.tbl_map(tostring, paper.printer_dpis), false, function(value)
          draft.paper_effects.printer_dpi = tonumber(value)
          preview()
        end)
      for _, item in ipairs({
        { "grain", "Fibre texture" },
        { "bleed", "Ink bleed" },
        { "crease", "Creases" },
        { "coffee", "Coffee stains" },
      }) do
        local effect = draft.paper_effects[item[1]]
        rows[#rows + 1] = {
          comp = ui.checkbox,
          props = {
            label = item[2],
            checked = effect.on,
            on_toggle = function(on)
              effect.on = on
              preview()
            end,
          },
        }
        if effect.on then
          rows[#rows + 1] = field(
            "Strength (%)",
            tostring(effect.amount),
            { "0", "25", "50", "75", "100" },
            true,
            function(value)
              local amount = tonumber(value)
              if amount and amount % 1 == 0 and amount >= 0 and amount <= 100 then
                effect.amount, message = amount, nil
                preview()
              else
                message = "Enter a whole percentage from 0 to 100."
                redraw()
              end
            end
          )
          if effect.count then
            rows[#rows + 1] = field(
              "Per 24 sheets",
              tostring(effect.count),
              { "1", "2", "6", "24" },
              false,
              function(value)
                effect.count = tonumber(value)
                preview()
              end
            )
          end
        end
      end
    end
    rows[#rows + 1] = checkbox("Number headings", "heading_numbering")
    if callbacks.page_numbers ~= false then
      rows[#rows + 1] = checkbox("Show page numbers", "page_numbering")
    end
    if message or font_status then
      rows[#rows + 1] = {
        comp = ui.label,
        props = {
          text = message or font_status,
          style = { text_hl = message and "DiagnosticWarn" or "Comment" },
        },
      }
    end
    rows[#rows + 1] = {
      comp = ui.row,
      props = { gap = 2 },
      children = {
        { comp = ui.button, props = { label = "Apply", on_press = apply } },
        { comp = ui.button, props = { label = "Cancel", on_press = close } },
      },
    }
    return { comp = ui.col, props = { style = { padding = 1 } }, children = rows }
  end

  opts.on_unmount = function()
    api.nvim_del_autocmd(resize_autocmd)
    if previewed and not applied and not vim.deep_equal(original, current) then
      change(original)
    end
    if callbacks.close then callbacks.close() end
  end
  handle = mount.floating(form, {}, opts)
  fit()
  resize_autocmd = api.nvim_create_autocmd("VimResized", { callback = function()
    if api.nvim_win_is_valid(handle.winid) then
      redraw()
    end
  end })
  api.nvim_win_set_config(handle.winid, { title = callbacks.title or " Preview settings ", title_pos = "center" })
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, close, { buffer = handle.bufnr, nowait = true })
  end
  -- Start widget navigation at the first field, even when the action buttons
  -- are closer to the upper-left cell than the value column is.
  local stacked = opts.width < 30
  api.nvim_win_set_cursor(handle.winid, { stacked and 3 or 2, stacked and 1 or 15 })
  handle.focus()
  render.fonts(function(installed)
    if not api.nvim_win_is_valid(handle.winid) then
      return
    end
    local unique = {}
    for _, name in ipairs(installed or {}) do
      unique[name] = true
    end
    for _, spec in ipairs(fonts) do
      local name = draft[spec[2]]
      if name then
        unique[name] = true
      end
    end
    for _, preset in ipairs(font_presets) do
      unique[preset] = nil
    end
    local names = vim.tbl_keys(unique)
    table.sort(names)
    choices = vim.list_extend(vim.list_slice(font_presets), names)
    allow_unlisted = not installed or #installed == 0
    font_status = allow_unlisted and "Font list unavailable. Type a family name." or nil
    redraw()
  end)
  return handle
end

return M
