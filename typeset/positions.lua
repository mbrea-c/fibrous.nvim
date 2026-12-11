-- commonmark_x+sourcepos attaches source ranges to each outer block.
-- Remove the reader's transparent wrappers before the Typst writer sees them.
local function unwrap(node)
  if node.attributes.wrapper == "1" then
    return node.content
  end
end

-- With sourcepos, CommonMark gives each bracket its own source span. A
-- backslash-escaped bracket spans two columns and must stay literal.
local function marker_char(span)
  if not span or span.t ~= "Span" or span.attributes.wrapper ~= "1" then return end
  local a, x, b, y = (span.attributes["data-pos"] or ""):match("^(%d+):(%d+)%-(%d+):(%d+)$")
  if a == b and x and tonumber(y) == tonumber(x) + 1 then
    return pandoc.utils.stringify(span)
  end
end

local function task_start(item)
  local block = item[1]
  if block and block.t == "Div" and block.attributes.wrapper == "1" then block = block.content[1] end
  if not block or (block.t ~= "Plain" and block.t ~= "Para") then return end
  local content = block.content
  local state = marker_char(content[2])
  if marker_char(content[1]) ~= "[" or marker_char(content[3]) ~= "]"
    or (state ~= " " and state ~= "x" and state ~= "X") then return end
  local separator = content[4]
  if separator and not pandoc.utils.stringify(separator):match("^%s+$") then return end
  for _ = 1, separator and 4 or 3 do content:remove(1) end
  block.content = content
  return state ~= " ", block
end

local function tasks(list)
  local result, ordinary = pandoc.Blocks({}), {}
  local function flush()
    if #ordinary > 0 then
      result:insert(pandoc.BulletList(ordinary))
      ordinary = {}
    end
  end
  for _, item in ipairs(list.content) do
    local checked = task_start(item)
    if checked == nil then
      ordinary[#ordinary + 1] = item
    else
      flush()
      result:insert(pandoc.RawBlock("typst", "#docshow-task(" .. tostring(checked) .. ")["))
      result:extend(item)
      result:insert(pandoc.RawBlock("typst", "]"))
    end
  end
  flush()
  return result
end

local function ordered_tasks(list)
  for _, item in ipairs(list.content) do
    local checked, block = task_start(item)
    if block then
      block.content:insert(1, pandoc.Space())
      block.content:insert(1, pandoc.RawInline("typst", "#docshow-box(" .. tostring(checked) .. ")"))
    end
  end
  return list
end

local function strong_blocks(blocks)
  for _, p in ipairs(blocks) do
    if p.t == "Para" or p.t == "Plain" then p.content = { pandoc.Strong(p.content) } end
  end
end

local function table_header(tbl)
  for _, row in ipairs(tbl.head.rows) do
    for _, cell in ipairs(row.cells) do strong_blocks(cell.contents) end
  end
  return tbl
end

local alerts = { note = "Note", tip = "Tip", important = "Important", warning = "Warning", caution = "Caution" }

-- Pandoc recognises the marker on its own line. Fold the same-line spelling
-- into that AST while source spans can still distinguish escaped brackets.
local function inline_alert(quote)
  local first = quote.content[1]
  if first and first.t == "Div" and first.attributes.wrapper == "1" then first = first.content[1] end
  if not first or first.t ~= "Para" then return end
  local words = first.content
  local space = words[5]
  if not space or space.t ~= "Span" or space.attributes.wrapper ~= "1"
    or #space.content ~= 1 or space.content[1].t ~= "Space" then return end
  if marker_char(words[1]) ~= "[" or marker_char(words[2]) ~= "!"
    or marker_char(words[4]) ~= "]" then return end
  local name = words[3]
  if not name or name.t ~= "Span" or #name.content ~= 1 or name.content[1].t ~= "Str" then return end
  local kind = name.content[1].text:lower()
  if not alerts[kind] then return end
  for _ = 1, 5 do words:remove(1) end
  first.content = words
  local title = pandoc.Div({ pandoc.Para({ pandoc.Str(alerts[kind]) }) }, pandoc.Attr("", { "title" }))
  quote.content:insert(1, title)
  return pandoc.Div(quote.content, pandoc.Attr("", { kind }))
end

local function alert(div)
  local title = div.content[1]
  if alerts[div.classes[1]] and title and title.t == "Div" and title.classes:includes("title") then
    local kind = div.classes[1]
    local blocks = pandoc.Blocks({ pandoc.RawBlock("typst", '#docshow-alert("' .. kind .. '")[') })
    blocks:extend(title.content)
    blocks:insert(pandoc.RawBlock("typst", "]["))
    for i = 2, #div.content do blocks:insert(div.content[i]) end
    blocks:insert(pandoc.RawBlock("typst", "]"))
    return blocks
  end
end

function Pandoc(doc)
  local blocks = pandoc.Blocks({})
  local headings, urls = {}, {}
  for _, block in ipairs(doc.blocks) do
    local range = block.attributes and block.attributes["data-pos"]
    local line = range and tonumber(range:match("^(%d+):"))
    if line then
      local marker = (
        "#context [#metadata((line: %d, page: here().page(), "
        .. "y: here().position().y / 1pt)) <docshow-anchor>]"
      ):format(line)
      if block.t == "Header" then
        headings[block.identifier] = line
        block.content:insert(1, pandoc.RawInline("typst", marker))
      else
        blocks:insert(pandoc.RawBlock("typst", marker))
      end
    end
    blocks:insert(block)
  end
  doc.blocks = blocks
  doc = doc:walk({ BulletList = tasks, OrderedList = ordered_tasks, BlockQuote = inline_alert })
  doc = doc:walk({ Span = unwrap, Div = unwrap })
  local sidecar = os.getenv("FIBROUS_TYPESET_FENCES")
  local fences = {}
  local links = os.getenv("FIBROUS_TYPESET_LINKS")
  local function asset(name) return pandoc.path.join({ pandoc.path.directory(PANDOC_SCRIPT_FILE), name }) end
  local cached = dofile(asset("media_cache.lua"))
  local resolve_image, definitions = assert(loadfile(asset("images.lua")))(cached)
  local render_diagram
  doc = doc:walk({
    Image = resolve_image,
    Link = function(link)
      if not links or links == "" then return end
      urls[#urls + 1] = link.target
      -- Typst omits the destination of internal links from SVG. Give every
      -- occurrence an ID and keep the original Markdown destination alongside it.
      link.target = "fibrous-link:" .. #urls
      return link
    end,
    Table = table_header,
    Div = alert,
    CodeBlock = function(block)
      if block.classes[1] == "math" then return pandoc.Para({ pandoc.Math("DisplayMath", block.text) }) end
      if block.classes[1] == "mermaid" then
        render_diagram = render_diagram or dofile(asset("mermaid.lua"))
        local diagram = render_diagram(block, definitions, cached)
        if diagram then return diagram end
      end
      if sidecar and sidecar ~= "" then
        fences[#fences + 1] = { language = block.classes[1] or "", text = block.text }
        return pandoc.RawBlock("typst", ("#fibrous-fences.at(%d)"):format(#fences - 1))
      end
    end,
  })
  if #urls > 0 then
    local file = assert(io.open(links, "wb"))
    assert(file:write(pandoc.json.encode({ urls = urls, headings = headings })))
    assert(file:close())
  end
  if #fences > 0 then
    local file = assert(io.open(sidecar, "wb"))
    assert(file:write(pandoc.json.encode(fences)))
    assert(file:close())
  end
  local prompt = os.getenv("FIBROUS_TYPESET_MARKER") == "1"
  doc.meta["prompt-marker"] = prompt
  if prompt then
    -- The zero-width mark shares the first text baseline, including headings.
    -- A block-first prompt gets its mark in the same gutter at the block top.
    for i, block in ipairs(doc.blocks) do
      if not (block.t == "RawBlock" and block.text:find("<docshow-anchor>", 1, true)) then
        if block.t == "Para" or block.t == "Plain" or block.t == "Header" then
          block.content:insert(1, pandoc.RawInline("typst", "#fibrous-marker;"))
          doc.blocks[i] = block
        else
          doc.blocks:insert(i, pandoc.RawBlock("typst", "#place(top + left, dy: 0.65em, fibrous-marker)"))
        end
        break
      end
    end
  end
  if #definitions > 0 then
    doc.blocks:insert(1, pandoc.RawBlock("typst", table.concat(definitions, "\n")))
  end
  return doc
end
