local M = { colors = { "Editor", "Print", "Paper" } }
function M.valid_size(size)
  return type(size) == "number" and size > 0 and size < math.huge
end

function M.normalize(values)
  vim.validate("typeset style", values, "table")
  local style = vim.tbl_extend("force", { colors = "Editor", page_numbering = false }, vim.deepcopy(values))
  vim.validate("style.heading_numbering", style.heading_numbering, "boolean", true)
  vim.validate("style.page_numbering", style.page_numbering, "boolean")
  assert(vim.tbl_contains(M.colors, style.colors), "typeset: style.colors must be Editor, Print or Paper")
  assert(
    style.font_size == nil or M.valid_size(style.font_size),
    "typeset: font_size must be a positive number"
  )
  for _, key in ipairs({ "body_font", "heading_font", "code_font" }) do
    if style[key] ~= nil then
      vim.validate("style." .. key, style[key], "string")
      style[key] = vim.trim(style[key])
      assert(style[key] ~= "" and not style[key]:find("%c"), "typeset: expected a font family in " .. key)
    end
  end
  if style.paper_effects ~= nil then style.paper_effects = require("fibrous.typeset.paper").settings(style.paper_effects) end
  return style
end
return M
