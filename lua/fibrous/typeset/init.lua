-- Handles own subscriptions and revisions. Jobs and immutable page files may be
-- shared between panels; only mounted views pin files against eviction.
local render = require("fibrous.typeset.render")
local M, Handle = {}, {}
Handle.__index = Handle
local cache, jobs, clock = {}, {}, 0
local function discard(key)
  local item = cache[key]
  if item then
    cache[key] = nil
    vim.fn.delete(item.result.dir, "rf")
  end
end
local function trim()
  local count, bytes = 0, 0
  local idle = {}
  for key, item in pairs(cache) do
    if item.refs == 0 then
      idle[#idle + 1] = key
      count, bytes = count + 1, bytes + item.bytes
    end
  end
  table.sort(idle, function(a, b)
    return cache[a].used < cache[b].used
  end)
  for _, key in ipairs(idle) do
    if count <= 12 and bytes <= 64 * 1024 * 1024 then
      break
    end
    local item = cache[key]
    discard(key)
    bytes, count = bytes - item.bytes, count - 1
  end
end

function M.new()
  return setmetatable({ state = { phase = "idle", revision = 0 }, listeners = {} }, Handle)
end
function Handle:snapshot()
  return vim.deepcopy(self.state)
end
function Handle:subscribe(fn)
  self.listeners[fn] = true
  return function()
    self.listeners[fn] = nil
  end
end
function Handle:notify()
  for fn in pairs(self.listeners) do
    fn(self.state)
  end
end
function Handle:detach()
  if self.job then
    local job = self.job
    job.users[self], self.job = nil, nil
    self.state.phase = "idle"
    if not next(job.users) then
      jobs[job.key] = nil
      job.cancel()
    end
  end
  if self.item then
    self.item.refs = self.item.refs - 1
    self.item = nil
    trim()
  end
  self.key = nil
end
local function forget(handle)
  local item = cache[handle.last_key or false]
  if item then
    item.owners[handle] = nil
    if item.refs == 0 and not next(item.owners) then
      discard(handle.last_key)
    end
  end
  handle.last_key = nil
end
function Handle:dispose()
  self.listeners = {}
  self:detach()
  forget(self)
  self.closed = true
end
local function ready(handle, item)
  clock = clock + 1
  item.refs, item.used = item.refs + 1, clock
  handle.item, handle.last_key = item, handle.key
  item.owners[handle] = true
  local state = handle.state
  state.phase, state.error = "ready", nil
  state.result =
    { revision = state.revision, page_count = #item.result.pages, total_rows = item.result.total_rows }
  state.last_attempt = { revision = state.revision, elapsed_ms = item.elapsed }
  handle:notify()
end
function Handle:request(opts)
  if self.closed then
    return
  end
  local key = vim.fn.sha256(opts.text)
    .. vim.fn.sha256(vim.inspect({ opts.cwd, opts.layout, opts.seed, opts.anchors, opts.allow_raw, opts.remote_images }))
  self.prefetch = opts.prefetch
  local image = require("fibrous.image")
  local epoch = image.epoch()
  if key == self.key and self.epoch == epoch then
    return
  end
  self:detach()
  if self.last_key ~= key then
    forget(self)
  end
  self.key, self.epoch = key, epoch
  local state = self.state
  state.revision, state.error = state.revision + 1, nil
  for _, name in ipairs({
    "pandoc",
    "typst",
    (opts.layout.dynamic or opts.layout.effects) and "inkgrain" or nil,
  }) do
    if vim.fn.executable(render.tool(name)) == 0 then
      state.phase, state.error = "unavailable", { stage = name, message = "Missing " .. name }
      self:notify()
      return
    end
  end
  if image.provider().provider ~= "kitty" then
    state.phase, state.error = "unavailable", { stage = "display", message = "Terminal images unavailable" }
    self:notify()
    return
  end
  if cache[key] then
    ready(self, cache[key])
    return
  end
  local existing = jobs[key]
  if existing then
    self.job, existing.users[self] = existing, true
    state.phase = existing.started and "rendering" or "queued"
    self:notify()
    return
  end
  local job = { key = key, users = { [self] = true } }
  self.job, jobs[key], state.phase = job, job, "queued"
  opts.prefetch_only = function()
    for owner in pairs(job.users) do
      if not owner.prefetch then
        return false
      end
    end
    return true
  end
  job.cancel = render.start(opts, function(result, err, stage)
    if jobs[key] ~= job then
      if result then
        vim.fn.delete(result.dir, "rf")
      end
      return
    end
    jobs[key] = nil
    local elapsed = math.floor((vim.uv.hrtime() - job.started) / 1e6)
    local item
    if result then
      local bytes = result.bytes or 0
      item = {
        result = result,
        bytes = bytes,
        refs = 0,
        elapsed = elapsed,
        owners = setmetatable({}, { __mode = "k" }),
      }
      cache[key] = item
    end
    for handle in pairs(job.users) do
      handle.job = nil
      if item then
        ready(handle, item)
      else
        local s = handle.state
        s.phase, s.error = "failed", { stage = stage, message = err }
        s.last_attempt = { revision = s.revision, elapsed_ms = elapsed }
        handle:notify()
      end
    end
    trim()
  end, function()
    job.started = vim.uv.hrtime()
    for handle in pairs(job.users) do
      handle.state.phase = "rendering"
      handle:notify()
    end
  end)
  self:notify()
end
function M.use_status(ctx, preview)
  local tick = ctx.use_state(0)
  ctx.use_effect(function()
    return preview:subscribe(function()
      tick.set(tick.get() + 1)
    end)
  end, { preview })
  return preview:snapshot()
end
return M
