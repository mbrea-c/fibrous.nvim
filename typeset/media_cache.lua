-- A bounded set of slots per media type in Neovim's session temp directory.
-- The full digest distinguishes collisions; rename publishes complete entries
-- when several previews finish rendering the same slot concurrently.
return function(directory, prefix, key, load, ttl)
  if not directory or directory == "" then return load() end
  -- Four sets of four entries keep a busy document's assets together even
  -- when several digests share a prefix. Prefer an empty or expired slot.
  local set = tonumber(key:sub(1, 1), 16) % 4
  local path, oldest = nil, math.huge
  local now = os.time()
  for way = 0, 3 do
    local slot = pandoc.path.join({ directory, prefix .. (set * 4 + way) })
    local file = io.open(slot, "rb")
    local expiry = -1
    if file then
      local stored, expires = file:read("*l", "*l")
      expiry = tonumber(expires) or 0
      if stored == key and expiry > now then
        local data = file:read("*a")
        file:close()
        return data
      end
      file:close()
    end
    if expiry < oldest then path, oldest = slot, expiry end
  end
  local data = load()
  if not data then return end
  pandoc.system.make_directory(directory, true)
  pandoc.system.with_temporary_directory(directory, "incoming", function(dir)
    local incoming = pandoc.path.join({ dir, "entry" })
    local out = assert(io.open(incoming, "wb"))
    assert(out:write(key, "\n", tostring(os.time() + (data == "" and 30 or ttl)), "\n", data))
    assert(out:close())
    assert(os.rename(incoming, path))
  end)
  return data
end
