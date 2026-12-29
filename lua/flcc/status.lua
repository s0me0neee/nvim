-- :FlccStatus floating panel: server state, models, recent requests and events; refreshes while open.
local M = {}

local ns = vim.api.nvim_create_namespace("flcc_status")
local WIDTH = 92
local win, timer
local panel = require("flcc.panel")
local fit = panel.fit

local function clock(t)
	return os.date("%H:%M:%S", t)
end

local function ms(v)
	return v and ("%d ms"):format(math.floor(v + 0.5)) or "-"
end

local function render(st)
	local page = panel.new_page(math.min(WIDTH, vim.o.columns - 2))
	local function add(text, spans)
		panel.add(page, text, spans)
	end
	panel.server(page, st)
	local model = st.loading and (st.loading .. " (loading…)") or st.active or "none"
	if st.active and st.models[st.active] then
		local m = st.models[st.active]
		model = ("%s  %s %s"):format(st.active, m.model_id or "?", m.version or "")
			.. (st.device and ("   on " .. st.device) or "")
	end
	panel.field(page, "Model", model, st.loading and "DiagnosticWarn" or nil)
	panel.field(page, "Profile", st.profile or "-")
	panel.field(page, "Config", panel.home(st.config))
	panel.field(page, "Log", panel.home(st.log))
	panel.errors(page, st)

	panel.heading(page, "Languages")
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

	panel.heading(page, "Recent requests")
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

	panel.heading(page, "Events")
	if #st.events == 0 then
		add("   none yet", { { 0, 14, "Comment" } })
	end
	for _, e in ipairs(st.events) do
		local t = "   " .. clock(e.time) .. "  "
		add(t .. e.text, { { 0, #t, "Comment" } })
	end
	add("")
	return page
end

local function draw()
	if not (win and win:valid()) then
		return
	end
	panel.paint(win, ns, render(require("flcc").status()))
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
		footer = " b compile server · r restart server · R reload config · q close ",
		footer_pos = "center",
		enter = true,
		backdrop = false,
		fixbuf = true,
		bo = { modifiable = false, filetype = "flcc_status" },
		wo = { cursorline = false, wrap = false },
		keys = {
			q = M.close,
			["<Esc>"] = M.close,
			b = function()
				flcc.build()
				draw()
			end,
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
