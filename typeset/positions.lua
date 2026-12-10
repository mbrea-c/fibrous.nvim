-- commonmark_x+sourcepos attaches source ranges to each outer block.
-- Remove the reader's transparent wrappers before the Typst writer sees them.
local function unwrap(node)
  if node.attributes.wrapper == "1" then
    return node.content
  end
end

function Pandoc(doc)
  local blocks = pandoc.Blocks({})
  for _, block in ipairs(doc.blocks) do
    local range = block.attributes and block.attributes["data-pos"]
    local line = range and tonumber(range:match("^(%d+):"))
    if line then
      local marker = (
        "#context [#metadata((line: %d, page: here().page(), "
        .. "y: here().position().y / 1pt)) <docshow-anchor>]"
      ):format(line)
      if block.t == "Header" then
        block.content:insert(1, pandoc.RawInline("typst", marker))
      else
        blocks:insert(pandoc.RawBlock("typst", marker))
      end
    end
    blocks:insert(block)
  end
  doc.blocks = blocks
  return doc:walk({ Span = unwrap, Div = unwrap })
end
