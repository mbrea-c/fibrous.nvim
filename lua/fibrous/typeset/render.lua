local fonts = require("fibrous.typeset.fonts")
local syntax = require("fibrous.typeset.syntax")
local M = {}
local assets = vim.fs.normalize(
  vim.fs.joinpath(vim.fs.dirname(vim.fs.abspath(debug.getinfo(1, "S").source:sub(2))), "../../../typeset")
)
local function tool(name)
  return vim.api.nvim_get_runtime_file("bin/fibrous-typeset-" .. name, false)[1] or name
end
M.tool = tool

local sheets = { A4 = { "a4", 210 / 25.4 }, A5 = { "a5", 148 / 25.4 }, Letter = { "us-letter", 8.5 } }

function M.fonts(done)
  fonts.load(tool("typst"), done)
end

local function quote_family(family)
  return '"' .. family:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

function M.editor_colors(surface_hl)
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  if surface_hl then
    local surface = vim.api.nvim_get_hl(0, { name = surface_hl, link = false, create = false })
    normal.bg, normal.fg = surface.bg or normal.bg, surface.fg or normal.fg
  end
  return normal
end

function M.options(width, cell, paper, style, surface_hl, marker_hl)
  local normal = M.editor_colors(surface_hl)
  local light = vim.o.background == "light"
  local print_mode = style.colors == "Print"
  local material = style.colors == "Paper"
  local fg = material and 0x302921 or print_mode and 0 or normal.fg or (light and 0x202020 or 0xdedede)
  local bg = print_mode and 0xffffff or normal.bg or (light and 0xffffff or 0x202020)
  -- Dynamic layout uses 96 logical pixels per inch. Raster density is independent:
  -- sample twice per terminal pixel in each direction, including on HiDPI screens.
  local raster_width = 2 * width * cell.w
  local sheet = sheets[paper]
  local ppi, page
  local size = style.font_size
  if sheet then
    page = ('"%s"'):format(sheet[1])
    ppi = raster_width / sheet[2]
  else
    local pixels = width * cell.w
    page = ("width: %.4fpt, height: auto"):format(pixels * 72 / 96)
    ppi = 192
    size = size or cell.h * 0.60
  end
  local margin = sheet and "8%" or "0pt"
  if sheet and style.page_numbering then
    -- Reserve enough bottom margin for the physical page footer.
    margin = ("(rest: %s, bottom: %s + %spt)"):format(margin, margin, 2 * (size or 11))
    page = page .. ', numbering: "1"'
  end
  local aliases = {}
  local function font_arg(family)
    if vim.tbl_contains(fonts.generic, family) then
      aliases[family] = true
      return "font: docshow-" .. family
    end
    return "font: " .. quote_family(family)
  end
  local text = { ('fill: rgb("#%06x")'):format(fg) }
  if size then
    text[#text + 1] = ("size: %spt"):format(size)
  end
  if style.body_font then
    text[#text + 1] = font_arg(style.body_font)
  end
  local rules = {
    ("#set page(%s, margin: %s, fill: %s)"):format(
      page,
      margin,
      material and "none" or ('rgb("#%06x")'):format(bg)
    ),
    "#set text(" .. table.concat(text, ", ") .. ")",
  }
  local code = (material or print_mode) and 0x75415c or syntax.inline_code_color(bg) or fg
  rules[#rules + 1] = ('#show raw.where(block: false): set text(fill: rgb("#%06x"))'):format(code)
  local r, g, b = bit.rshift(bg, 16), bit.band(bit.rshift(bg, 8), 255), bit.band(bg, 255)
  local dark = not material and (299 * r + 587 * g + 114 * b < 144000)
  local blue = dark and 0x82b7ff or 0x205ca8
  rules[#rules + 1] = ('#show link: set text(fill: rgb("#%06x"))'):format(blue)
  if marker_hl then
    local color = not (material or print_mode) and M.editor_colors(marker_hl).fg or fg
    rules[#rules + 1] = ('#let fibrous-marker-color = rgb("#%06x")'):format(color or fg)
    rules[#rules + 1] = "#show: body => pad(left: 1.15em, body)"
  end
  if style.heading_numbering or (material and style.heading_numbering == nil) then
    rules[#rules + 1] = '#set heading(numbering: "1.1")'
  end
  if style.heading_font then
    rules[#rules + 1] = "#show heading: set text(" .. font_arg(style.heading_font) .. ")"
  end
  if style.code_font then
    rules[#rules + 1] = "#show raw: set text(" .. font_arg(style.code_font) .. ")"
  end
  return {
    settings = table.concat(rules, "\n"),
    diagram_theme = dark and "dark" or (material or print_mode) and "neutral" or "default",
    prompt_marker = marker_hl ~= nil,
    aliases = aliases,
    cols = width,
    cell = cell,
    ppi = ppi,
    dynamic = not sheet,
    syntax_revision = not (print_mode or material) and syntax.revision or nil,
    effects = material and require("fibrous.typeset.paper").settings(style.paper_effects) or nil,
    background = ("%06x"):format(bg),
  }
end

local media_cache

local function launch(opts, done)
  local dir = vim.fn.tempname()
  local layout = opts.layout
  local link_data = opts.reuse and opts.reuse.link_data
  local vector = layout.dynamic or layout.effects ~= nil
  local filter = assets .. "/positions.lua"
  local stage = "pandoc"
  local job, stopped, finished
  local function finish(result, err)
    if finished then
      return
    end
    finished = true
    if not result then
      vim.fn.delete(dir, "rf")
    end
    done(result, err, err and stage or nil)
  end
  local function run(argv, stdin, next_step, env)
    stage = vim.fs.basename(argv[1]):gsub("^fibrous%-typeset%-", "")
    local ok, proc = pcall(
      vim.system,
      argv,
      { stdin = stdin, cwd = opts.cwd, text = true, env = env },
      vim.schedule_wrap(function(out)
        job = nil
        if stopped then
          return finish(nil, "Preview closed")
        end
        if out.code ~= 0 then
          return finish(
            nil,
            vim.trim(out.stderr ~= "" and out.stderr or (argv[1] .. " exited with code " .. out.code))
          )
        end
        local success, err = pcall(next_step, out.stdout)
        if not success then
          finish(nil, tostring(err))
        end
      end)
    )
    if ok then
      job = proc
    else
      finish(nil, tostring(proc))
    end
  end
  local function publish(json)
    local anchors = vim.json.decode(json)
    local pages, bytes = {}, 0
    for file in vim.fs.dir(dir) do
      local n = tonumber(file:match("^page%-(%d+)%.png$"))
      if n then
        pages[n] = dir .. "/" .. file
        bytes = bytes + assert(vim.uv.fs_stat(pages[n])).size
      end
    end
    assert(#pages > 0, "Typst generated no pages")
    -- Page geometry is fixed throughout this document.
    local file = assert(io.open(pages[1], "rb"))
    local header = file:read(24)
    file:close()
    local px = assert(require("fibrous.image.dims").png(header), "Invalid Typst PNG")
    local layout = opts.layout
    local rows = math.floor(px.h / px.w * layout.cols * layout.cell.w / layout.cell.h + 0.5)
    rows = math.max(1, math.min(296, rows))
    local heights, offsets = {}, {}
    for i = 1, #pages do
      heights[i], offsets[i] = rows, (i - 1) * (rows + 1)
    end
    finish({
      heights = heights,
      offsets = offsets,
      total_rows = #pages * (rows + 1) - 1,
      pages = pages,
      bytes = bytes,
      anchors = anchors,
      dir = dir,
      px = px,
      cols = layout.cols,
      rows = math.max(1, math.min(296, rows)),
      ppi = layout.ppi,
    }, nil)
  end
  local function paint(anchors)
    local config = {
      width = layout.cols * layout.cell.w * 2,
      cols = layout.cols,
      has_links = link_data ~= nil,
      row_px = layout.cell.h * 2,
      dynamic = layout.dynamic,
      background = layout.background,
      effects = layout.effects,
      seed = opts.seed or opts.cwd,
      previous = opts.previous,
      slice_rows = layout.slice_rows or 32,
    }
    run({ tool("python3"), assets .. "/paint.py", dir }, vim.json.encode(config), function(output)
      local manifest = vim.json.decode(output)
      local regions = {}
      for _, box in ipairs(manifest.links or {}) do
        local page = box.page
        box.url = link_data.urls[box.target]
        if box.url then
          regions[page] = regions[page] or {}
          table.insert(regions[page], box)
        end
      end
      local source_anchors = vim.deepcopy(anchors)
      local paths = {}
      for i = 1, #manifest.heights do
        paths[i] = dir .. "/page-" .. i .. ".png"
      end
      for _, anchor in ipairs(anchors) do
        local page = manifest.origins[anchor.page]
        anchor.row = page.top + anchor.y * page.rows_per_pt + 1
        if layout.dynamic then
          anchor.page = math.min(#paths, math.floor((anchor.row - 1) / config.slice_rows) + 1)
        end
      end
      finish({
        pages = paths,
        anchors = anchors,
        dir = dir,
        cols = layout.cols,
        rows = manifest.heights[1],
        heights = manifest.heights,
        offsets = manifest.offsets,
        total_rows = manifest.total_rows,
        px = { w = config.width, h = manifest.pixel_height },
        ppi = layout.ppi,
        vectors = manifest.vectors,
        bytes = manifest.bytes,
        source_anchors = source_anchors,
        links = regions,
        link_data = link_data,
        base_dir = opts.cwd,
      }, nil)
    end)
  end
  local function convert(typ)
    run(
      {
        tool("typst"),
        "compile",
        "--root",
        opts.cwd,
        "--ppi",
        ("%.8f"):format(layout.ppi),
        "-",
        dir .. (vector and "/sheet-{p}.svg" or "/page-{p}.png"),
      },
      typ,
      function()
        local function complete(json)
          if vector then
            paint(vim.json.decode(json))
          else
            publish(json)
          end
        end
        if opts.anchors == false and not (link_data and link_data.internal) then
          return complete("[]")
        end
        run(
          { tool("typst"), "query", "--root", opts.cwd, "--field", "value", "-", "<docshow-anchor>" },
          typ,
          complete
        )
      end
    )
  end
  local ok, err = pcall(function()
    assert(vim.fn.mkdir(dir, "p", 448) == 1, "Could not create preview directory")
    if vector and opts.reuse and opts.reuse.vectors then
      -- Immutable layouts can be repainted while the previous result remains on screen.
      local dpi = layout.effects and layout.effects.printer_dpi or require("fibrous.typeset.paper").default_dpi
      for name in vim.fs.dir(opts.reuse.dir) do
        if
          name:match("^sheet%-%d+%.svg$")
          or name:match("^doses%-" .. dpi .. "%-%d+%-%d+%.band$")
          or name:match("^stock%-%d+%-%d+%.band$")
          or name:match("^wick%-" .. dpi .. "%-%d+%-%d+%.band$")
        then
          assert(vim.uv.fs_link(opts.reuse.dir .. "/" .. name, dir .. "/" .. name))
        end
      end
      return paint(vim.deepcopy(opts.reuse.source_anchors or {}))
    end
    if not media_cache then media_cache = vim.fn.tempname() end
    local fences = dir .. "/fences.json"
    local links = dir .. "/links.json"
    run(
      {
        tool("pandoc"),
        "--from",
        "commonmark_x+sourcepos+tex_math_dollars+tex_math_gfm" .. (opts.allow_raw and "" or "-raw_attribute-raw_html"),
        "--to",
        "typst",
        "--template",
        vim.fs.joinpath(vim.fs.dirname(filter), "preview.typ"),
        "--lua-filter",
        filter,
      },
      opts.text,
      function(typ)
        if vim.fn.filereadable(links) == 1 then
          link_data = vim.json.decode(table.concat(vim.fn.readfile(links), "\n"))
          for _, url in ipairs(link_data.urls) do
            if url:sub(1, 1) == "#" then link_data.internal = true; break end
          end
          vector = true
          vim.uv.fs_unlink(links)
        end
        local definitions = ""
        if layout.syntax_revision and vim.fn.filereadable(fences) == 1 then
          definitions = syntax.definitions(vim.json.decode(table.concat(vim.fn.readfile(fences), "\n")))
          vim.uv.fs_unlink(fences)
        end
        local document = layout.settings .. "\n" .. definitions .. typ
        if not next(opts.layout.aliases) then
          convert(document)
          return
        end
        M.fonts(function(_, matches)
          if stopped then
            return finish(nil, "Preview closed")
          end
          local bindings = {}
          for _, alias in ipairs(fonts.generic) do
            if opts.layout.aliases[alias] then
              local family = matches and matches[alias]
              if not family then
                return finish(
                  nil,
                  "No "
                    .. alias
                    .. " font is available to Typst. Install a font or choose a named family in Settings."
                )
              end
              bindings[#bindings + 1] = "#let docshow-" .. alias .. " = " .. quote_family(family)
            end
          end
          convert(table.concat(bindings, "\n") .. "\n" .. document)
        end)
      end,
      { FIBROUS_TYPESET_FENCES = layout.syntax_revision and fences or "", FIBROUS_TYPESET_LINKS = links,
        FIBROUS_TYPESET_IMAGE_CACHE = opts.remote_images and media_cache or "",
        FIBROUS_TYPESET_DIAGRAM_CACHE = media_cache, FIBROUS_TYPESET_DIAGRAM_THEME = layout.diagram_theme,
        FIBROUS_TYPESET_MMDR = tool("mmdr"),
        FIBROUS_TYPESET_CURL = opts.remote_images and tool("curl") or "",
        FIBROUS_TYPESET_MARKER = layout.prompt_marker and "1" or "" }
    )
  end)
  if not ok then
    finish(nil, tostring(err))
  end
  return function()
    stopped = true
    if job then
      job:kill(15)
    end
  end
end

-- Bound all render pipelines, including Docshow splits and multiple Weave panels.
local queue, running = {}, 0
local function pump()
  while running < 2 and #queue > 0 do
    local next_index = 1
    for index, waiting in ipairs(queue) do
      if not waiting.opts.prefetch_only or not waiting.opts.prefetch_only() then
        next_index = index
        break
      end
    end
    local job = table.remove(queue, next_index)
    if not job.dropped then
      running = running + 1
      if job.started then
        job.started()
      end
      local function complete(...)
        running = running - 1
        vim.schedule(pump)
        job.done(...)
      end
      if job.dropped then
        complete(nil, "Render cancelled", "queue")
      else
        local ok, stop = pcall(launch, job.opts, complete)
        if ok then
          job.stop = stop
        else
          complete(nil, tostring(stop), "renderer")
        end
      end
    end
  end
end
function M.start(opts, done, started)
  local job = { opts = opts, done = done, started = started }
  queue[#queue + 1] = job
  vim.schedule(pump)
  return function()
    job.dropped = true
    if job.stop then
      job.stop()
    end
  end
end

-- Both scroll directions use the same block anchors in source lines and display rows.
-- Cache them with the published raster so wheel events only need a binary search.
local function positions(result)
  if result.positions then
    return result.positions
  end
  local rows = result.rows
  local points = { { line = 1, row = 1 } }
  for _, anchor in ipairs(result.anchors) do
    local row = anchor.row
      or 1 + (anchor.page - 1) * (rows + 1) + anchor.y * result.ppi / 72 / result.px.h * rows
    local prev = points[#points]
    if anchor.line > prev.line and row > prev.row and anchor.line <= result.lines then
      points[#points + 1] = { line = anchor.line, row = row }
    end
  end
  points[#points + 1] =
    { line = result.lines + 1, row = (result.total_rows or (#result.pages * (rows + 1) - 1)) + 1 }
  result.positions = points
  return points
end

local function interpolate(points, value, from, to)
  local left, right = 1, #points
  while right - left > 1 do
    local mid = math.floor((left + right) / 2)
    if points[mid][from] <= value then
      left = mid
    else
      right = mid
    end
  end
  local a, b = points[left], points[right]
  local fraction = math.max(0, math.min(1, (value - a[from]) / (b[from] - a[from])))
  return math.floor(a[to] + fraction * (b[to] - a[to]) + 0.5)
end

function M.row(result, line)
  return math.min(
    result.total_rows or (#result.pages * (result.rows + 1) - 1),
    interpolate(positions(result), line, "line", "row")
  )
end

function M.line(result, row)
  return math.min(result.lines, interpolate(positions(result), row, "row", "line"))
end

return M
