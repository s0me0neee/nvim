-- :FlccStatus floating panel: server state, models, recent requests and events; refreshes while open.
local M = {}

local ns = vim.api.nvim_create_namespace("flcc_status")
local WIDTH = 92
local win, timer

local state_hl = {
	ready = "DiagnosticOk",
	building = "DiagnosticWarn",
	starting = "DiagnosticWarn",
	error = "DiagnosticError",
	stopped = "Comment",
}

local function clock(t)
	return os.date("%H:%M:%S", t)
end

local function duration(seconds)
	if seconds < 60 then
		return seconds .. "s"
	elseif seconds < 3600 then
		return ("%dm%02ds"):format(math.floor(seconds / 60), seconds % 60)
	end
	return ("%dh%02dm"):format(math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

local function ms(v)
	return v and ("%d ms"):format(math.floor(v + 0.5)) or "-"
end

-- pads or truncates to n display cells, always leaving the last one blank as a column gap
local function fit(s, n)
	s = tostring(s or ""):gsub("\n", "⏎")
	if vim.fn.strdisplaywidth(s) > n - 1 then
		s = vim.fn.strcharpart(s, 0, n - 2) .. "…"
	end
	return s .. (" "):rep(n - vim.fn.strdisplaywidth(s))
end

local function home(path)
	return path and vim.fn.fnamemodify(path, ":~") or "-"
end

-- builds lines plus highlight spans {line, col_start, col_end, group}
local function render(st)
	local lines, hls = {}, {}
	local function add(text, spans)
		lines[#lines + 1] = text
		for _, s in ipairs(spans or {}) do
			hls[#hls + 1] = { #lines - 1, s[1], s[2], s[3] }
		end
	end
	local function heading(text)
		add("")
		add(" " .. text, { { 1, 1 + #text, "Title" } })
	end
	local function field(label, value, value_hl)
		local prefix = " " .. fit(label, 10)
		add(prefix .. value, { { 0, #prefix, "Comment" }, value_hl and { #prefix, #prefix + #value, value_hl } or nil })
	end

	local status = "● " .. st.state
	local extra = {}
	if st.pid then
		extra[#extra + 1] = "pid " .. st.pid
	end
	if st.port then
		extra[#extra + 1] = "port " .. st.port
	end
	if st.started then
		extra[#extra + 1] = "up " .. duration(os.time() - st.started)
	end
	if not st.managed then
		extra[#extra + 1] = "external endpoint"
	end
	local prefix = " " .. fit("Server", 10)
	add(prefix .. status .. "   " .. table.concat(extra, "  "), {
		{ 0, #prefix, "Comment" },
		{ #prefix, #prefix + #status, state_hl[st.state] or "Normal" },
	})
	local model = st.loading and (st.loading .. " (loading…)") or st.active or "none"
	if st.active and st.models[st.active] then
		local m = st.models[st.active]
		model = ("%s  %s %s"):format(st.active, m.model_id or "?", m.version or "")
	end
	field("Model", model, st.loading and "DiagnosticWarn" or nil)
	field("Profile", st.profile or "-")
	field("Config", home(st.config))
	field("Log", home(st.log))
	if st.config_error then
		field("Problem", st.config_error, "DiagnosticWarn")
	end
	if st.error and st.state == "error" then
		field("Error", (st.error:gsub("\n.*", "")), "DiagnosticError")
	end

	heading("Languages")
	local by_lang = {}
	for ft, lang in pairs(st.filetypes) do
		by_lang[lang] = by_lang[lang] or {}
		table.insert(by_lang[lang], ft)
	end
	local header = "   "
		.. fit("lang", 17)
		.. fit("model", 30)
		.. fit("beams", 7)
		.. fit("max_len", 9)
		.. fit("fim", 5)
		.. "filetypes"
	add(header, { { 0, #header, "Comment" } })
	local langs = vim.tbl_keys(st.models)
	table.sort(langs)
	for _, lang in ipairs(langs) do
		local m = st.models[lang]
		local fts = by_lang[lang] or {}
		table.sort(fts)
		local mark = lang == st.active and " ▸ " or "   "
		local row = mark
			.. fit(lang, 17)
			.. fit((m.model_id or "?") .. " " .. (m.version or ""), 30)
			.. fit(m.beams, 7)
			.. fit(m.max_len, 9)
			.. fit(m.fim == false and "no" or "yes", 5)
			.. table.concat(fts, " ")
		add(row, lang == st.active and { { 0, #row, "DiagnosticOk" } } or nil)
	end

	heading("Recent requests")
	if #st.history == 0 then
		add("   none yet", { { 0, 14, "Comment" } })
	else
		local h = "   "
			.. fit("time", 10)
			.. fit("lang", 8)
			.. fit("total", 9)
			.. fit("engine", 9)
			.. fit("load", 9)
			.. fit("prompt/reused", 15)
			.. "top candidate"
		add(h, { { 0, #h, "Comment" } })
		for _, r in ipairs(st.history) do
			local tokens = r.prompt and (r.prompt .. "/" .. (r.reused or 0)) or "-"
			local top = "no completion"
			if r.error then
				top = "error: " .. r.error
			elseif r.candidates and r.candidates[1] then
				local score = r.scores and r.scores[1]
				top = (score and ("%.2f  "):format(score) or "")
					.. r.candidates[1]
					.. (#r.candidates > 1 and ("  (+%d)"):format(#r.candidates - 1) or "")
			end
			local left = "   "
				.. fit(clock(r.time), 10)
				.. fit(r.language, 8)
				.. fit(ms(r.ms), 9)
				.. fit(ms(r.engine_ms), 9)
				.. fit(ms(r.load_ms), 9)
				.. fit(tokens, 15)
			local line = left .. fit(top, WIDTH - vim.fn.strdisplaywidth(left) - 1)
			add(line, r.error and { { #left, #line, "DiagnosticError" } } or { { #left, #line, "String" } })
		end
	end

	heading("Events")
	if #st.events == 0 then
		add("   none yet", { { 0, 14, "Comment" } })
	end
	for _, e in ipairs(st.events) do
		local t = "   " .. clock(e.time) .. "  "
		add(t .. e.text, { { 0, #t, "Comment" } })
	end
	add("")
	return lines, hls
end

local function draw()
	if not (win and win:valid()) then
		return
	end
	local lines, hls = render(require("flcc").status())
	local buf = win.buf
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, h in ipairs(hls) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
	end
	local height = math.min(#lines, vim.o.lines - 6)
	if vim.api.nvim_win_get_height(win.win) ~= height then
		win.opts.height = height
		win:update()
	end
end

function M.close()
	if timer then
		timer:stop()
		timer:close()
		timer = nil
	end
	if win and win:valid() then
		win:close()
	end
	win = nil
end

function M.open()
	if win and win:valid() then
		win:focus()
		return
	end
	local flcc = require("flcc")
	win = Snacks.win({
		position = "float",
		width = WIDTH,
		height = 20,
		border = "rounded",
		title = " FLCC ",
		title_pos = "center",
		footer = " q close · r restart server · R reload config ",
		footer_pos = "center",
		enter = true,
		backdrop = false,
		fixbuf = true,
		bo = { modifiable = false, filetype = "flcc_status" },
		wo = { cursorline = false, wrap = false },
		keys = {
			q = M.close,
			["<Esc>"] = M.close,
			r = function()
				flcc.restart()
				draw()
			end,
			R = function()
				flcc.reload()
				draw()
			end,
		},
		on_close = function()
			M.close()
		end,
	})
	draw()
	timer = vim.uv.new_timer()
	timer:start(500, 500, vim.schedule_wrap(draw))
end

function M.toggle()
	if win and win:valid() then
		M.close()
	else
		M.open()
	end
end

return M
