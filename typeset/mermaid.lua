local cache = os.getenv("FIBROUS_TYPESET_DIAGRAM_CACHE")
local executable = os.getenv("FIBROUS_TYPESET_MMDR") or "mmdr"
local theme = os.getenv("FIBROUS_TYPESET_DIAGRAM_THEME") or "default"
local refs = {}

return function(block, definitions, cached)
  local key = pandoc.utils.sha1(theme .. "\0" .. block.text)
  if refs[key] == nil then
    local svg = cached(cache, "mermaid-", key, function()
      local ok, data = pcall(pandoc.pipe, executable, { "-i", "-", "--theme", theme }, block.text)
      if ok and #data <= 8 * 1024 * 1024 and data:find("<svg", 1, true) then return data end
    end, 86400)
    if svg then
      local name = "fibrous-diagram-" .. (#definitions + 1)
      definitions[#definitions + 1] = "#let " .. name .. " = image(bytes(" .. pandoc.json.encode(svg) .. "), format: \"svg\")"
      refs[key] = name
    else
      refs[key] = false
    end
  end
  if refs[key] then return pandoc.RawBlock("typst", "#align(center, " .. refs[key] .. ")") end
end
