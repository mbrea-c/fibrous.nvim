describe("typeset Markdown", function()
  it("reading or subscribing to a preview does not start rendering", function()
    local typeset = require("fibrous.typeset")
    local preview = typeset.new()
    assert(preview:snapshot().phase == "idle")
    assert(type(require("fibrous.inline.components").typeset_markdown) == "function")
    preview:dispose()
  end)
  it("reports entry-relative viewport rows inside a long entry", function()
    local visibility = require("fibrous.inline.visibility").new({ estimate = 3 })
    visibility:measure(1, 8)
    visibility.top, visibility.height = 25, 10
    local top, bottom = visibility:visible_rows(2)
    assert(top == 17 and bottom == 27)
  end)
  it("shares equal jobs and keeps stale completions out of a panel's current revision", function()
    local typeset, render = require("fibrous.typeset"), require("fibrous.typeset.render")
    local image = require("fibrous.image")
    local jobs, saved_start, saved_tool, provider = {}, render.start, render.tool, image.provider
    render.tool = function()
      return vim.v.progpath
    end
    image.provider = function()
      return { provider = "kitty" }
    end
    render.start = function(opts, done, started)
      local job = { opts = opts, done = done, started = started }
      jobs[#jobs + 1] = job
      return function()
        job.cancelled = true
      end
    end
    local a, b = typeset.new(), typeset.new()
    local function request(handle, width)
      handle:request({ text = "same", cwd = "/", layout = { cols = width } })
    end
    local function result()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, "p")
      return { dir = dir, pages = { "page" }, total_rows = 9 }
    end
    local ok, err = pcall(function()
      request(a, 40)
      request(b, 40)
      assert(#jobs == 1 and a:snapshot().phase == "queued")
      jobs[1].started()
      assert(b:snapshot().phase == "rendering")
      request(a, 50)
      assert(#jobs == 2 and not jobs[1].cancelled)
      local first = result()
      jobs[1].done(first)
      assert(b:snapshot().result.page_count == 1 and a:snapshot().phase == "queued")
      b:detach()
      request(b, 40)
      assert(#jobs == 2 and b:snapshot().phase == "ready")
      request(a, 60)
      assert(jobs[2].cancelled)
      local stale = result()
      jobs[2].done(stale)
      assert(vim.fn.isdirectory(stale.dir) == 0 and a:snapshot().phase == "queued")
      jobs[3].started()
      jobs[3].done(nil, "bad layout", "typst")
      assert(a:snapshot().error.stage == "typst" and a:snapshot().revision == 3)
      request(b, 55)
      jobs[4].started()
      jobs[4].done(nil, "missing image", "typst")
      local status = b:snapshot()
      assert(status.phase == "failed" and status.last_attempt.revision == status.revision)
      assert(status.result.revision < status.revision and status.result.total_rows == 9)
      assert(vim.fn.isdirectory(first.dir) == 0)
    end)
    a:dispose()
    b:dispose()
    render.start, render.tool, image.provider = saved_start, saved_tool, provider
    assert(ok, err)
  end)
end)
