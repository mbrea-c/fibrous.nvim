local M = {}
M.default_dpi = 120
M.printer_dpis = { 72, 96, 120, 180, 240, 300 }
M.defaults = {
  grain = { on = true, amount = 67 },
  bleed = { on = true, amount = 55 },
  crease = { on = true, amount = 42, count = 24 },
  coffee = { on = true, amount = 46, count = 24 },
}
function M.settings(values)
  vim.validate("paper_effects", values, "table", true)
  local result = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), values or {})
  for key, default in pairs(M.defaults) do
    local effect = result[key]
    vim.validate("paper_effects." .. key, effect, "table")
    vim.validate(key .. ".on", effect.on, "boolean")
    assert(
      type(effect.amount) == "number"
        and effect.amount % 1 == 0
        and effect.amount >= 0
        and effect.amount <= 100,
      key .. " strength must be an integer from 0 to 100"
    )
    if default.count then
      assert(vim.tbl_contains({ 1, 2, 6, 24 }, effect.count), key .. " frequency must be 1, 2, 6 or 24")
    end
  end
  if result.printer_dpi == nil then result.printer_dpi = M.default_dpi end
  assert(vim.tbl_contains(M.printer_dpis, result.printer_dpi), "unsupported Paper printer DPI")
  return result
end
return M
