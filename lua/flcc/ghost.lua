-- Inline ghost text from FLCC while typing in insert mode; <Tab> accepts through blink's ai_accept chain,
-- <M-w> accepts a word, <M-]>/<M-[> switch between candidates.
local M = {}

local ns = vim.api.nvim_create_namespace("flcc_ghost")
-- only merges the events of one keystroke; the server drops requests that newer typing supersedes
local DEBOUNCE_MS = 15
-- enough for the server's ~1.4k-token window plus room for its cut to stay stable while typing
local MAX_PREFIX, MAX_SUFFIX = 16000, 4000
-- on bench/real this hides half the wrong suggestions (55% -> 28% of cases) for 2 points of saved typing
local MIN_SCORE = 0.2

local timer = assert(vim.uv.new_timer())
-- the suggestion on screen, at row/col; alts[i] is the one drawn, each with `text` still to insert and `overlap`
-- bytes of the line it covers. `origin` is the line up to where it was asked for, and `cands` what may follow that
local shown = nil
-- number of the newest request; `waiting` until it is answered, `pending` if another is due after it
local seq, waiting, pending = 0, false, false
local CLIENT = "nvim-" .. vim.fn.getpid()
-- suggestions typed away from, newest first: fixing a typo brings them back without asking again
local parked = {}
local MAX_PARKED = 5

local function current()
	return shown.alts[shown.i]
end

local filetypes = require("flcc.filetypes")

-- checks the filetype before touching flcc, so other buffers never load it or start the server
local function enabled(buf)
	if vim.g.flcc_ghost == false or vim.b[buf].flcc_ghost == false then
		return false
	end
	local bo = vim.bo[buf]
	local language = filetypes[bo.filetype]
	return language ~= nil and bo.buftype == "" and bo.modifiable and require("flcc").has_language(language)
end

function M.clear()
	if shown and vim.api.nvim_buf_is_valid(shown.buf) then
		vim.api.nvim_buf_clear_namespace(shown.buf, ns, 0, -1)
	end
	shown = nil
end

local function draw()
	vim.api.nvim_buf_clear_namespace(shown.buf, ns, 0, -1)
	-- inline virtual text renders a literal tab as one cell, so expand it
	local text = current().text:gsub("\t", (" "):rep(vim.bo[shown.buf].tabstop))
	vim.api.nvim_buf_set_extmark(shown.buf, ns, shown.row, shown.col, {
		virt_text = { { text, "FlccGhost" } },
		virt_text_pos = "inline",
	})
end

local function cursor()
	local buf = vim.api.nvim_get_current_buf()
	local pos = vim.api.nvim_win_get_cursor(0)
	return buf, pos[1] - 1, pos[2]
end

local CLOSERS = "^[%s%)%]}>\"'`;,]*$"

-- true if text closes a bracket it didn't open, i.e. one already left of the cursor
local function closes_outer(text)
	local depth = 0
	for ch in text:gmatch("[%(%[{%)%]}]") do
		depth = depth + (ch:match("[%(%[{]") and 1 or -1)
		if depth < 0 then
			return true
		end
	end
	return false
end

-- the model writes the whole rest of the line, so it must end in the text already after the cursor;
-- returns the part to insert and how much existing text it covers, or nil if it would break the line
local function fit_to_line(text, rest)
	local tail = rest:gsub("%s+$", "")
	if tail == "" then
		return text, 0
	end
	-- last occurrence followed only by closers/`;` the line lacks, which are dropped
	local at
	local from = 1
	while true do
		local s, e = text:find(tail, from, true)
		if not s then
			break
		end
		if text:sub(e + 1):match(CLOSERS) then
			at = s
		end
		from = s + 1
	end
	if at then
		return text:sub(1, at - 1), #tail
	end
	if tail:match(CLOSERS) and not closes_outer(text) then
		return text, 0
	end
end

-- recomputes what is left of a suggestion for the line as it is now; false if it no longer fits
local function refit(s, line, col)
	local typed = line:sub(1, col)
	if typed:sub(1, #s.origin) ~= s.origin then
		return false
	end
	local extra, rest = typed:sub(#s.origin + 1), line:sub(col + 1)
	local alts, seen = {}, {}
	local drawn = s.alts and s.alts[s.i].cand
	for _, cand in ipairs(s.cands) do
		if cand:sub(1, #extra) == extra then
			-- auto-pairs may have added closers after the cursor
			local text, overlap = fit_to_line(cand:sub(#extra + 1), rest)
			if text and text:match("%S") and not seen[text] then
				seen[text] = true
				-- the drawn one first, so the ghost doesn't jump while it still fits
				table.insert(alts, cand == drawn and 1 or #alts + 1, { cand = cand, text = text, overlap = overlap })
			end
		end
	end
	if #alts == 0 then
		return false
	end
	s.alts, s.i, s.col = alts, 1, col
	return true
end

-- lines read around the cursor; MAX_PREFIX/MAX_SUFFIX trim further, this only bounds the copy on huge buffers
local LINES_BEFORE, LINES_AFTER = 1500, 400

local function context(buf, row, col)
	local first = math.max(0, row - LINES_BEFORE)
	local lines = vim.api.nvim_buf_get_lines(buf, first, row + 1 + LINES_AFTER, false)
	local at = row - first + 1
	local line = lines[at] or ""
	local before = table.concat(lines, "\n", 1, at - 1)
	local prefix = (at > 1 and before .. "\n" or "") .. line:sub(1, col)
	local after = table.concat(lines, "\n", at + 1)
	-- like JetBrains, the suffix starts at the end of the line; the server drops its leading newline token
	local suffix = at < #lines and "\n" .. after or ""
	if #prefix > MAX_PREFIX then
		-- start on a line boundary so the first line isn't a fragment
		local cut = #prefix - MAX_PREFIX
		prefix = prefix:sub((prefix:find("\n", cut, true) or cut) + 1)
	end
	return prefix, suffix:sub(1, MAX_SUFFIX), line
end

local function request()
	pending = false
	if vim.fn.mode() ~= "i" then
		return
	end
	local buf, row, col = cursor()
	if not enabled(buf) then
		return
	end
	local flcc = require("flcc")
	-- a running server drops the older request for the new one; one still starting would queue them all
	if waiting and not flcc.ready() then
		pending = true
		return
	end
	local language = flcc.language_for_filetype(vim.bo[buf].filetype)
	local prefix, suffix, line = context(buf, row, col)
	local tick = vim.b[buf].changedtick
	seq, waiting = seq + 1, true
	local id = seq
	local opts = { filename = vim.api.nvim_buf_get_name(buf), client = CLIENT }
	flcc.complete(language, prefix, suffix, opts, function(res)
		if id ~= seq then
			return
		end
		waiting = false
		if pending then
			-- typed on while the server was starting, so this answer is already stale
			M.schedule()
			return
		end
		-- the answer is only good for exactly the text and position it was asked about
		local b, r, c = cursor()
		if vim.fn.mode() ~= "i" or b ~= buf or r ~= row or c ~= col or vim.b[buf].changedtick ~= tick then
			return
		end
		-- the editor already indented this line; the model's guess at more indent would stack on top
		local indented = line:sub(1, col):match("^%s+$") ~= nil
		local cutoff = tonumber(vim.g.flcc_min_score) or flcc.model_config(language).min_score or MIN_SCORE
		local cands = {}
		for k, cand in ipairs(res and res.candidates or {}) do
			local score = res.scores and res.scores[k]
			if not score or score >= cutoff then
				cands[#cands + 1] = indented and cand:gsub("^%s+", "") or cand
			end
		end
		local new = { buf = buf, row = row, origin = line:sub(1, col), cands = cands }
		if refit(new, line, col) then
			M.clear()
			shown = new
			draw()
			return
		end
		-- a suggestion already typed partway through still fits here; an empty answer shouldn't erase it
		if not (shown and shown.buf == buf and shown.row == row and shown.col == col) then
			M.clear()
		end
	end)
end

-- also outdates a request still running, whose answer would replace the ghost
local function drop_requests()
	timer:stop()
	seq, waiting, pending = seq + 1, false, false
end

function M.schedule()
	timer:stop()
	timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(request))
end

-- typing what the ghost shows advances it, and deleting back to where one fits restores it
local function on_change()
	local buf, row, col = cursor()
	local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
	local function fits(s)
		return s.buf == buf and s.row == row and refit(s, line, col)
	end
	if shown then
		local text, at = current().text, shown.col
		if fits(shown) then
			if col ~= at or current().text ~= text then
				draw()
			end
			-- the model would most likely repeat itself; a new answer would only make the ghost jump
			drop_requests()
			return
		end
		table.insert(parked, 1, shown)
		parked[MAX_PARKED + 1] = nil
		M.clear()
	end
	for k, s in ipairs(parked) do
		if fits(s) then
			shown = table.remove(parked, k)
			draw()
			drop_requests()
			return
		end
	end
	M.schedule()
end

function M.visible()
	if not shown then
		return false
	end
	local buf, row, col = cursor()
	return buf == shown.buf and row == shown.row and col == shown.col
end

local function insert(s, a, piece)
	-- separate undo step, so u removes just the accepted text
	vim.cmd("let &g:undolevels = &g:undolevels")
	vim.api.nvim_buf_set_text(s.buf, s.row, s.col, s.row, s.col, { piece })
	-- the whole suggestion lands after the closers it already covered
	local land = s.col + #piece + (piece == a.text and a.overlap or 0)
	vim.api.nvim_win_set_cursor(0, { s.row + 1, land })
end

-- runs inside blink's expr mapping, where the buffer can't be edited, so the insert is scheduled
function M.accept()
	if not M.visible() then
		return false
	end
	local s, a = shown, current()
	M.clear()
	vim.schedule(function()
		if vim.api.nvim_buf_is_valid(s.buf) and vim.api.nvim_get_current_buf() == s.buf then
			insert(s, a, a.text)
		end
	end)
	return true
end

-- the next word (or run of symbols) with its leading space; the ghost keeps the rest, advanced by on_change
function M.accept_word()
	if not M.visible() then
		return false
	end
	local a = current()
	local piece = a.text:match("^%s*[%w_]+") or a.text:match("^%s*[^%w_%s]+") or a.text
	local s = shown
	if piece == a.text then
		M.clear()
	end
	insert(s, a, piece)
	return true
end

function M.cycle(step)
	if not M.visible() or #shown.alts < 2 then
		return false
	end
	shown.i = (shown.i - 1 + step) % #shown.alts + 1
	draw()
	return true
end

function M.setup()
	vim.api.nvim_set_hl(0, "FlccGhost", { link = "Comment", default = true })
	local group = vim.api.nvim_create_augroup("flcc_ghost", { clear = true })
	vim.api.nvim_create_autocmd("ColorScheme", {
		group = group,
		callback = function()
			vim.api.nvim_set_hl(0, "FlccGhost", { link = "Comment", default = true })
		end,
	})
	vim.api.nvim_create_autocmd({ "InsertEnter", "TextChangedI", "CursorMovedI" }, {
		group = group,
		callback = function(ev)
			if enabled(ev.buf) then
				on_change()
			end
		end,
	})
	vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, {
		group = group,
		callback = function()
			timer:stop()
			pending = false
			parked = {}
			M.clear()
		end,
	})

	-- Alt-l and Alt-h/j/k are AeroSpace's; with nothing shown these do nothing rather than act as <Esc>+key
	vim.keymap.set("i", "<M-w>", M.accept_word, { desc = "FLCC accept word" })
	vim.keymap.set("i", "<M-]>", function()
		M.cycle(1)
	end, { desc = "FLCC next suggestion" })
	vim.keymap.set("i", "<M-[>", function()
		M.cycle(-1)
	end, { desc = "FLCC previous suggestion" })

	-- blink's <Tab> chain calls this by name (lua/plugins/blink.lua)
	if rawget(_G, "LazyVim") then
		LazyVim.cmp.actions.flcc_accept = M.accept
	end
end

return M
