describe("typeset Markdown", function()
  it("reading or subscribing to a preview does not start rendering", function()
    local typeset = require("fibrous.typeset")
    local preview = typeset.new()
    assert(preview:snapshot().phase == "idle")
    assert(type(require("fibrous.inline.components").typeset_markdown) == "function")
    preview:dispose()
  end)
  it("renders an Editor surface from its highlight group", function()
    local render = require("fibrous.typeset.render")
    vim.api.nvim_set_hl(0, "TestTypesetBubble", { bg = 0x145582 })
    local cell = { w = 8, h = 16 }
    local layout = render.options(40, cell, "Dynamic", { colors = "Editor" }, "TestTypesetBubble")
    assert(layout.background == "145582")
    assert(layout.settings:find('fill: rgb("#145582")', 1, true))
    assert(render.options(40, cell, "A4", { colors = "Print" }, "TestTypesetBubble").background == "ffffff")
  end)
  it("gives Paper its own physical printer resolution", function()
    local paper = require("fibrous.typeset.paper")
    assert.equal(240, paper.settings().printer_dpi)
    assert.equal(120, paper.settings({ printer_dpi = 120 }).printer_dpi)
    assert.has_error(function() paper.settings({ printer_dpi = 0 }) end)
  end)
  it("repaints a retained layout through Inkgrain and supplies its previous result", function()
    local render = require("fibrous.typeset.render")
    local previous = vim.fn.tempname()
    assert(vim.fn.mkdir(previous) == 1)
    vim.fn.writefile({ "<svg/>" }, previous .. "/sheet-1.svg")
    local saved = vim.system
    local argv, request, result, render_error
    vim.system = function(command, options, callback)
      argv, request = command, vim.json.decode(options.stdin)
      callback({ code = 0, stdout = vim.json.encode({
        heights = { 1 }, offsets = { 0 }, origins = {}, total_rows = 1, pixel_height = 32, vectors = 1,
      }) })
      return {}
    end
    local ok, err = pcall(function()
      render.start({
        cwd = vim.fn.getcwd(),
        layout = render.options(40, { w = 8, h = 16 }, "Dynamic", { colors = "Paper" }),
        reuse = { dir = previous, vectors = 1 },
      }, function(repaint, failure)
        result, render_error = repaint, failure
      end)
      assert(vim.wait(1000, function() return result or render_error end))
      assert(result, render_error)
      assert.equal("inkgrain", vim.fs.basename(argv[1]):gsub("^fibrous%-typeset%-", ""))
      assert.equal("paint", argv[2])
      assert.equal(result.dir, argv[3])
      assert.equal(previous, request.previous)
      assert.equal(240, request.effects.printer_dpi)
    end)
    vim.system = saved
    if result then vim.fn.delete(result.dir, "rf") end
    vim.fn.delete(previous, "rf")
    assert(ok, err)
  end)
  it("uses the Markdown inline code foreground in Editor and distinct ink on paper", function()
    local render = require("fibrous.typeset.render")
    local name = "@markup.raw.markdown_inline"
    local saved = vim.api.nvim_get_hl(0, { name = name, link = true, create = false })
    vim.api.nvim_set_hl(0, name, { fg = 0x9e53ac })
    local function rules(mode)
      return render.options(40, { w = 8, h = 16 }, "Dynamic", { colors = mode }).settings
    end
    local editor, print, paper = rules("Editor"), rules("Print"), rules("Paper")
    vim.api.nvim_set_hl(0, name, saved)
    assert(editor:find('#show raw.where(block: false): set text(fill: rgb("#9e53ac"))', 1, true))
    for _, settings in ipairs({ print, paper }) do
      assert(settings:find("#show raw.where(block: false): set text(fill:", 1, true))
      assert(not settings:find("9e53ac", 1, true))
    end
  end)
  it("uses blue underlined links on dark and light surfaces", function()
    local render = require("fibrous.typeset.render")
    vim.api.nvim_set_hl(0, "TestTypesetDark", { bg = 0x121212 })
    vim.api.nvim_set_hl(0, "TestTypesetLight", { bg = 0xf0f0f0 })
    local function link(surface)
      local settings = render.options(40, { w = 8, h = 16 }, "Dynamic", {}, surface).settings
      return assert(settings:match('#show link: set text%(fill: rgb%("(#%x+)"%)%)'))
    end
    assert.equal("#82b7ff", link("TestTypesetDark"))
    assert.equal("#205ca8", link("TestTypesetLight"))
  end)
  it("reports entry-relative viewport rows inside a long entry", function()
    local visibility = require("fibrous.inline.visibility").new({ estimate = 3 })
    visibility:measure(1, 8)
    visibility.top, visibility.height = 25, 10
    local top, bottom = visibility:visible_rows(2)
    assert(top == 17 and bottom == 27)
  end)
  it("requires Inkgrain for Dynamic and Paper previews and works without Python", function()
    local typeset, render = require("fibrous.typeset"), require("fibrous.typeset.render")
    local image = require("fibrous.image")
    local tool, start, provider = render.tool, render.start, image.provider
    local missing = vim.fn.tempname()
    local inkgrain_available, checks = true, {}
    render.tool = function(name)
      checks[name] = true
      if name == "python3" or (name == "inkgrain" and not inkgrain_available) then
        return missing
      end
      return vim.v.progpath
    end
    render.start = function()
      return function() end
    end
    image.provider = function()
      return { provider = "kitty" }
    end
    local handle = typeset.new()
    local ok, err = pcall(function()
      local function request(paper, colors)
        handle:request({
          text = "Printer dependency test",
          cwd = vim.fn.getcwd(),
          layout = render.options(40, { w = 8, h = 16 }, paper, { colors = colors }),
        })
        return handle:snapshot()
      end
      assert.equal("queued", request("Dynamic", "Editor").phase)
      assert.equal("queued", request("A4", "Paper").phase)
      assert.is_true(checks.inkgrain)
      assert.is_nil(checks.python3)

      inkgrain_available = false
      local status = request("A5", "Paper")
      assert.equal("unavailable", status.phase)
      assert.same({ stage = "inkgrain", message = "Missing inkgrain" }, status.error)
      assert.equal("queued", request("A5", "Print").phase)
    end)
    handle:dispose()
    render.tool, render.start, image.provider = tool, start, provider
    assert(ok, err)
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
