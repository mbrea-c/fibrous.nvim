-- The subwindow manager (tracker "NEW UI HOST" tasks 4 + 7). Subwindow leaves
-- (text_input, raw_buffer, container) are laid out inline like everything
-- else — their border/background even paint in the root buffer — but their
-- CONTENT box is covered by a real float anchored to the root float, so the
-- user gets a native buffer to type into (text_input: an owned scratch buffer
-- seeded from props.value; raw_buffer: a caller-provided, UNOWNED props.bufnr,
-- or an owned scratch one without it; container: the host's own flush target
-- for the leaf's children — a container entry recursively attaches a nested
-- manager + interaction layer to ITS float, so inputs and deeper containers
-- inside compose with no extra wiring).
--
-- Because relative="win" floats anchor to the window grid, not its scrolled
-- content, the manager subtracts the root's scroll offsets itself — topline
-- AND leftcol (the root is nowrap, so trackpads/zl can scroll it sideways) —
-- and resyncs on WinScrolled. Occlusion (tracker decision, clipping strategy;
-- the 4b eval verdict: no visible swim, clipping stays):
--   partial  — resize the float to its visible rows and re-anchor its own
--              viewport (topline) so the right slice of content shows;
--   full     — hide the float (nvim_win_set_config hide).
--
-- Focus traversal (task 7; explicit-focus rework): subwindows never capture
-- the cursor — the root cursor glides across their region like any other
-- cells. Focus is explicit:
--   in   `enter_at(row, x)` (exposed on the manager) focuses the float whose
--        rect contains that root-buffer cell, cursor translated (and clamped)
--        into its content. interact.lua drives it from <CR>, clicks, and the
--        insert-entry keys (i/I/a/A/o/O);
--   out  h/j/k/l at the float buffer's edge step into the root buffer adjacent
--        to the widget (keeping the cursor's row/col alignment); <C-w>-h/j/k/l
--        exit unconditionally; <C-d>/<C-u> always hand focus AND the motion to
--        the root — page motions are never trapped — EXCEPT inside a
--        container, a scrolling region in its own right, where they stay
--        native. Exits whose target falls outside the root buffer are no-ops
--        (staying put beats the root clamping the cursor straight back into
--        the widget). Across nesting levels the same rules apply one hop at a
--        time: entering a container's input is two <CR>s, leaving it is two
--        edge exits.
--
-- text_input wiring: buffer edits report through props.on_change(value)
-- (TextChanged/TextChangedI); NORMAL-mode <CR> calls props.on_submit(value)
-- when given. Insert-mode <CR> is always a plain newline (submit is a normal-
-- mode / app-key act), so a prompt composes multi-line. Handlers are read from
-- the latest committed props at fire time.

local width = require("fibrous.inline.width")
local clip = require("fibrous.inline.clip")
local cursorshim = require("fibrous.inline.cursorshim")
local interact = require("fibrous.inline.interact")
local targets = require("fibrous.targets")
local Fiber = require("fibrous.reactive.fiber")
local runtime = require("fibrous.reactive.runtime")

local M = {}

---@class SubwinManager
---@field sync fun(damage?: { top: integer, bot: integer }|false)  reconcile floats against host.subwins and reposition them; damage = the flush's spliced rows (false: none, nil: assume all)
---@field enter_at fun(row: integer, x: integer, insert?: boolean): boolean  focus the subwindow at root cell (row, x), in insert mode when `insert` and the policy allows; false if none there
---@field activate_at fun(row: integer, x: integer, via_click?: boolean, widget_key?: boolean): boolean  focus the subwindow at (row, x) AND run its interaction once (press a role / hop deeper) — one-keystroke activation across the boundary; false if none there
---@field hover_at fun(row: integer, x: integer): InteractHandle?  drive hover at the parent cursor and return the child interaction there, if any
---@field visit_subwindow fun(node: table, visit: fun(node: table, box: table, run?: table, content?: table))  project the subwindow's widget boxes into parent coordinates
---@field clear_hover fun()  drop any parent-driven container hover
---@field teardown fun()  destroy all floats/buffers and the autocmds

---@param bufnr integer
---@return string
local function buf_value(bufnr)
	return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

-- Render `line` the way the float displays it in a `w`-cell window: tabs
-- expand by logical virtual column to the next `ts` stop, and with `wrap` the
-- line chops into continuation rows at every w cells (a wide char straddling
-- the edge moves whole to the next row, like the display); without wrap it
-- truncates to one row. Rows are space-padded to exactly w. ('linebreak' and
-- horizontal scroll are not modeled — style="minimal" floats have neither.)
---@param line string
---@param w integer
---@param ts integer
---@param wrap boolean
---@return string[] rows  one per display row
local function chop(line, w, ts, wrap)
	local rows, out, cells, vcol = {}, {}, 0, 0
	local function flush_row()
		rows[#rows + 1] = table.concat(out) .. (" "):rep(w - cells)
		out, cells = {}, 0
	end
	for ch in line:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
		local cw
		if ch == "\t" then
			cw = ts - (vcol % ts)
			ch = (" "):rep(cw)
		else
			cw = width.char(ch)
		end
		if cw > w then -- wider than the whole window: degrade to padding
			ch, cw = (" "):rep(w), w
		end
		if cells + cw > w then
			if not wrap then
				break
			end
			flush_row()
		end
		out[#out + 1] = ch
		cells = cells + cw
		vcol = vcol + cw
	end
	flush_row()
	return rows
end

-- Pure overlay placement (ui.popup): fit `content` at `anchor` (editor cell
-- coordinates, 0-based row/col) within `editor`, preferring below-the-anchor.
-- Flipping above skips `flip_offset` rows (the anchoring widget's own height,
-- so the popup lands above the widget, not over it); when neither side fits
-- whole, the larger side wins and the popup shrinks to it (no internal
-- scroll). Horizontally the popup keeps the anchor column, sliding left only
-- as far as the editor edge requires.
---@param anchor { row: integer, col: integer }
---@param content { w: integer, h: integer }
---@param editor { w: integer, h: integer }
---@param flip_offset? integer  rows to clear above the anchor when flipping (default 1)
---@return { row: integer, col: integer, w: integer, h: integer }
function M.popup_place(anchor, content, editor, flip_offset)
	flip_offset = flip_offset or 1
	local below = editor.h - anchor.row
	local above = anchor.row - flip_offset
	local row, h
	if content.h <= below or below >= above then
		h = math.max(math.min(content.h, below), 1)
		row = anchor.row
	else
		h = math.min(content.h, above)
		row = anchor.row - flip_offset - h
	end
	local w = math.max(math.min(content.w, editor.w), 1)
	local col = math.max(math.min(anchor.col, editor.w - w), 0)
	return { row = row, col = col, w = w, h = h }
end

---@class SubwinAttachOpts
---@field target? FlushTarget  the flush target this manager serves; default the host's root. A container entry spawns a nested manager over ITS target, anchored to the container's float — the same wiring, one level down.
---@field mouse? InlineMouseOpts|false  threaded into nested containers' interaction layers
---@field keys? string[]  component keybindings, threaded into nested containers' interaction layers (routed to on_key handlers)
---@field zindex? integer  this level's float zindex; the mounts pass root+1 (see InlineWindowMountOpts for the stacking policy) and each nesting level stacks +1 so children always cover their container. Default 60 for standalone attaches.
---@field host_winid? integer  the app's ONE real window in the layout — the backing pane of a window/split mount; <C-w> in any subwindow replays against it. Defaults to root_winid (floating mounts). Threaded into nested levels.
---@field app_winid? integer  the top-level root float, where focus returns when a replayed window command goes nowhere. Defaults to root_winid; threaded into nested levels.
---@field anchor_winid? integer  an INERT layout window to anchor subwindow floats to (relative="win"): the backing pane of a window/split mount. Nil (floating mounts) anchors relative="editor". Unlike host_winid this never defaults to root_winid: anchoring to a window with cursor activity is exactly the whole-float-redraw pathology (see reposition). Threaded into nested levels.
---@field get_origin? fun(): integer[]  pane-anchored levels only: this manager's root offset relative to anchor_winid, {row, col}. The top level is the root float pinned at pane (0,0); a nested level is its container's last APPLIED offset, maintained by the parent manager. A function, never a win_get_position read: a float's reported position between a set_config and the next redraw is a stale composite (anchor + old position: the doubled-offset teleport).
---@field float_normal? string  highlight group the sub-buffer floats remap their `NormalFloat` onto (appended to the float's winhighlight as `NormalFloat:<group>`, preserving what style="minimal" set). A buffer mount passes "Normal" so its floating sub-buffers match the host window's `Normal` background instead of standing out as `NormalFloat`; floating mounts leave it nil so genuine overlays keep `NormalFloat`. Threaded into nested levels.

-- Attach a manager to one of `host`'s flush targets, whose buffer is shown in
-- `root_winid` (the mount's root float, or — one level down — a container's
-- float). The mount target calls this once for the root, wires
-- `host.on_flush` to `sync`, and calls `teardown` on unmount; container
-- entries recurse from create().
---@param host InlineHost
---@param root_winid integer
---@param opts? SubwinAttachOpts
---@return SubwinManager
function M.attach(host, root_winid, opts)
	opts = opts or {}
	local target = opts.target or host.root_target
	local zindex = opts.zindex or 60
	-- The native window this whole app stands in: the backing pane of a
	-- window/split mount, or the root float itself for floating mounts —
	-- threaded down every nesting level (create() passes both through), so
	-- <C-w> can act on the HOST pane from any depth. app_winid is the
	-- top-level root float, the window focus returns to when a window
	-- command goes nowhere.
	local host_winid = opts.host_winid or root_winid
	local app_winid = opts.app_winid or root_winid
	-- The float anchor: the inert backing pane when the mount has one (window/
	-- split mounts), nil for floating mounts (editor anchoring). Deliberately
	-- NOT defaulted to root_winid: see the anchoring note in reposition.
	local anchor_winid = opts.anchor_winid
	-- Background remap for every sub-buffer float this level (and nested levels)
	-- opens: a buffer mount hands "Normal" so its floats sit on the host window's
	-- Normal background rather than the float default NormalFloat; nil (floating
	-- mounts) leaves them on NormalFloat, reading as overlays. See create().
	local float_normal = opts.float_normal
	local get_origin = opts.get_origin or function()
		return { 0, 0 }
	end

	-- The root float's TEXT-AREA origin in editor cells.
	--
	-- nvim_win_get_position reports a float's OUTER corner — the border, when it
	-- has one — but the content coordinates added to this origin are relative to
	-- the text area. Without the inset every subwindow under a bordered floating
	-- mount lands one row up and one column left, overlapping whatever the tree
	-- rendered above it.
	--
	-- Per axis, not a flat cell: nvim allows asymmetric borders (left/right
	-- edges only, say), where a blanket +1 would break the axis that has none.
	-- The border array is {tl, t, tr, r, br, b, bl, l}, each entry either a
	-- string or a {char, hlgroup} pair.
	local function root_text_origin()
		local pos = vim.api.nvim_win_get_position(root_winid)
		local border = vim.api.nvim_win_get_config(root_winid).border
		if type(border) == "string" then
			local n = (border ~= "" and border ~= "none") and 1 or 0
			return { pos[1] + n, pos[2] + n }
		end
		if type(border) ~= "table" then
			return pos
		end
		local function thickness(i)
			local edge = border[i]
			if type(edge) == "table" then
				edge = edge[1]
			end
			return (type(edge) == "string" and edge ~= "") and 1 or 0
		end
		return { pos[1] + thickness(2), pos[2] + thickness(8) }
	end
	local group = vim.api.nvim_create_augroup("FibrousInlineSubwin_" .. root_winid, { clear = true })

	-- One float per live subwindow leaf, keyed by the fiber's host instance
	-- (stable across commits — the reconciler reuses it when the type matches).
	---@type table<table, { bufnr: integer, winid: integer, node: table, owned: boolean, maps: table[] }>
	local floats = {}

	-- Per-component render policy (props.render):
	--   "focus" (default)  the float is hidden until explicitly focused; the
	--                      mirror + transcribed highlights ARE the widget. The
	--                      page stays flat text: honest block cursor, complete
	--                      visual-selection highlights, no guicursor shim.
	--   "always"           the float is always shown (live down to treesitter
	--                      fidelity); the mirror underneath is never seen and
	--                      needs no highlight work.
	local function policy(entry)
		if entry.node.subwin == "container" or entry.node.subwin == "popup" then
			-- the float IS the content — a mirror can't stand in for it (it
			-- couldn't carry the container's own nested floats). A popup has no
			-- mirror at all (nothing under it is its own), and "always" also
			-- holds the guicursor shim while one is up: the root cursor can
			-- glide UNDER the overlay.
			return "always"
		end
		local r = (entry.node.props or {}).render
		if r == "always" then
			return "always"
		end
		if r ~= nil and r ~= "focus" then
			error(('fibrous: invalid render policy %q (want "always" or "focus")'):format(tostring(r)))
		end
		return "focus"
	end

	-- Write the sub buffer's visible slice (topline `entry.base`, the widget's
	-- own scroll) into the root canvas cells of the content box. The float
	-- covers it when shown, so this is never LOOKED at then — it exists so the
	-- region is honest under a gliding cursor (real characters under the
	-- cursor, real text in yanks/selections) and it IS the view while a
	-- render="focus" widget is unfocused. A flush blanks the box only when its
	-- damage reaches it (host splices, it no longer repaints wholesale);
	-- sync() re-mirrors exactly then.
	-- Re-derive the canvas highlight marks for rows [y0, y1] from the host's
	-- retained ground truth. mirror()/restore_box() rewrite row content via
	-- set_text, and a replacement covering a mark's exact extent INVERTS it
	-- through gravity (the start has right gravity, the end doesn't): the
	-- start lands at the edit's end, the end at its start, and the highlight
	-- silently disappears until the next splice repaints that row. Marks are
	-- cheap; re-adding the touched rows is exact.
	local function repaint_row_marks(y0, y1)
		local buf, rows, lines = target.bufnr, target.prev_hl_rows, target.prev_lines
		if not rows or not vim.api.nvim_buf_is_valid(buf) then
			return
		end
		y0 = math.max(y0, 0)
		y1 = math.min(y1, vim.api.nvim_buf_line_count(buf) - 1)
		if y1 < y0 then
			return
		end
		vim.api.nvim_buf_clear_namespace(buf, host.ns, y0, y1 + 1)
		for y = y0, y1 do
			local spans = rows[y + 1]
			if spans and #spans > 0 then
				-- Ground-truth span positions are CANVAS bytes, but mirror writes
				-- change the row's byte layout (multibyte widget cells over
				-- single-byte canvas cells and vice versa) — placing them raw
				-- shifts every mark beside the box off its text. Translate
				-- through display cells whenever the line diverged.
				local canvas_line = lines and lines[y + 1]
				local cur_line = vim.api.nvim_buf_get_lines(buf, y, y + 1, false)[1] or ""
				local diverged = canvas_line ~= nil and cur_line ~= canvas_line
				for _, s in ipairs(spans) do
					local start_col, end_col = s.start_col, s.end_col
					if diverged then
						start_col = width.cell_to_byte(cur_line, width.str(canvas_line:sub(1, start_col)))
						end_col = width.cell_to_byte(cur_line, width.str(canvas_line:sub(1, end_col)))
					end
					-- strict=false: a mirrored row's byte length may still run short
					-- of the translated extent (cell-equal, byte-different) — clamp.
					vim.api.nvim_buf_set_extmark(buf, host.ns, s.row, start_col, {
						end_col = end_col,
						hl_group = s.hl,
						strict = false,
					})
				end
			end
		end
	end

	local function mirror(entry)
		if not vim.api.nvim_buf_is_valid(target.bufnr) or not vim.api.nvim_buf_is_valid(entry.bufnr) then
			return
		end
		local c = entry.node.content
		local visible = clip.visible(entry.node, c)
		if visible.w <= 0 or visible.h <= 0 then
			return
		end
		local base = entry.base or 1
		local ts = vim.bo[entry.bufnr].tabstop
		local wrap = vim.api.nvim_win_is_valid(entry.winid) and vim.wo[entry.winid].wrap or false

		-- Build the box's display rows starting at buffer line `base`, wrapping
		-- exactly like the float does; without wrap, a horizontal scroll
		-- (leftcol) shifts every row's window. `entry.mirror_map` records, per
		-- box row, which buffer line and starting cell it shows — the highlight
		-- transcriber translates sub-buffer positions through it.
		local leftcol = (not wrap and entry.leftcol) or 0
		local rows, map = {}, {}
		local count = vim.api.nvim_buf_line_count(entry.bufnr)
		local lnum = base
		while #rows < c.h and lnum <= count do
			local line = vim.api.nvim_buf_get_lines(entry.bufnr, lnum - 1, lnum, false)[1] or ""
			if wrap then
				for i, row in ipairs(chop(line, c.w, ts, true)) do
					if #rows >= c.h then
						break
					end
					rows[#rows + 1] = row
					map[#rows] = { lnum = lnum, cell0 = (i - 1) * c.w }
				end
			else
				-- render cells [leftcol, leftcol + w): chop wide enough, cut the
				-- prefix by display cells (a wide char straddling the cut pads left)
				local row = chop(line, leftcol + c.w, ts, false)[1]
				local slice = row:sub(width.cell_to_byte(row, leftcol) + 1)
				local d = width.str(slice)
				if d < c.w then
					slice = (" "):rep(c.w - d) .. slice
				end
				rows[#rows + 1] = slice
				map[#rows] = { lnum = lnum, cell0 = leftcol }
			end
			lnum = lnum + 1
		end
		while #rows < c.h do
			rows[#rows + 1] = (" "):rep(c.w)
		end
		entry.mirror_map = map

		local last = vim.api.nvim_buf_line_count(target.bufnr) - 1
		-- Row-diffed: only rows whose cells actually changed are written. A
		-- redundant set_text is not free — rewriting the line the CURRENT
		-- window's cursor sits on, in the same tick the covering float changes,
		-- makes nvim recomposite the whole float (~a full-float terminal repaint
		-- per streamed append with the cursor parked over the transcript). And
		-- marks only need repair where a write inverted them.
		local wrote_y0, wrote_y1
		vim.bo[target.bufnr].modifiable = true
		for i = 0, c.h - 1 do
			local y = c.y + i
			if y >= math.max(0, visible.y) and y <= last and y < visible.y + visible.h then
				local root_line = vim.api.nvim_buf_get_lines(target.bufnr, y, y + 1, false)[1] or ""
				local b0 = width.cell_to_byte(root_line, visible.x)
				local b1 = width.cell_to_byte(root_line, visible.x + visible.w)
				local row = clip.slice(rows[i + 1], visible.x - c.x, visible.x - c.x + visible.w)
				if b1 <= #root_line and root_line:sub(b0 + 1, b1) ~= row then
					vim.api.nvim_buf_set_text(target.bufnr, y, b0, y, b1, { row })
					wrote_y0 = wrote_y0 or y
					wrote_y1 = y
				end
			end
		end
		vim.bo[target.bufnr].modifiable = false
		if wrote_y0 then
			repaint_row_marks(wrote_y0, wrote_y1)
		end
		-- what we painted over, so the box can be restored when it moves or dies
		entry.mirrored = visible
	end

	-- Undo a mirror: write the host's retained canvas (the pre-mirror ground
	-- truth) back over box `b`. Damage-tracked flushes leave unchanged rows
	-- alone, so a mirror outlives its widget unless somebody cleans it up —
	-- this runs when a widget is destroyed or its box changes.
	local function restore_box(b)
		local canvas = target.canvas_lines
		if not canvas or not vim.api.nvim_buf_is_valid(target.bufnr) or b.w <= 0 then
			return
		end
		local last = vim.api.nvim_buf_line_count(target.bufnr) - 1
		vim.bo[target.bufnr].modifiable = true
		for y = math.max(b.y, 0), math.min(b.y + b.h - 1, last) do
			local cline = canvas[y + 1]
			if cline then
				local root_line = vim.api.nvim_buf_get_lines(target.bufnr, y, y + 1, false)[1] or ""
				local b0 = width.cell_to_byte(root_line, b.x)
				local b1 = width.cell_to_byte(root_line, b.x + b.w)
				if b1 <= #root_line then
					local s0 = width.cell_to_byte(cline, b.x)
					local s1 = width.cell_to_byte(cline, b.x + b.w)
					vim.api.nvim_buf_set_text(target.bufnr, y, b0, y, b1, { cline:sub(s0 + 1, s1) })
				end
			end
		end
		vim.bo[target.bufnr].modifiable = false
		repaint_row_marks(b.y, b.y + b.h - 1)
	end

	-- Copy the sub buffer's queryable highlights onto the mirror region (only
	-- for render="focus", where the mirror is looked at). Three sources cover a
	-- typical buffer almost completely:
	--   * persistent extmarks — diagnostics, LSP semantic tokens, inlay-hint
	--     and plugin marks; anything nvim_buf_get_extmarks returns. hl_group
	--     spans translate through entry.mirror_map (wrap-aware).
	--   * regex :syntax — sampled per cell with synID when the buffer declares
	--     a syntax (b:current_syntax), compressed into runs.
	--   * treesitter — its decoration-provider marks are ephemeral (they exist
	--     only during a redraw, never queryable), but when a highlighter is
	--     ACTIVE on the buffer the same captures recompute from the parse tree:
	--     the highlights query runs per mirrored line, injections included.
	-- Still not modeled: other decoration providers (indent guides, ...) and
	-- layout-changing features (conceal, inline virt_text, folds) — the mirror
	-- shows buffer text.
	local function transcribe(entry)
		local c = entry.node.content
		entry.ns = entry.ns or vim.api.nvim_create_namespace("fibrous_inline_mirror_" .. entry.winid)
		local last = vim.api.nvim_buf_line_count(target.bufnr) - 1
		-- Clear the WHOLE namespace, not just the box rows: every canvas flush
		-- is a full set_lines that RELOCATES existing marks out of the box,
		-- where a ranged clear would miss them forever — they accumulate by the
		-- hundreds per flush and frame times grow linearly.
		vim.api.nvim_buf_clear_namespace(target.bufnr, entry.ns, 0, -1)
		local map = entry.mirror_map or {}
		local ts = vim.bo[entry.bufnr].tabstop
		local syn = vim.b[entry.bufnr].current_syntax
		local ts_hl = vim.treesitter.highlighter.active[entry.bufnr]

		-- synID sampling and treesitter query runs cost milliseconds per
		-- widget: cache whole-line runs keyed by changedtick (+ source
		-- presence), so flush frames over an unchanged buffer only re-place
		-- extmarks. Runs are absolute cells over the full line
		-- (window-independent): wrap continuation rows and later repositions
		-- all reuse them.
		local tick = vim.api.nvim_buf_get_changedtick(entry.bufnr)
		local cache = entry.syn_cache
		if not cache or cache.tick ~= tick or cache.syntax ~= syn or cache.has_ts ~= (ts_hl ~= nil) then
			cache = { tick = tick, syntax = syn, has_ts = ts_hl ~= nil, rows = {}, ts_rows = {} }
			entry.syn_cache = cache
		end
		local function syn_runs(lnum, sline)
			local runs = cache.rows[lnum]
			if runs then
				return runs
			end
			runs = {}
			vim.api.nvim_buf_call(entry.bufnr, function()
				local byte, cell = 1, 0
				local run_hl, run_s = nil, 0
				for ch in sline:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
					local cw = ch == "\t" and (ts - (cell % ts)) or width.char(ch)
					local id = vim.fn.synID(lnum, byte, 1)
					local name = id ~= 0 and vim.fn.synIDattr(vim.fn.synIDtrans(id), "name") or nil
					if name == "" then
						name = nil
					end
					if name ~= run_hl then
						if run_hl then
							runs[#runs + 1] = { s = run_s, e = cell, hl = run_hl }
						end
						run_hl, run_s = name, cell
					end
					byte = byte + #ch
					cell = cell + cw
				end
				if run_hl then
					runs[#runs + 1] = { s = run_s, e = cell, hl = run_hl }
				end
			end)
			cache.rows[lnum] = runs
			return runs
		end

		-- Treesitter runs for one buffer line (1-based lnum), from the ACTIVE
		-- highlighter's language tree: parse the row, then run each language's
		-- highlights query over it — the same captures the float would show,
		-- injections included. Cells are absolute over the full line, like
		-- syn_runs. Priorities keep the capture order above the syntax runs, and
		-- an explicit (#set! priority n) offsets within that band.
		local function ts_runs(lnum, sline)
			local runs = cache.ts_rows[lnum]
			if runs then
				return runs
			end
			runs = {}
			cache.ts_rows[lnum] = runs
			local row = lnum - 1
			local ltree_root = ts_hl.tree
			ltree_root:parse({ row, row + 1 })
			local function visit(ltree)
				local lang = ltree:lang()
				local query = vim.treesitter.query.get(lang, "highlights")
				if query then
					for _, tstree in pairs(ltree:trees()) do
						local root = tstree:root()
						local sr, _, er = root:range()
						if sr <= row and er >= row then
							for capture, node, metadata in query:iter_captures(root, entry.bufnr, row, row + 1) do
								local name = query.captures[capture]
								if
									name ~= "spell"
									and name ~= "nospell"
									and name ~= "conceal"
									and name:sub(1, 1) ~= "_"
								then
									local nsr, nsc, ner, nec = node:range()
									local s_byte = nsr < row and 0 or nsc
									local e_byte = ner > row and #sline or nec
									if s_byte < e_byte then
										local mprio = (metadata[capture] or {}).priority or metadata.priority
										runs[#runs + 1] = {
											s = width.str(sline:sub(1, s_byte)),
											e = width.str(sline:sub(1, e_byte)),
											hl = "@" .. name .. "." .. lang,
											prio = 4100 + (tonumber(mprio) or 100),
										}
									end
								end
							end
						end
					end
				end
				for _, child in pairs(ltree:children()) do
					visit(child)
				end
			end
			visit(ltree_root)
			return runs
		end

		-- One hl span at box row `i` (1-based), box-relative cells [s, e).
		local function mark(i, s, e, hl, prio)
			local y = c.y + i - 1
			local visible = clip.visible(entry.node, { x = c.x + s, y = y, w = e - s, h = 1 })
			s, e = visible.x - c.x, visible.x + visible.w - c.x
			if visible.h <= 0 or y < 0 or y > last or s >= e then
				return
			end
			local root_line = vim.api.nvim_buf_get_lines(target.bufnr, y, y + 1, false)[1] or ""
			vim.api.nvim_buf_set_extmark(target.bufnr, entry.ns, y, width.cell_to_byte(root_line, c.x + s), {
				end_col = width.cell_to_byte(root_line, c.x + e),
				hl_group = hl,
				priority = prio,
			})
		end

		for i = 1, c.h do
			local m = map[i]
			if m then
				local sline = vim.api.nvim_buf_get_lines(entry.bufnr, m.lnum - 1, m.lnum, false)[1] or ""

				for _, mk in
					ipairs(
						vim.api.nvim_buf_get_extmarks(
							entry.bufnr,
							-1,
							{ m.lnum - 1, 0 },
							{ m.lnum - 1, -1 },
							{ details = true, overlap = true }
						)
					)
				do
					local d = mk[4]
					if d.hl_group then
						-- clamp a (possibly multi-line) span to this buffer line, in cells
						local s_byte = mk[2] < m.lnum - 1 and 0 or mk[3]
						local e_byte = (d.end_row or mk[2]) > m.lnum - 1 and #sline or (d.end_col or mk[3])
						local s_cell = math.max(width.str(sline:sub(1, s_byte)), m.cell0)
						local e_cell = math.min(width.str(sline:sub(1, e_byte)), m.cell0 + c.w)
						-- +8: above the canvas's base spans (4096) without reordering
						-- the copied marks relative to each other
						mark(i, s_cell - m.cell0, e_cell - m.cell0, d.hl_group, (d.priority or 4096) + 8)
					end
				end

				if syn then
					for _, run in ipairs(syn_runs(m.lnum, sline)) do
						local s = math.max(run.s, m.cell0)
						local e = math.min(run.e, m.cell0 + c.w)
						if s < e then
							mark(i, s - m.cell0, e - m.cell0, run.hl, 4100)
						end
					end
				end

				if ts_hl then
					for _, run in ipairs(ts_runs(m.lnum, sline)) do
						local s = math.max(run.s, m.cell0)
						local e = math.min(run.e, m.cell0 + c.w)
						if s < e then
							mark(i, s - m.cell0, e - m.cell0, run.hl, run.prio)
						end
					end
				end
			end
		end
	end

	-- Place a popup float AT its anchor point. Popups deliberately escape the
	-- mount's box: only the ANCHOR gates visibility (scrolled out of the root
	-- viewport hides it); the body clips against the EDITOR, via popup_place.
	-- A display-only surface — no mirror, no view management, no focus.
	local function reposition_popup(entry)
		local node = entry.node
		local r = node.rect
		local rv
		vim.api.nvim_win_call(root_winid, function()
			rv = vim.fn.winsaveview()
		end)
		local ay = r.y - (rv.topline - 1)
		local ax = r.x - (rv.leftcol or 0)
		local view_h = vim.api.nvim_win_get_height(root_winid)
		-- ay == view_h still shows: the anchor row sits one past the widget
		-- above it, so a widget on the LAST visible row drops its popup below
		-- the mount's box — exactly the escape popups exist for.
		if ay < 0 or ay > view_h or (node.clip and not clip.contains(node.clip, r.x, r.y - 1)) then
			if entry.applied_geo ~= "hide" then
				vim.api.nvim_win_set_config(entry.winid, { hide = true })
				entry.applied_geo = "hide"
			end
			return
		end
		-- Editor-absolute anchor: this level's origin (pane-relative when the
		-- mount is pane-backed, editor otherwise) plus the viewport offset,
		-- plus the pane's own position so the clamp runs in editor space.
		local origin = anchor_winid and get_origin() or root_text_origin()
		local pane = anchor_winid and vim.api.nvim_win_get_position(anchor_winid) or { 0, 0 }
		local abs = { row = pane[1] + origin[1] + ay, col = pane[2] + origin[2] + ax }
		local inner = node.inner
		local content = {
			w = math.max(inner and inner.size and inner.size.w or 1, 1),
			h = math.max(vim.api.nvim_buf_line_count(entry.bufnr), 1),
		}
		local editor = { w = vim.o.columns, h = vim.o.lines - vim.o.cmdheight }
		local g = M.popup_place(abs, content, editor, (node.props or {}).flip_offset)
		local geo = table.concat({ g.row, g.col, g.w, g.h }, ":")
		if entry.applied_geo ~= geo then
			vim.api.nvim_win_set_config(entry.winid, {
				relative = anchor_winid and "win" or "editor",
				win = anchor_winid,
				row = g.row - pane[1],
				col = g.col - pane[2],
				width = g.w,
				height = g.h,
				hide = false,
			})
			entry.applied_geo = geo
		end
	end

	-- Place `entry`'s float over the visible slice of its content box, given
	-- the root's current scroll position. `forced` means a flush just spliced
	-- rows through the content box: the mirror there is canvas-blank again and
	-- must be re-extracted no matter what the memo says.
	local function reposition(entry, forced)
		if not (vim.api.nvim_win_is_valid(root_winid) and vim.api.nvim_win_is_valid(entry.winid)) then
			return
		end
		-- A nested manager's "root" is a container float, which can itself be
		-- hidden (fully occluded in ITS parent): everything under it hides too.
		if vim.api.nvim_win_get_config(root_winid).hide then
			vim.api.nvim_win_set_config(entry.winid, { hide = true })
			return
		end
		if entry.node.subwin == "popup" then
			reposition_popup(entry)
			return
		end
		local c = entry.node.content
		-- The root scrolls both ways (it is nowrap, so a trackpad/zl can move
		-- leftcol): the float offsets by topline AND leftcol, clipping on both
		-- axes symmetrically.
		local rv
		vim.api.nvim_win_call(root_winid, function()
			rv = vim.fn.winsaveview()
		end)
		local top_off = rv.topline - 1
		local left_off = rv.leftcol or 0
		local view_h = vim.api.nvim_win_get_height(root_winid)
		local view_w = vim.api.nvim_win_get_width(root_winid)
		local y0 = c.y - top_off
		local y1 = y0 + c.h - 1
		local vis_top, vis_bot = math.max(y0, 0), math.min(y1, view_h - 1)
		local x0 = c.x - left_off
		local x1 = x0 + c.w - 1
		local vis_left, vis_right = math.max(x0, 0), math.min(x1, view_w - 1)
		local visible = clip.visible(entry.node, c)
		vis_top, vis_bot = math.max(vis_top, visible.y - top_off), math.min(vis_bot, visible.y + visible.h - 1 - top_off)
		vis_left, vis_right = math.max(vis_left, visible.x - left_off), math.min(vis_right, visible.x + visible.w - 1 - left_off)

		-- The widget may have scroll state of its own (an editor taller than its
		-- window). Capture its view BEFORE the resize below: shrinking a window
		-- makes nvim re-anchor topline around the cursor, which would pollute
		-- the reconstruction. `base` is the widget's own scroll = the displayed
		-- topline minus the clip we last applied (entry.clip).
		local focused = entry.winid == vim.api.nvim_get_current_win()
		if focused and forced then
			-- The splice blanked our box while the float covered it. We must not
			-- touch the view mid-typing, but the memo now lies: invalidate it so
			-- leaving the widget re-extracts (else the mirror shows blank until
			-- some later flush happens to hit the box again).
			entry.extracted = nil
		end
		local v, base
		if not focused then
			vim.api.nvim_win_call(entry.winid, function()
				v = vim.fn.winsaveview()
			end)
			base = math.max(v.topline - (entry.clip or 0), 1)
			entry.base = base
			-- like base: the displayed leftcol minus the horizontal clip we last
			-- applied is the widget's OWN horizontal scroll
			entry.leftcol = math.max((v.leftcol or 0) - (entry.lclip or 0), 0)
			-- Extraction memo: the mirror + transcription depend only on the
			-- widget's own view (base, leftcol), its buffer and the box — none of
			-- which a pure root scroll or an elsewhere-damage flush changes. Redo
			-- them only when a splice blanked the box (forced), a highlight event
			-- flagged the entry (view_dirty), or the key moved. With syntax on,
			-- extraction dominates the frame (~3ms per widget) — this skip is what
			-- keeps scrolling and unrelated updates flat.
			local key = table.concat({
				base,
				entry.leftcol,
				vim.api.nvim_buf_get_changedtick(entry.bufnr),
				c.x,
				c.y,
				c.w,
				c.h, visible.x, visible.y, visible.w, visible.h,
			}, ":")
			if forced or entry.view_dirty or entry.extracted ~= key then
				-- A moved/resized box leaves the old one's mirror stranded (no full
				-- repaint sweeps it away anymore): restore the canvas there first.
				local mb = entry.mirrored
				if mb and not clip.equal(mb, visible) then
					restore_box(mb)
				end
				mirror(entry)
				if policy(entry) == "focus" then
					transcribe(entry)
				end
				entry.extracted = key
				entry.view_dirty = nil
			end
		end

		-- Hidden: occluded/zero-sized, or a render="focus" widget that nobody is
		-- editing (entry.revealing is enter()'s "about to focus" escape hatch).
		if
			vis_bot < vis_top
			or vis_right < vis_left
			or c.w <= 0
			or (policy(entry) == "focus" and not focused and not entry.revealing)
		then
			-- Idempotent: a float already hidden must not be re-hidden. Every
			-- nvim_win_set_config REDRAWS the float, so a root flush from an
			-- animation elsewhere (weave's water) would otherwise churn every
			-- subwindow each frame — the ssh+tmux transcript flicker that never
			-- settles.
			if entry.applied_geo ~= "hide" then
				vim.api.nvim_win_set_config(entry.winid, { hide = true })
				entry.applied_geo = "hide"
			end
			return
		end

		-- Only reconfigure when the visible geometry actually moved (see above):
		-- an unchanged box under a busy root stays put, no redraw.
		--
		-- NEVER anchored relative="win" to the ROOT: nvim redraws a win-anchored
		-- float WHOLE whenever its buffer changed in the same cycle its ANCHOR
		-- window had any redraw-worthy activity: a plain cursor move suffices
		-- (raw nvim 0.12, no fibrous involved). Hover painting toggles one
		-- extmark in a container's buffer per boundary crossing, so hjkl over
		-- role rows (weave's tool calls) was a full-float terminal repaint per
		-- keystroke: the requests.md full-redraw regression; same for streaming
		-- while the user navigates.
		--
		-- Pane-backed mounts anchor to the backing PANE instead: it is inert (a
		-- scratch buffer nobody edits, no cursor ever rests there), so the
		-- pathology cannot trigger, and nvim recomputes the float's position
		-- from the pane during every redraw: the floats ride layout moves
		-- (terminal resize, new splits) ATOMICALLY, no stale frame between the
		-- move and the deferred relayout.
		--
		-- The pane-relative origin comes from get_origin (the parent's last
		-- APPLIED offset; {0,0} at the top, where the root float is pinned to
		-- the pane), NEVER from nvim_win_get_position on a float: between a
		-- set_config and the next redraw a float reports a stale composite
		-- (anchor position + its old position). Editor anchoring read exactly
		-- that lie: every WinResized-triggered sync (terminal resize, the pum
		-- info popup resizing per keystroke) planted the subwindows at roughly
		-- DOUBLE the pane offset for a frame, then snapped them back: the
		-- transcript's teleport-right-and-back.
		-- The origin joins the geometry memo either way, so a sync after the
		-- root moved relative to its anchor reconfigures the float; mount
		-- relayouts on WinResized/VimResized cover size changes between flushes.
		local origin = anchor_winid and get_origin() or root_text_origin()
		local geo = table.concat(
			{ origin[1], origin[2], vis_top, vis_left, vis_right - vis_left + 1, vis_bot - vis_top + 1 },
			":"
		)
		local geo_changed = entry.applied_geo ~= geo
		-- the anchor-relative offset a nested manager's get_origin hands out
		entry.applied_origin = { origin[1] + vis_top, origin[2] + vis_left }
		if geo_changed then
			vim.api.nvim_win_set_config(entry.winid, {
				relative = anchor_winid and "win" or "editor",
				win = anchor_winid,
				row = origin[1] + vis_top,
				col = origin[2] + vis_left,
				width = vis_right - vis_left + 1,
				height = vis_bot - vis_top + 1,
				hide = false,
			})
			entry.applied_geo = geo
		end
		-- Clipped at the top: scroll the float's own viewport so the slice below
		-- the occlusion edge is what shows — the clip COMPOSES with the widget's
		-- own scroll (base + clipped). The rest of the view (cursor, columns) is
		-- preserved; the cursor is only dragged as far as keeping topline valid
		-- requires. NEVER while the float is focused: a resync in the middle of
		-- typing (on_change → re-render → flush → here) would yank the cursor
		-- between keystrokes.
		local clipped = vis_top - y0
		local lclip = vis_left - x0
		if not focused then
			local height = vis_bot - vis_top + 1
			v.topline = base + clipped
			v.lnum = math.min(math.max(v.lnum, v.topline), v.topline + height - 1)
			-- Left clip composes into the widget's own leftcol the same way — but
			-- only for nowrap floats: with wrap, leftcol is meaningless and a
			-- narrowed window REWRAPS instead (known mirror divergence, accepted).
			if not vim.wo[entry.winid].wrap then
				v.leftcol = (entry.leftcol or 0) + lclip
				-- keep the cursor inside the horizontal view: winrestview would
				-- otherwise let nvim re-scroll to reveal it, undoing the clip
				local w = vis_right - vis_left + 1
				local line = vim.api.nvim_buf_get_lines(entry.bufnr, v.lnum - 1, v.lnum, false)[1] or ""
				local cell = width.str(line:sub(1, math.min(v.col, #line)))
				if cell < v.leftcol then
					v.col = width.cell_to_byte(line, v.leftcol)
				elseif cell >= v.leftcol + w then
					v.col = width.cell_to_byte(line, v.leftcol + w - 1)
				end
			end
			-- winrestview also redraws, so skip it when the target view is
			-- unchanged AND the geometry held. A resize (geo_changed) makes nvim
			-- re-anchor topline around the cursor, so the restore MUST run then to
			-- reassert base + clip — the memo only guards the truly-idle case.
			local vkey = table.concat({ v.topline, v.lnum, v.leftcol or 0, v.col or 0 }, ":")
			if geo_changed or entry.applied_view ~= vkey then
				vim.api.nvim_win_call(entry.winid, function()
					vim.fn.winrestview(v)
				end)
				entry.applied_view = vkey
			end
		end
		-- Record the clip for the geometry just applied EVEN WHILE FOCUSED:
		-- the view is deliberately left alone then, but the resize above makes
		-- nvim re-anchor topline around the cursor — so the own-scroll
		-- reconstruction at the next capture (base = topline - clip) must
		-- subtract the clip this geometry has, not the last unfocused visit's.
		-- A stale clip is a phantom scroll: the mirror renders the wrong slice
		-- and the next entry teleports.
		entry.clip = clipped
		entry.lclip = lclip

		-- A focused CONTENT-SIZED widget (box h == line count: the auto-sized
		-- cell) gets the view guarantees a real buffer would give while its
		-- content grows under the cursor (requests.md autoresize wonkiness):
		--   * growth past the viewport bottom scrolls the PAGE, like typing at
		--     the bottom of any window. The root scroll fires WinScrolled,
		--     whose resync re-runs reposition against the new offsets
		--     (converging: once the row is visible nothing more is asked).
		--     Fixed-mode roots are naturally immune — their canvas exactly
		--     fills the viewport, so the clamp holds topline at 1;
		--   * its own viewport stays pinned to base+clip — between the edit
		--     and the relayout nvim scrolls the stale-height float internally
		--     to chase the cursor, and that drift must not survive the resize
		--     (content-sized means every line has a box row, so once the
		--     root shows the cursor's row the pin cannot hide the cursor).
		if focused and vim.api.nvim_buf_line_count(entry.bufnr) == c.h then
			local pos = vim.api.nvim_win_get_cursor(entry.winid)
			local row = c.y + pos[1] - 1 -- 0-based root-buffer row of the cursor's line
			local want
			if row - top_off > view_h - 1 then
				want = row - view_h + 2 -- 1-based topline landing the row on the last row
			elseif row - top_off < 0 then
				want = row + 1 -- landing it on the first
			end
			if want then
				vim.api.nvim_win_call(root_winid, function()
					vim.fn.winrestview({ topline = want })
				end)
				return -- the WinScrolled resync reruns this with fresh offsets
			end
			local fv
			vim.api.nvim_win_call(entry.winid, function()
				fv = vim.fn.winsaveview()
			end)
			if fv.topline ~= 1 + clipped then
				vim.api.nvim_win_call(entry.winid, function()
					vim.fn.winrestview({ topline = 1 + clipped })
				end)
			end
		end
	end

	-- Move the root cursor to buffer cell (row, x) [0-indexed] and focus the
	-- root. No-op when the target is outside the root buffer — an edge motion
	-- with nowhere to go stays put rather than letting the root clamp the
	-- cursor back inside the widget (which would immediately re-enter it).
	local function exit_to(row, x)
		if not vim.api.nvim_win_is_valid(root_winid) then
			return
		end
		if row < 0 or x < 0 or row >= vim.api.nvim_buf_line_count(target.bufnr) then
			return
		end
		local line = vim.api.nvim_buf_get_lines(target.bufnr, row, row + 1, false)[1] or ""
		if x >= width.str(line) then
			return
		end
		vim.api.nvim_set_current_win(root_winid)
		vim.api.nvim_win_set_cursor(root_winid, { row + 1, width.cell_to_byte(line, x) })
	end

	-- Click-to-insert policy: clicking a text field means "edit it" — a
	-- pointer user may have no keyboard at all (on mobile the OSK only
	-- appears once the guest is in an insert-ish mode, so normal mode is a
	-- trap you cannot type your way out of). text_input defaults on;
	-- raw_buffer (arbitrary content, often read-only) defaults off;
	-- props.insert_on_click overrides either way. Keyboard entry (<CR>, the
	-- i/a/o replays) is never affected.
	local function click_insert(entry)
		local props = entry.node.props or {}
		if props.insert_on_click ~= nil then
			return props.insert_on_click
		end
		return entry.node.subwin == "text_input"
	end

	-- Translate a root-buffer cell (row, x) into the (lnum, display cell) of the
	-- float buffer it overlays. Land where the user is LOOKING.
	--
	-- A SHOWN, NOWRAP float (a container, or a revealed input) is the source of
	-- truth for what's on screen, and its scroll can move WITHOUT a mirror
	-- refresh — follow-mode (and any code) scrolls the float via a deferred
	-- set_cursor after sync ran, so the cached `base`/`mirror_map` go stale. Read
	-- the float's LIVE topline instead: the box's display row `row - c.y` sits at
	-- buffer line `topline + (row - c.y) - clip` (clip = rows occluded off the
	-- top). A stale base gave a constant row offset AND, being an off-screen
	-- line, made the set_cursor scroll the float to reveal it. The mirror map is
	-- still the fallback for a hidden or WRAPPING float (raw_buffer), where box
	-- row ≠ buffer line.
	--
	-- `content` is false when (row, x) is in the float's BLANK PADDING — box rows
	-- past the last buffer line, when the box is taller than its content. The
	-- lnum still clamps to a real (last) line so a focus can land, but
	-- hover/activation use `content` to NOT act: a pointer over the dead space
	-- below the text must not clamp onto — and press — the last line's button.
	---@param entry table  a subwindow float entry
	---@param row integer  root-buffer row (0-indexed)
	---@param x integer  root-buffer display cell (0-indexed)
	---@return integer lnum  1-indexed line in the float's buffer (clamped)
	---@return integer cell  display cell within that line
	---@return boolean content  whether the cell is over real content (not padding)
	local function translate(entry, row, x)
		local c = entry.node.content
		local count = vim.api.nvim_buf_line_count(entry.bufnr)
		local cell = (entry.leftcol or 0) + math.max(x - c.x, 0)

		if
			vim.api.nvim_win_is_valid(entry.winid)
			and not vim.api.nvim_win_get_config(entry.winid).hide
			and not vim.wo[entry.winid].wrap
		then
			local info = vim.fn.getwininfo(entry.winid)[1]
			if info then
				local lnum = info.topline + (row - c.y) - (entry.clip or 0)
				if lnum >= 1 and lnum <= count then
					return lnum, cell, true
				end
				return math.min(math.max(lnum, 1), count), cell, false
			end
		end

		if entry.mirror_map then
			local m = entry.mirror_map[row - c.y + 1]
			if m and m.lnum <= count then
				return m.lnum, m.cell0 + math.max(x - c.x, 0), true
			end
			-- mirrored, but no map entry for this box row → blank padding below
			-- the content; clamp to the last line for focus, flag as dead space.
			return count, cell, false
		end
		local raw = (entry.base or 1) + (row - c.y)
		return math.min(math.max(raw, 1), count), cell, raw >= 1 and raw <= count
	end

	-- Focus `entry`'s float, placing its cursor at root-buffer cell (row, x)
	-- translated into the float's content (clamped to its lines). `insert`
	-- (the click path) also starts insert mode when the policy allows. A
	-- render="focus" float is revealed first (it cannot be entered hidden);
	-- false when there is nothing focusable (fully occluded).
	local function enter(entry, row, x, insert)
		if not vim.api.nvim_win_is_valid(entry.winid) then
			return false
		end
		if policy(entry) == "focus" then
			entry.revealing = true
			reposition(entry)
			entry.revealing = nil
		end
		if vim.api.nvim_win_get_config(entry.winid).hide then
			return false
		end
		local lnum, cell = translate(entry, row, x)
		local line = vim.api.nvim_buf_get_lines(entry.bufnr, lnum - 1, lnum, false)[1] or ""
		vim.api.nvim_set_current_win(entry.winid)
		vim.api.nvim_win_set_cursor(entry.winid, { lnum, width.cell_to_byte(line, cell) })
		-- The anchor must follow the cursor we just placed, NOW: activation can
		-- relayout the container before any CursorMoved fires, and reanchoring
		-- to the pre-entry anchor (follow-to-bottom's last line) would yank the
		-- cursor off the very cell the user targeted (the <CR> teleport).
		if entry.child_interact then
			entry.child_interact.recapture()
		end
		if insert and click_insert(entry) then
			-- takes effect when the calling mapping ends; a click past the end
			-- of the line appends (GUI caret lands after the text)
			vim.cmd(cell >= width.str(line) and "startinsert!" or "startinsert")
		end
		return true
	end

	-- The float cursor's (pos, display cell) — cells because the root target of
	-- a vertical exit must keep the cursor's visual column, not its byte one.
	local function float_cursor(entry)
		local pos = vim.api.nvim_win_get_cursor(entry.winid)
		local line = vim.api.nvim_buf_get_lines(entry.bufnr, pos[1] - 1, pos[1], false)[1] or ""
		return pos, width.str(line:sub(1, pos[2]))
	end

	-- Is the float cursor at the buffer edge `dir` would cross?
	local function at_edge(entry, dir)
		local pos = vim.api.nvim_win_get_cursor(entry.winid)
		if dir == "k" then
			return pos[1] == 1
		elseif dir == "j" then
			return pos[1] == vim.api.nvim_buf_line_count(entry.bufnr)
		elseif dir == "h" then
			return pos[2] == 0
		end
		return vim.api.nvim_win_call(entry.winid, function()
			return vim.fn.charcol(".") >= vim.fn.strchars(vim.fn.getline("."))
		end)
	end

	-- The parent box cell (row, col) that currently SHOWS the float's cursor —
	-- enter()'s translation the other way, clamped into the content box. Both
	-- the directional exit and the <Esc> pop-out land off this.
	--
	-- Like translate(), a SHOWN, NOWRAP float's LIVE view is the source of
	-- truth: a focused float scrolls WITHOUT a mirror refresh (only a root
	-- scroll resyncs), so the cached mirror_map/base go stale the moment the
	-- user scrolls — the stale inversion clamped every exit to the box bottom
	-- (the requests.md <Esc> teleport in a scrolled transcript). The mirror map
	-- stays as the inversion for a hidden or WRAPPING float (raw_buffer), where
	-- box row ≠ buffer line, with the arithmetic fallback for a widget that
	-- never mirrored.
	local function cursor_box_cell(entry)
		local pos, cell = float_cursor(entry)
		local c = entry.node.content
		local drow, dcell
		if
			vim.api.nvim_win_is_valid(entry.winid)
			and not vim.api.nvim_win_get_config(entry.winid).hide
			and not vim.wo[entry.winid].wrap
		then
			local v = vim.api.nvim_win_call(entry.winid, vim.fn.winsaveview)
			drow = pos[1] - v.topline + (entry.clip or 0)
			dcell = math.max(cell - (v.leftcol or 0), 0)
		else
			for i, mm in ipairs(entry.mirror_map or {}) do
				if mm.lnum == pos[1] and cell >= mm.cell0 and cell < mm.cell0 + c.w then
					drow, dcell = i - 1, cell - mm.cell0
					break
				end
			end
			drow = drow or (pos[1] - (entry.base or 1))
			dcell = dcell or math.max(cell - (entry.leftcol or 0), 0)
		end
		local srow = math.min(math.max(c.y + drow, c.y), c.y + c.h - 1)
		local scol = math.min(math.max(c.x + dcell, c.x), c.x + c.w - 1)
		return srow, scol
	end

	-- Step out of the float in direction `dir`, one cell past the CONTENT box:
	-- with a border that is the border cell itself — symmetric with entry, where
	-- the root cursor crosses the border one keypress at a time. Vertical exits
	-- keep the column, horizontal exits keep the row.
	local function exit_dir(entry, dir)
		local c = entry.node.content
		local srow, scol = cursor_box_cell(entry)
		if dir == "k" then
			exit_to(c.y - 1, scol)
		elseif dir == "j" then
			exit_to(c.y + c.h, scol)
		elseif dir == "h" then
			exit_to(srow, c.x - 1)
		else
			exit_to(srow, c.x + c.w)
		end
	end

	-- Pop focus back to the parent WITHOUT crossing an edge (requests.md: <Esc>
	-- from normal mode in a focused subwindow unfocuses it): land the root cursor
	-- on the widget's OWN cell, so it stays over the widget and a second <CR>
	-- re-enters where you left off.
	local function exit_here(entry)
		exit_to(cursor_box_cell(entry))
	end

	-- Buffer-local traversal maps. A raw_buffer's buffer may be shown in other
	-- windows too, so every callback falls back to the native motion unless the
	-- float itself is the current window.
	local function map_motions(entry)
		local function map(modes, lhs, fn)
			vim.keymap.set(modes, lhs, fn, { buffer = entry.bufnr, nowait = true, desc = "fibrous: subwin traversal" })
			for _, mode in ipairs(type(modes) == "table" and modes or { modes }) do
				entry.maps[#entry.maps + 1] = { mode, lhs }
			end
		end
		entry.map = map

		-- capture_cursor (requests.md): the widget HOLDS the cursor — edge
		-- h/j/k/l and <C-d>/<C-u> stay native motions inside the float instead
		-- of stepping out into the page; <Esc> (and <C-w>, which acts on the
		-- host pane anyway) remain the ways out. Off by default; a notebook
		-- cell is the kind of widget that wants deliberate exits only. Read at
		-- fire time from the latest committed props, like every handler here.
		local function captures(e)
			return (e.node.props or {}).capture_cursor and true or false
		end

		for _, key in ipairs({ "h", "j", "k", "l" }) do
			map("n", key, function()
				if vim.api.nvim_get_current_win() == entry.winid and at_edge(entry, key) and not captures(entry) then
					exit_dir(entry, key)
				else
					vim.cmd("normal! " .. vim.v.count1 .. key)
				end
			end)
		end
		-- <C-w> acts on the HOST pane from any depth (requests.md): a fibrous
		-- mount is ONE window, however many floats implement it. <Esc> pops
		-- focus and edge h/j/k/l steps out, so window commands are reserved
		-- for real window work. The argument key(s) are read here ("g" takes
		-- one more), then [count]<C-w>{arg} replays natively FROM the pane; a
		-- command that focuses no other window hands focus back to the app
		-- instead of stranding it on the blank backing pane.
		map("n", "<C-w>", function()
			if vim.api.nvim_get_current_win() ~= entry.winid then
				vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-w>", true, false, true), "n", false)
				return
			end
			local count = vim.v.count
			local ok, ch = pcall(vim.fn.getcharstr)
			if not ok or ch == "" then
				return
			end
			if ch == "g" then
				local gok, gch = pcall(vim.fn.getcharstr)
				if not gok then
					return
				end
				ch = ch .. gch
			end
			if not (vim.api.nvim_win_is_valid(app_winid) and vim.api.nvim_win_is_valid(host_winid)) then
				return
			end
			-- pop the float stack with normal autocmds (the unfocus
			-- bookkeeping must run), then hop UNDER the pane's WinEnter
			-- focus-forwarder onto the pane itself
			vim.api.nvim_set_current_win(app_winid)
			vim.cmd(("noautocmd call win_gotoid(%d)"):format(host_winid))
			vim.cmd(
				("normal! %s%s%s"):format(
					count > 0 and count or "",
					vim.api.nvim_replace_termcodes("<C-w>", true, false, true),
					ch
				)
			)
			if host_winid ~= app_winid and vim.api.nvim_get_current_win() == host_winid then
				vim.api.nvim_set_current_win(app_winid)
			end
		end)
		-- <Esc> in normal mode pops focus back to the parent (requests.md), for
		-- every focusable subwindow. A raw_buffer may be shown elsewhere too, so
		-- outside OUR float it stays native (cancel pending / clear hlsearch).
		map("n", "<Esc>", function()
			if vim.api.nvim_get_current_win() == entry.winid then
				exit_here(entry)
			else
				vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
			end
		end)
		-- Page motions hand off to the root so they are never trapped in a
		-- one-line input — EXCEPT in a container, which is a scrolling region
		-- in its own right: there they stay native (the float scrolls). A
		-- capturing widget keeps them native too (its own float scrolls).
		if entry.node.subwin ~= "container" then
			for _, key in ipairs({ "<C-d>", "<C-u>" }) do
				map("n", key, function()
					if
						vim.api.nvim_get_current_win() == entry.winid
						and vim.api.nvim_win_is_valid(root_winid)
						and not captures(entry)
					then
						vim.api.nvim_set_current_win(root_winid)
					end
					vim.cmd("normal! " .. vim.api.nvim_replace_termcodes(key, true, false, true))
				end)
			end
		end
	end

	-- Keep the mirror synced with the sub buffer: any text change (typing,
	-- :normal, API edits to an unowned raw_buffer, LSP edits) schedules a
	-- reposition — which recaptures the widget's view and rewrites the mirror.
	-- Coalesced like wire_input's watcher; skipped while focused (the float
	-- covers the mirror), the WinLeave refresh below settles it on exit.
	--
	-- An AUTO-SIZED raw_buffer is the exception to "skip while focused": its
	-- BOX is its line count, and no other path schedules a flush for a plain
	-- buffer edit (build_node's rb_count memo bust only helps once a flush
	-- runs for some other reason) — so typing in a focused content-sized cell
	-- scrolled inside a stale-height float until an unrelated flush resized
	-- it around the drifted view (requests.md). A drifted line count goes
	-- through a full host relayout instead, focused or not; on_flush then
	-- syncs every entry, subsuming the plain reposition.
	local function wire_mirror(entry)
		local pending = false
		local function refresh()
			if pending then
				return
			end
			pending = true
			vim.schedule(function()
				pending = false
				if entry.dead or not vim.api.nvim_win_is_valid(entry.winid) then
					return
				end
				local node = entry.node
				if node._rb_count and vim.api.nvim_buf_line_count(entry.bufnr) ~= node._rb_count then
					-- Dirty the fiber's path first: a buffer edit renders nothing, so
					-- without the touch the ROOT's subtree memo returns the whole old
					-- tree before build ever reaches this node's rb_count bust.
					Fiber.touch(node.fiber, Fiber.next_tick())
					host.relayout()
					return
				end
				if entry.winid ~= vim.api.nvim_get_current_win() then
					reposition(entry)
				end
			end)
		end
		vim.api.nvim_buf_attach(entry.bufnr, false, {
			on_lines = function()
				if entry.dead then
					return true -- detach
				end
				refresh()
			end,
		})
		-- Highlight-only changes arrive without on_lines: diagnostics and LSP
		-- semantic tokens land as (persistent) extmark updates with their own
		-- events — and without a changedtick bump, so the extraction memo needs
		-- an explicit dirty flag. pcall: LspTokenUpdate needs nvim 0.10+.
		for _, ev in ipairs({ "DiagnosticChanged", "LspTokenUpdate" }) do
			pcall(vim.api.nvim_create_autocmd, ev, {
				group = group,
				buffer = entry.bufnr,
				callback = function()
					entry.view_dirty = true
					refresh()
				end,
			})
		end
	end

	-- text_input change/submit wiring. Handlers come off entry.node.props at
	-- fire time — sync() refreshes entry.node every flush, so this is always
	-- the latest committed component.
	--
	-- Change detection is nvim_buf_attach, not TextChanged/TextChangedI: those
	-- are main-loop events that never fire while a feedkeys batch is being
	-- processed. on_lines runs under textlock, so the handler (which typically
	-- re-renders, writing the host buffer) is deferred to the main loop,
	-- coalesced so a burst of edits reports once, with the final value.
	local function wire_input(entry)
		local pending = false
		vim.api.nvim_buf_attach(entry.bufnr, false, {
			on_lines = function()
				if entry.dead then
					return true -- detach
				end
				if pending then
					return
				end
				pending = true
				vim.schedule(function()
					pending = false
					if entry.dead or not vim.api.nvim_buf_is_valid(entry.bufnr) then
						return
					end
					local props = entry.node.props or {}
					-- singleline: content that arrived multi-line anyway (a paste,
					-- normal-mode o/O — insert <CR> is a submit, see below) flattens
					-- back to one line, newlines becoming spaces. The rewrite
					-- re-fires on_lines, which reports the flattened value through
					-- this same path.
					if props.singleline and vim.api.nvim_buf_line_count(entry.bufnr) > 1 then
						local joined = buf_value(entry.bufnr):gsub("\n", " ")
						vim.api.nvim_buf_set_lines(entry.bufnr, 0, -1, false, { joined })
						return
					end
					if props.on_change then
						-- Batched dispatch: several sets in one on_change flush once,
						-- before this scheduled callback returns.
						runtime.batch(props.on_change, buf_value(entry.bufnr))
					end
				end)
			end,
		})
		-- <CR> submits in NORMAL mode only (requests.md): in INSERT it stays a
		-- plain newline, so a prompt composes multi-line and submitting is an
		-- explicit act (normal-mode <CR>, or an app key like <C-s>). Insert <CR>
		-- is simply left unmapped — native newline — so nothing to feed back.
		local function submit()
			local props = entry.node.props or {}
			if props.on_submit then
				runtime.batch(props.on_submit, buf_value(entry.bufnr))
				-- clear_on_submit: the buffer is the source of truth after the seed,
				-- so a chat-style "submit empties the input" must be done HERE — the
				-- app has no handle on the buffer to clear it from on_submit.
				if props.clear_on_submit and vim.api.nvim_buf_is_valid(entry.bufnr) then
					vim.api.nvim_buf_set_lines(entry.bufnr, 0, -1, false, { "" })
				end
			end
		end
		entry.map("n", "<CR>", submit)
		-- singleline: there is no newline to compose — insert <CR> submits too.
		-- Fixed at creation like the rest of the buffer wiring (the prop is a
		-- component identity, not something that flips between renders).
		if (entry.node.props or {}).singleline then
			entry.map("i", "<CR>", submit)
		end
	end

	-- Focus styling ("Style rework" S2): the float gaining/losing the cursor
	-- applies the node's `_focus` style override through host state + relayout
	-- (focus changes are rare — always the structural path, no fast path).
	local function set_focus(entry, on)
		local node = entry.node
		if entry.dead or not node.fiber or not (node.style and node.style.focus) then
			return
		end
		host.set_state(node.fiber, "focus", on)
		host.relayout()
	end

	-- The entry currently holding the focus state, so a desync can be healed:
	-- focus can leave a float WITHOUT WinLeave firing (nvim's own startup
	-- re-enters the first window between `-u init` sourcing and VimEnter;
	-- plugins switch windows under `:noautocmd`), which would strand the
	-- _focus style ON. The manager-level WinEnter below reconciles on the
	-- next genuine window entry anywhere.
	-- Focus/blur notification (props.on_focus / props.on_blur, any subwindow
	-- leaf): fired with the buffer's current value wherever focus wiring
	-- observes the transition — the dropdown's open-on-focus and
	-- commit-on-unfocus hang off these.
	local function notify_focus(entry, name)
		if entry.dead or not vim.api.nvim_buf_is_valid(entry.bufnr) then
			return
		end
		local fn = (entry.node.props or {})[name]
		if fn then
			runtime.batch(fn, buf_value(entry.bufnr))
		end
	end

	local focused_entry
	vim.api.nvim_create_autocmd("WinEnter", {
		group = group,
		callback = function()
			local e = focused_entry
			if e and vim.api.nvim_get_current_win() ~= e.winid then
				focused_entry = nil
				set_focus(e, false)
				notify_focus(e, "on_blur")
			end
		end,
	})

	-- WinEnter/WinLeave fire for any window showing the buffer (a raw_buffer's
	-- may be open elsewhere), so both check that OUR float is the one involved.
	local function wire_focus(entry)
		vim.api.nvim_create_autocmd("WinEnter", {
			group = group,
			buffer = entry.bufnr,
			callback = function()
				if vim.api.nvim_get_current_win() == entry.winid then
					focused_entry = entry
					set_focus(entry, true)
					-- A hidden float CAN be entered (<C-w>w cycling, direct API) and
					-- would be edited invisibly; any focus path must reveal it.
					reposition(entry)
					notify_focus(entry, "on_focus")
				end
			end,
		})
		vim.api.nvim_create_autocmd("WinLeave", {
			group = group,
			buffer = entry.bufnr,
			callback = function()
				if vim.api.nvim_get_current_win() == entry.winid then
					focused_entry = nil
					set_focus(entry, false)
					notify_focus(entry, "on_blur")
					-- reposition skips focused floats (typing must not be yanked
					-- around), so edits made while focused settle into the mirror now.
					-- Deferred: WinLeave fires while the float is still current.
					vim.schedule(function()
						if not entry.dead then
							reposition(entry)
						end
					end)
				end
			end,
		})
	end

	local function create(node)
		local props = node.props or {}
		local bufnr, owned
		if node.subwin == "container" or node.subwin == "popup" then
			-- the container's (or popup's) buffer is the host's (a flush
			-- target, already painted by the time sync runs); destroy retires
			-- it via drop_target
			bufnr, owned = host.targets[node.fiber].bufnr, false
		elseif node.subwin == "raw_buffer" and props.bufnr then
			bufnr, owned = props.bufnr, false
		else
			bufnr, owned = vim.api.nvim_create_buf(false, true), true
			if node.subwin == "text_input" and props.value and props.value ~= "" then
				-- seeded once — the buffer is the source of truth after
				vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, vim.split(props.value, "\n", { plain = true }))
			end
		end
		local winid = vim.api.nvim_open_win(bufnr, false, {
			-- anchored like reposition (pane when the mount has one, editor
			-- otherwise; never relative="win" to the root, see the anchoring
			-- note there); born hidden at a placeholder cell, reposition
			-- assigns the real geometry
			relative = anchor_winid and "win" or "editor",
			win = anchor_winid,
			row = 0,
			col = 0,
			width = math.max(node.content.w, 1),
			height = math.max(node.content.h, 1),
			style = "minimal",
			-- one above this level's root (the mount's, or a container's);
			-- popups take a reserved band far above it, so an overlay tops any
			-- nesting depth (levels only ever stack +1 each)
			zindex = node.subwin == "popup" and zindex + 100 or zindex,
			-- a popup is display-only: never focusable, the anchoring widget
			-- keeps the cursor and drives it through state
			focusable = node.subwin ~= "popup",
			hide = true, -- reposition below decides visibility
		})
		-- The float no longer carries its parent in the window config (editor
		-- anchoring), so record the association explicitly — the discriminator
		-- tests (and any tooling) use to find a surface's subwindow floats.
		vim.w[winid].fibrous_anchor = root_winid
		-- Under a buffer mount the host window paints on Normal, but a float
		-- defaults its background to NormalFloat — so without this every
		-- container/input/popup island would stand out against the host. Add a
		-- NormalFloat->group (Normal) remap so the surface reads as one
		-- background; floating mounts pass nil and keep the NormalFloat overlay
		-- look. APPEND, never replace: style="minimal" already set a winhighlight
		-- (EndOfBuffer hidden) that must survive, and NormalFloat is a distinct
		-- key so the two never conflict.
		if float_normal then
			local cur = vim.wo[winid].winhighlight
			local remap = "NormalFloat:" .. float_normal
			-- Keep the override local to this buffer so new popups use NormalFloat.
			vim.wo[winid][0].winhighlight = cur ~= "" and (cur .. "," .. remap) or remap
		end
		-- text_input never wraps (rect math); raw_buffer is the native-wrapping
		-- escape hatch and wraps unless told not to.
		vim.wo[winid].wrap = node.subwin == "raw_buffer" and props.wrap ~= false
		-- Pin the scroll margins to 0 (window-local, overriding the user's global
		-- 'scrolloff'/'sidescrolloff'): a container's cursor is nudged to follow
		-- the parent's pointer during unfocused hover (hover_at), and a nonzero
		-- margin would drag the view to keep space around that cursor — scrolling
		-- the content out from under the reader. translate already lands the
		-- cursor on a visible line; this keeps the land from moving the view.
		vim.wo[winid].scrolloff = 0
		vim.wo[winid].sidescrolloff = 0

		-- Opt-in scroll locking. By default a container float scrolls both ways
		-- like any window; a container may pin EITHER axis independently
		-- (props.scroll_x / props.scroll_y = false) when its content isn't meant to
		-- move on that axis. E.g. a transcript is vertical-only (scroll_x = false):
		-- content is laid out and clipped to the viewport width, so a stray
		-- horizontal scroll — the visible trigger is visual mode reaching a padded
		-- line's trailing newline, one cell past the right edge — snaps back to
		-- leftcol 0 instead of drifting the content sideways.
		if node.subwin == "container" and (props.scroll_x == false or props.scroll_y == false) then
			local pin_pending = false
			vim.api.nvim_create_autocmd("WinScrolled", {
				group = group,
				pattern = tostring(winid),
				callback = function()
					if pin_pending then
						return
					end
					pin_pending = true
					-- deferred, like the root's pin_view: an inline winrestview is
					-- invisible to nvim's scroll checkpoint and would stick the next scroll
					vim.schedule(function()
						pin_pending = false
						if not vim.api.nvim_win_is_valid(winid) then
							return
						end
						vim.api.nvim_win_call(winid, function()
							local v = vim.fn.winsaveview()
							local fix = {}
							if props.scroll_x == false and (v.leftcol or 0) ~= 0 then
								fix.leftcol = 0
							end
							if props.scroll_y == false and v.topline ~= 1 then
								fix.topline = 1
							end
							if next(fix) then
								vim.fn.winrestview(fix)
							end
						end)
					end)
				end,
			})
		end

		local entry = { bufnr = bufnr, winid = winid, node = node, owned = owned, maps = {} }
		if node.subwin == "popup" then
			-- Display-only: no motions, no click-to-insert, no focus wiring, no
			-- mirror — reposition_popup is the entry's whole lifecycle.
			return entry
		end
		if node.subwin ~= "container" then
			entry.unregister_widget_key = require("fibrous.inline.widget_mode").register_window(winid, bufnr)
		end
		map_motions(entry)
		-- The native half of click-to-insert: a click on a VISIBLE float never
		-- reaches the root's <LeftRelease> map — core focuses the float on the
		-- press and delivers the release to its buffer. Normal-mode only, so a
		-- drag-selection's release (visual mode by then) never fires it.
		entry.map("n", "<LeftRelease>", function()
			if vim.api.nvim_get_current_win() == entry.winid and click_insert(entry) then
				-- coladd > 0 = the click landed past the end of the line: append
				vim.cmd(vim.fn.getmousepos().coladd > 0 and "startinsert!" or "startinsert")
			end
		end)
		wire_focus(entry)
		wire_mirror(entry)
		if node.subwin == "text_input" then
			wire_input(entry)
			-- Creation-time escape hatch: hand the app the input's buffer so it
			-- can wire buffer-local options/maps (completefunc, steer keymaps…).
			-- Once — the buffer persists across re-renders; only a remount refires.
			if props.on_create then
				props.on_create(bufnr)
			end
		elseif node.subwin == "container" then
			-- The container's own subwindows (inputs, deeper containers) get a
			-- manager + interaction layer of their own, anchored to THIS float —
			-- exactly the wiring the mount does for the root, one level down.
			-- sync() descends into them with the child target's damage.
			entry.child_target = host.targets[node.fiber]
			entry.child_manager = M.attach(host, winid, {
				target = entry.child_target,
				mouse = opts.mouse,
				zindex = zindex + 1,
				keys = opts.keys,
				host_winid = host_winid,
				app_winid = app_winid,
				anchor_winid = anchor_winid,
				float_normal = float_normal,
				-- the container's own anchor-relative offset, as last applied by
				-- THIS manager's reposition: never a win_get_position read
				get_origin = function()
					return entry.applied_origin or { 0, 0 }
				end,
			})
			entry.child_interact = interact.attach(
				host,
				winid,
				opts.mouse,
				entry.child_manager,
				entry.child_target,
				opts.keys,
				props.anchor
			)
			-- Creation-time escape hatch, like text_input's — the container also
			-- hands over its float, the app's handle for window work
			-- (buffer-local keymaps, follow-scroll, focusing).
			if props.on_create then
				props.on_create(bufnr, winid)
			end
		end
		return entry
	end

	local function destroy(entry)
		if entry.unregister_widget_key then entry.unregister_widget_key() end
		entry.dead = true -- detaches the on_lines watcher on its next callback
		-- Innermost first: a container's own widgets die before it does. Their
		-- destroys run their own focus-strand exits, which land in THIS entry's
		-- window — so the strand guard below still sees the focus and walks it
		-- the rest of the way out.
		if entry.child_manager then
			entry.child_interact.teardown()
			entry.child_manager.teardown()
		end
		-- Never strand the user's focus: a widget can be unmounted out from under
		-- its own cursor (the TODO pattern — a submit handler inserts a sibling
		-- before the input and the positional reconciler recreates it). Closing
		-- the current window would drop focus into an arbitrary previous window
		-- with the MODE intact — insert mode "in the air" over the unmodifiable
		-- root. Leave insert deliberately and step out to where the widget was.
		if vim.api.nvim_win_is_valid(entry.winid) and vim.api.nvim_get_current_win() == entry.winid then
			if vim.api.nvim_get_mode().mode:find("i") then
				vim.cmd("stopinsert")
			end
			local c = entry.node.content
			exit_to(c.y, c.x)
			if vim.api.nvim_get_current_win() == entry.winid and vim.api.nvim_win_is_valid(root_winid) then
				vim.api.nvim_set_current_win(root_winid) -- exit_to found no cell there
			end
		end
		-- The buffer no longer gets a wholesale repaint: take our mirror text off
		-- the canvas ourselves, or it lingers wherever the next flush's damage
		-- doesn't reach.
		if entry.mirrored then
			restore_box(entry.mirrored)
		end
		if entry.ns and vim.api.nvim_buf_is_valid(target.bufnr) then
			pcall(vim.api.nvim_buf_clear_namespace, target.bufnr, entry.ns, 0, -1)
		end
		if vim.api.nvim_win_is_valid(entry.winid) then
			pcall(vim.api.nvim_win_close, entry.winid, true)
		end
		if entry.node.subwin == "container" or entry.node.subwin == "popup" then
			-- the buffer is the host's flush target: retire both together
			host.drop_target(entry.node.fiber)
			return
		end
		if not vim.api.nvim_buf_is_valid(entry.bufnr) then
			return
		end
		if entry.owned then
			pcall(vim.api.nvim_buf_delete, entry.bufnr, { force = true })
		else
			-- unowned (caller's raw_buffer): leave the buffer alive, take only our
			-- keymaps and autocmds off it
			for _, m in ipairs(entry.maps) do
				pcall(vim.keymap.del, m[1], m[2], { buffer = entry.bufnr })
			end
			pcall(vim.api.nvim_clear_autocmds, { group = group, buffer = entry.bufnr })
		end
	end

	-- Hold the guicursor shim exactly while a render="always" widget is live:
	-- only then can the root cursor glide UNDER a shown float (the obscured-
	-- cursor underscore); render="focus" floats are hidden when unfocused.
	local shim_held = false
	local function update_shim()
		local wants = false
		for _, entry in pairs(floats) do
			if policy(entry) == "always" then
				wants = true
				break
			end
		end
		if wants and not shim_held then
			cursorshim.acquire()
			shim_held = true
		elseif not wants and shim_held then
			cursorshim.release()
			shim_held = false
		end
	end

	-- Does this flush's damage reach `node`'s content box?
	--   nil    = unknown (a caller without damage info): assume everything
	--   false  = nothing changed under the floats (pure scroll, no-op flush)
	--   table  = the spliced row range; bot < top is a pure deletion (no new
	--            rows written — shifted widgets re-extract via their memo key)
	local function hit(damage, node)
		if damage == nil then
			return true
		end
		if damage == false or damage.bot < damage.top then
			return false
		end
		local c = node.content
		return c.y <= damage.bot and c.y + c.h - 1 >= damage.top
	end

	-- Reconcile floats against the host's last flush: destroy floats whose leaf
	-- is gone, create for new subwindow leaves, reposition everything. Destroys
	-- run FIRST — a destroyed widget restores the canvas under its old box,
	-- which must not land on top of a surviving widget's freshly written
	-- mirror. `damage` is the flush's spliced row range (see `hit`).
	local function sync(damage)
		local seen = {}
		for _, node in ipairs(target.subwins or {}) do
			local inst = node.fiber and node.fiber.instance
			if inst then
				seen[inst] = true
			end
		end
		for inst, entry in pairs(floats) do
			if not seen[inst] then
				destroy(entry)
				floats[inst] = nil
			end
		end
		-- Restore the canvas under every MOVED entry's old box BEFORE any
		-- entry paints its new mirror — for the same reason destroys run
		-- first. Interleaved per-entry (restore-then-paint inside each
		-- reposition), a downward shift clobbers: entry N's old box overlaps
		-- entry N-1's NEW box, so N's restore lands on the mirror N-1 painted
		-- moments earlier in this same sync. Clearing `mirrored` here also
		-- tells reposition's own restore there is nothing left to sweep.
		for _, node in ipairs(target.subwins or {}) do
			local inst = node.fiber and node.fiber.instance
			local entry = inst and floats[inst]
			local mb = entry and entry.mirrored
			local c = node.content
			if mb and c and (mb.x ~= c.x or mb.y ~= c.y or mb.w ~= c.w or mb.h ~= c.h) then
				restore_box(mb)
				entry.mirrored = nil
			end
		end
		for _, node in ipairs(target.subwins or {}) do
			local inst = node.fiber and node.fiber.instance
			if inst then
				local entry = floats[inst]
				if not entry then
					entry = create(node)
					floats[inst] = entry
				end
				entry.node = node
				reposition(entry, hit(damage, node))
				if entry.child_manager then
					-- descend with the child target's OWN damage (accumulated on
					-- the host — this level's splice says nothing about it); a
					-- pure scroll here still repositions the child floats, whose
					-- visible slices moved with the container's
					local child_damage = host.take_damage(node.fiber)
					entry.child_manager.sync(child_damage)
					-- Put the cursor back on its anchored entry after the container's
					-- own buffer was re-spliced (resize rewrap / mid-list insert).
					entry.child_interact.reanchor(child_damage)
					-- Re-evaluate the child's hover only when its buffer actually
					-- changed (false = nothing did). Otherwise a flush from an animation
					-- ELSEWHERE would clear the child's hover every frame just for the
					-- parent's pointer to re-drive it — a redraw per frame (the ssh+tmux
					-- flurry when hovering a tool call in an unfocused transcript).
					if child_damage ~= false then
						entry.child_interact.update()
					end
				end
			end
		end
		update_shim()
	end

	-- Live scroll resync. Deliberately synchronous and uncoalesced — WinScrolled
	-- already fires at most once per redraw, and any deferral widens the swim.
	vim.api.nvim_create_autocmd("WinScrolled", {
		group = group,
		pattern = tostring(root_winid),
		callback = function()
			sync(false) -- pure scroll: the canvas under the floats is intact
		end,
	})

	-- A user :q on a subwindow float kills the whole app, exactly like :q on
	-- the root — a lone widget window closing has no sensible half-open state.
	-- Closing the ROOT float cascades into the mount target's teardown; our own
	-- destroys set entry.dead before closing, so they don't rebound here.
	--
	-- One more case must NOT rebound: a widget being UNMOUNTED whose component
	-- deletes its (unowned) buffer in an effect cleanup. Deleting a displayed
	-- buffer makes nvim auto-close the float BEFORE sync's destroy marks it dead
	-- — a spurious WinClosed that would otherwise take the whole app down (the
	-- fibrous-docs playground crash). Buffer validity can't tell the two apart:
	-- the WinClosed fires mid-deletion, while the buffer still reads valid. So
	-- DEFER the decision — by the time the scheduled check runs, an unmount has
	-- driven a re-render + sync that reaps the entry (floats[inst] cleared,
	-- entry.dead set); a genuine :q triggers no re-render, so the entry is still
	-- live. Only then is it a real user close.
	vim.api.nvim_create_autocmd("WinClosed", {
		group = group,
		callback = function(ev)
			local closed = tonumber(ev.match)
			for inst, entry in pairs(floats) do
				if entry.winid == closed and not entry.dead then
					-- deferred: windows can't be closed from inside WinClosed, and
					-- the defer is also what lets a pending unmount's sync reap the
					-- entry first (see above).
					vim.schedule(function()
						if floats[inst] == entry and not entry.dead and vim.api.nvim_win_is_valid(root_winid) then
							pcall(vim.api.nvim_win_close, root_winid, true)
						end
					end)
					return
				end
			end
		end,
	})

	-- Explicit focus entry (no traversal capture): focus the float whose RECT
	-- (border box — entering from a border cell clamps into the content)
	-- contains root-buffer cell (row, x). Returns true when a subwindow took
	-- the focus. interact.lua drives this from <CR>, clicks, and insert keys;
	-- keymaps fire autocmds normally, so WinEnter applies _focus with no
	-- `nested` gymnastics.
	local function enter_at(row, x, insert)
		for _, entry in pairs(floats) do
			local r = clip.visible(entry.node, entry.node.rect or entry.node.content)
			if row >= r.y and row < r.y + r.h and x >= r.x and x < r.x + r.w then
				return enter(entry, row, x, insert)
			end
		end
		return false
	end

	-- Is `entry` a TEXT-EDIT buffer — one an operator (dd/cw/x…) should focus and
	-- act on? A text_input always is; a raw_buffer only when it is modifiable;
	-- a container never is (its buffer is the host canvas, not editable text).
	local function is_editable(entry)
		local sub = entry.node.subwin
		if sub == "text_input" then
			return true
		end
		if sub == "raw_buffer" then
			return vim.api.nvim_buf_is_valid(entry.bufnr) and vim.bo[entry.bufnr].modifiable
		end
		return false
	end

	-- enter_at, but ONLY for an editable subwindow: an operator over one focuses
	-- it (so the replayed key finishes the edit in the float); over a container
	-- or non-editable float it does nothing, leaving the key native on the root
	-- (requests.md: dd/cb/ce over an unfocused text-edit buffer focuses + edits).
	local function enter_editable_at(row, x)
		for _, entry in pairs(floats) do
			local r = clip.visible(entry.node, entry.node.rect or entry.node.content)
			if row >= r.y and row < r.y + r.h and x >= r.x and x < r.x + r.w then
				if is_editable(entry) then
					return enter(entry, row, x, false)
				end
				return false
			end
		end
		return false
	end

	-- Like enter_at, but also RUNS the entered subwindow's own interaction once
	-- it has focus — so <CR>/click over a button inside a container presses it
	-- in a single keystroke instead of "one to enter, one to press". Only a
	-- container has an interaction layer to delegate to; a text_input/raw_buffer
	-- is just focused (its enter IS the whole action). Recurses through nesting:
	-- the container's activate calls its OWN activate_at, so a button any number
	-- of containers deep is one <CR>. Over the float's blank padding (past its
	-- content) we still focus it but DON'T press — the cursor there clamps onto
	-- the last line, which must not be activated from the dead space below it.
	local function activate_at(row, x, via_click, widget_key)
		for _, entry in pairs(floats) do
			local r = clip.visible(entry.node, entry.node.rect or entry.node.content)
			if row >= r.y and row < r.y + r.h and x >= r.x and x < r.x + r.w then
				local _, _, content = translate(entry, row, x)
				local ok = enter(entry, row, x, via_click)
				-- Widget Return stops at an opaque container when it crosses the boundary.
				if ok and content and entry.child_interact and not (widget_key and entry.node.props.widget_mode_opaque) then
					entry.child_interact.activate(true, via_click, widget_key)
				end
				return ok
			end
		end
		return false
	end

	-- The container currently showing parent-driven hover (its cursor nudged to
	-- follow the parent's pointer), so it can be cleared when the pointer leaves.
	---@type table|nil
	local hovered_hover_entry

	-- Drop any parent-driven hover: tell the tracked container's own interaction
	-- layer to clear (which recurses into its nested containers).
	local function clear_hover()
		if hovered_hover_entry and not hovered_hover_entry.dead and hovered_hover_entry.child_interact then
			hovered_hover_entry.child_interact.clear_hover()
		end
		hovered_hover_entry = nil
	end

	-- Parent-driven hover across the boundary: the parent's cursor is over the
	-- container at (row, x) but focus stays on the parent, so the container's own
	-- (unfocused) cursor never tracks it. We DRIVE the translated cell into the
	-- container's interaction layer as data (update_at) — never by writing the
	-- float's real cursor, which invalidates the float and repaints it whole on
	-- every keystroke over the mirror and every flush under a parked pointer (the
	-- requests.md full-redraw bug); it also leaves the real cursor to the app's
	-- follow-to-bottom, which owns it while unfocused. Only containers carry an
	-- interaction layer; a bare text_input/raw_buffer has no roles to hover.
	-- Recurses: the driven update() propagates into deeper containers.
	---@param row integer  parent-buffer row (0-indexed)
	---@param x integer  parent-buffer display cell (0-indexed)
	local function hover_at(row, x)
		---@type table|nil
		local target
		local lnum, cell
		for _, entry in pairs(floats) do
			if entry.child_interact and vim.api.nvim_win_is_valid(entry.winid) then
				local r = clip.visible(entry.node, entry.node.rect or entry.node.content)
				if row >= r.y and row < r.y + r.h and x >= r.x and x < r.x + r.w then
					if entry.node.props.widget_mode_opaque and vim.w.fibrous_widget_mode then break end
					-- over the float's blank padding (past its content) counts as
					-- "no target": don't hover the last line the cursor clamps to.
					local l, cl, content = translate(entry, row, x)
					if content then
						target, lnum, cell = entry, l, cl
					end
					break
				end
			end
		end
		if hovered_hover_entry and hovered_hover_entry ~= target then
			clear_hover()
		end
		if target then
			target.child_interact.update_at(lnum - 1, cell)
			hovered_hover_entry = target
			return target.child_interact
		end
	end

	-- Project a container's controls onto the root cursor's surface, including
	-- nested containers. Container buffers are unwrapped, so this is the inverse
	-- of translate() on their visible content rectangle.
	local function visit_subwindow(node, visit)
		local entry = node.fiber and floats[node.fiber.instance]
		if not entry or entry.dead or node.subwin == "popup" or not vim.api.nvim_win_is_valid(entry.winid) then return end
		local own_target = node.props.widget_mode_target
		local show_children = entry.child_target and not node.props.widget_mode_opaque
		if own_target == true or (not show_children and own_target ~= false) then
			visit(node, clip.visible(node), nil, node.content)
		end
		if not show_children then return end
		local c = node.content
		local dx = c.x - (entry.leftcol or 0)
		local dy = c.y - ((entry.base or 1) - 1)
		if not vim.api.nvim_win_get_config(entry.winid).hide then
			local info = vim.fn.getwininfo(entry.winid)[1]
			dy = c.y + (entry.clip or 0) - (info.topline - 1)
		end
		local bounds = clip.visible(node, c)
		local function project(box)
			return clip.intersect({ x = box.x + dx, y = box.y + dy, w = box.w, h = box.h }, bounds)
		end
		local found = false
		targets.visit_boxes(entry.child_target.tree, function(child, box, run, content)
			local mapped = project(box)
			if mapped.w > 0 and mapped.h > 0 then
				found = true
				visit(child, mapped, run, content and project(content))
			end
		end, entry.child_manager and entry.child_manager.visit_subwindow, true)
		if not found and own_target == nil then visit(node, clip.visible(node), nil, node.content) end
	end

	-- ── Interactive target geometry (fibrous.targets / flash) ───────────────────
	-- A resolver mapping a child-buffer content box to the PARENT MIRROR cell it
	-- currently shows through (root_winid / target.bufnr), for an unfocused
	-- container standing in as a mirror. Inverts entry.mirror_map (box row i shows
	-- child line `lnum` from cell `cell0`); nil when that child line isn't in the
	-- mirror right now (scrolled out) or the box row is off-screen in the parent.
	local function mirror_resolver(entry)
		local c = entry.node.content
		local map = entry.mirror_map or {}
		local top, bot = targets.visible_range(root_winid)
		return function(box)
			local child_line = box.y + 1 -- 1-based child buffer line
			for i, m in ipairs(map) do
				if m.lnum == child_line and box.x >= m.cell0 and box.x < m.cell0 + c.w then
					local prow = c.y + (i - 1) -- parent row, 0-based
					if top and (prow + 1 < top or prow + 1 > bot) then
						return nil -- the mirror row is scrolled off-screen in the parent
					end
					local mapped = clip.visible(entry.node, { x = c.x + box.x - m.cell0, y = prow,
						w = math.min(box.w, m.cell0 + c.w - box.x), h = 1 })
					if mapped.w <= 0 or mapped.h <= 0 then return nil end
					local pline = targets.line_at(target.bufnr, prow)
					local ecell = mapped.x + mapped.w
					return {
						winid = root_winid,
						pos = { prow + 1, width.cell_to_byte(pline, mapped.x) },
						end_pos = { prow + 1, width.cell_to_byte(pline, ecell) },
					}
				end
			end
			return nil
		end
	end

	-- Every interactive element under this manager, resolved to the window that
	-- currently DISPLAYS it: role widgets inside a SHOWN container float (native
	-- float coords) or an unfocused one (parent mirror cells), an editable
	-- widget's own float/mirror, and recursively any nested container. Off-screen
	-- elements drop out (the resolvers viewport-filter).
	local function collect_targets()
		local out = {}
		for _, entry in pairs(floats) do
			if not entry.dead and vim.api.nvim_win_is_valid(entry.winid) then
				local shown = not vim.api.nvim_win_get_config(entry.winid).hide
				if entry.node.subwin == "container" and entry.child_target then
					-- A container is a LIVE float (forced render="always"): its role
					-- elements are read from the float in its own window coords. When
					-- hidden it is fully occluded (scrolled off) — nothing to show.
					if shown then
						vim.list_extend(out, targets.extract(entry.child_target, entry.winid))
						if entry.child_manager then
							vim.list_extend(out, entry.child_manager.collect_targets())
						end
					end
				else
					-- text_input / raw_buffer: the widget itself is one target
					local kind = entry.node.subwin
					local geo
					if shown then
						local info = vim.fn.getwininfo(entry.winid)[1]
						local ln = info and info.topline or 1
						local line = vim.api.nvim_buf_get_lines(entry.bufnr, ln - 1, ln, false)[1] or ""
						geo = { winid = entry.winid, pos = { ln, 0 }, end_pos = { ln, #line } }
					else
						local c = entry.node.content
						geo = mirror_resolver(entry)({ x = 0, y = 0, w = c.w, h = 1 })
					end
					if geo then
						out[#out + 1] =
							{ winid = geo.winid, pos = geo.pos, end_pos = geo.end_pos, kind = kind, role = nil }
					end
				end
			end
		end
		return out
	end

	return {
		sync = sync,
		enter_at = enter_at,
		enter_editable_at = enter_editable_at,
		activate_at = activate_at,
		hover_at = hover_at,
		clear_hover = clear_hover,
		collect_targets = collect_targets,
		visit_subwindow = visit_subwindow,
		teardown = function()
			hovered_hover_entry = nil
			for _, entry in pairs(floats) do
				destroy(entry) -- before the augroup goes: destroy clears per-buffer autocmds through it
			end
			floats = {}
			update_shim() -- no floats left: releases the guicursor hold if we had it
			pcall(vim.api.nvim_del_augroup_by_id, group)
		end,
	}
end

return M
