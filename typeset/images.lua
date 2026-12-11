-- A Pandoc filter for Markdown images. Typst can read document-local files.
-- Remote pixels travel in the generated document, so its filesystem root stays
-- at the source directory for both compilation and anchor queries.
local max_bytes = 8 * 1024 * 1024
local cache = os.getenv("FIBROUS_TYPESET_IMAGE_CACHE")
local curl = os.getenv("FIBROUS_TYPESET_CURL") or "curl"

local function download(url, seconds)
  local key = pandoc.utils.sha1(url)
  -- Sixteen bounded slots per editor. Verify the whole key on a collision.
  local path = pandoc.path.join({ cache, key:sub(1, 1) })
  local file = io.open(path, "rb")
  if file then
    local stored, expires = file:read("*l", "*l")
    if stored == key and (tonumber(expires) or 0) > os.time() then
      local data = file:read("*a")
      file:close()
      return data
    end
    file:close()
  end
  if seconds <= 0 then return "" end
  local ok, data = pcall(pandoc.pipe, curl, {
    "--disable", "--globoff", "--silent", "--fail", "--location", "--max-redirs", "4",
    "--proto", "=http,https", "--proto-redir", "=http,https", "--max-time", tostring(seconds),
    "--max-filesize", tostring(max_bytes), "--url", url,
  }, "")
  if not ok or #data > max_bytes then data = "" end
  -- Keep edits/resizes off the network. Briefly cache errors so offline edits
  -- are fast, while still letting a later render retry a transient failure.
  pandoc.system.make_directory(cache, true)
  pandoc.system.with_temporary_directory(cache, "incoming", function(dir)
    local incoming = pandoc.path.join({ dir, "image" })
    local out = assert(io.open(incoming, "wb"))
    assert(out:write(key, "\n", tostring(os.time() + (data == "" and 30 or 900)), "\n", data))
    assert(out:close())
    assert(os.rename(incoming, path))
  end)
  return data
end

local mime = { png = "image/png", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp", svg = "image/svg+xml" }

local function embedded(data)
  local kind = pandoc.image.format(data)
  if not mime[kind] then return end
  local size = pandoc.image.size(data)
  if size.width <= 0 or size.height <= 0 or size.width * size.height > 40000000 then return end
  if kind == "svg" then return data end
  -- An SVG data image keeps binary bytes out of Typst's parser. Explicit
  -- dimensions give the embedded raster its intrinsic size and aspect ratio.
  local uri = pandoc.mediabag.make_data_uri(mime[kind], data)
  return ('<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="%g" height="%g" viewBox="0 0 %d %d"><image width="%d" height="%d" xlink:href="%s"/></svg>')
    :format(size.width * 96 / math.max(1, size.dpi_horz), size.height * 96 / math.max(1, size.dpi_vert),
      size.width, size.height, size.width, size.height, uri)
end

local function unavailable(image)
  local alt = pandoc.utils.stringify(image.caption)
  return pandoc.Emph({ pandoc.Str(alt ~= "" and ("[Image: " .. alt .. "]") or "[Image unavailable]") })
end

local function local_file(url)
  local path = url:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
  if path:find("%z") then return false end
  -- Match Typst's project-rooted paths, including leading slash and '..'.
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      if #parts == 0 then return false end
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  local file = io.open(table.concat(parts, "/"), "rb")
  if file then file:close(); return true end
  return false
end

local refs, definitions = {}, {}
local deadline = os.time() + 15
local function resolve(image)
  local url = image.src
  local scheme = url:lower():match("^([%a][%w+.-]*):")
  if not scheme then
    if local_file(url) then return end
    return unavailable(image)
  end
  local remote = scheme == "https" or scheme == "http"
  if remote and (not cache or cache == "") then return unavailable(image) end
  if not remote and scheme ~= "data" then return unavailable(image) end
  if refs[url] == nil then
    local ok, svg = pcall(function()
      local data
      if remote then
        data = download(url, math.min(6, deadline - os.time()))
      elseif #url <= 2 * max_bytes then
        data = select(2, pandoc.mediabag.fetch(url))
      end
      if data and #data > 0 and #data <= max_bytes then return embedded(data) end
    end)
    if ok and svg then
      local name = "fibrous-image-" .. (#definitions + 1)
      definitions[#definitions + 1] = "#let " .. name .. " = bytes(" .. pandoc.json.encode(svg) .. ")"
      refs[url] = name
    else
      refs[url] = false
    end
  end
  if not refs[url] then return unavailable(image) end
  -- Delegate sizing and other image attributes to Pandoc's Typst writer.
  image.src = "fibrous-image-source"
  local markup = pandoc.write(pandoc.Pandoc(pandoc.Plain({ image })), "typst")
  return pandoc.RawInline("typst", (markup:gsub('"fibrous%-image%-source"', refs[url], 1)))
end

return resolve, definitions
