-- Pandoc identifies the actual code blocks, including nested fences. Only
-- Neovim has the user's parsers, highlight queries and resolved colorscheme.
local M = { revision = 0 }
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("FibrousTypesetPalette", { clear = true }),
  callback = function() M.revision = M.revision + 1 end,
})

local function literal(text)
  return '"' .. text:gsub('[%c\\"]', function(c)
    if c == '"' or c == "\\" then return "\\" .. c end
    return ("\\u{%x}"):format(c:byte())
  end) .. '"'
end

local function attributes(group)
  while group do
    local hl = vim.api.nvim_get_hl(0, { name = group, link = false, create = false })
    if next(hl) then return hl end
    group = group:match("^(.*)%.[^.]+$")
  end
  return {}
end

function M.inline_code_color(background)
  local hl = attributes("@markup.raw.markdown_inline")
  return hl.reverse and (hl.bg or background) or hl.fg
end

local function styled(text, hl)
  local args = {}
  local fg = hl.reverse and hl.bg or hl.fg
  if fg then args[#args + 1] = ('fill: rgb("#%06x")'):format(fg) end
  if hl.bold then args[#args + 1] = 'weight: "bold"' end
  if hl.italic then args[#args + 1] = 'style: "italic"' end
  args[#args + 1] = literal(text)
  local content = "text(" .. table.concat(args, ", ") .. ")"
  if hl.underline then content = "underline(" .. content .. ")" end
  if hl.strikethrough then content = "strike(" .. content .. ")" end
  return content
end

local function fence(block, palette)
  local text = block.text
  local plain = "raw(block: true, " .. literal(text) .. ")"
  local label = block.language:lower()
  if not label:match("^[%w_+#.%-]+$") then return plain end
  local ts = vim.treesitter.language
  local lang = ts.get_lang(label) or label
  local highlighter = require("fibrous.doc.highlight")
  local ok, lines = pcall(highlighter.code_lines, text, lang, true)
  if not ok or not lines then
    local ft = vim.filetype.match({ filename = "code." .. label })
    if not ft or (ts.get_lang(ft) or ft) == lang then return plain end
    ok, lines = pcall(highlighter.code_lines, text, ts.get_lang(ft) or ft, true)
    if not ok or not lines then return plain end
  end
  local rendered = {}
  local has_tabs = text:find("\t", 1, true)
  for i, line in ipairs(lines) do
    local parts, column = {}, 0
    for _, span in ipairs(line) do
      local value = type(span) == "table" and span[1] or span
      local group = type(span) == "table" and span.hl
      -- Match Typst raw's two-column tab stops across capture boundaries.
      if has_tabs then
        local pieces = vim.split(value, "\t", { plain = true })
        for j, piece in ipairs(pieces) do
          local pad = j > 1 and 2 - column % 2 or 0
          pieces[j] = string.rep(" ", pad) .. piece
          column = column + pad + vim.fn.strchars(piece)
        end
        value = table.concat(pieces)
      end
      if group and not palette[group] then palette[group] = attributes(group) end
      parts[#parts + 1] = styled(value, palette[group] or {})
    end
    rendered[i] = #parts > 0 and table.concat(parts, " + ") or "[]"
  end
  return "{\nlet lines = (" .. table.concat(rendered, ",\n") .. ",)\n"
    .. "show raw.line: line => lines.at(line.number - 1)\n" .. plain .. "\n}"
end

function M.definitions(blocks)
  local values, palette = {}, {}
  for i, block in ipairs(blocks) do values[i] = fence(block, palette) end
  return "#let fibrous-fences = (" .. table.concat(values, ",\n") .. ",)\n"
end

return M
