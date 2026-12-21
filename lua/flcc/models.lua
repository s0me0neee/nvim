-- :FlccModels floating model manager: install missing models or update them to the config's pinned version.
local M = {}

local ns = vim.api.nvim_create_namespace("flcc_models")
local WIDTH = 112
local win
local state = {
	models = {},
	selected = nil,
	busy = false,
	-- dir of the model being downloaded/installed
	working = nil,
	message = "",
	row_lines = {},
}

local LABELS = {
	["java-v2"] = "Java",
	["python-v2"] = "Python",
	objectivec = "C++ / Objective-C",
	rust = "Rust",
	ws = "JavaScript / TypeScript",
	go = "Go",
}

local status_text = { ok = "✓ ok", update = "↑ update", missing = "✗ missing" }
local status_hl = { ok = "DiagnosticOk", update = "DiagnosticWarn", missing = "DiagnosticError" }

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

local function expand_dir(dir)
	return vim.fn.expand(dir or "")
end

local function read_version(dir)
	local f = io.open(dir .. "/model.xml", "r")
	if not f then
		return nil
	end
	local text = f:read("*a")
	f:close()
	return text:match("<version>([^<]+)</version>")
end

local function files_ok(dir)
	for _, name in ipairs({ "flcc.model", "flcc.bpe", "flcc.json", "model.xml" }) do
		local st = vim.uv.fs_stat(dir .. "/" .. name)
		if not st or st.type ~= "file" then
			return false
		end
	end
	return true
end

local function collect()
	local flcc = require("flcc")
	local by_dir = {}
	for _, lang in ipairs(flcc.available_languages()) do
		local m = flcc.model_config(lang)
		if m and m.dir then
			local dir = expand_dir(m.dir)
			local rec = by_dir[dir]
			if not rec then
				rec = {
					dir = dir,
					model_id = m.model_id or "?",
					version = m.version or "?",
					download_url = m.download_url,
					languages = {},
				}
				by_dir[dir] = rec
			end
			table.insert(rec.languages, lang)
			rec.download_url = rec.download_url or m.download_url
		end
	end

	local models = {}
	for _, m in pairs(by_dir) do
		m.label = LABELS[m.model_id] or m.model_id
		m.installed_version = read_version(m.dir)
		m.files_ok = files_ok(m.dir)
		if not m.files_ok then
			m.status = "missing"
		elseif not m.installed_version or m.installed_version ~= m.version then
			m.status = "update"
		else
			m.status = "ok"
		end
		m.has_url = type(m.download_url) == "string" and m.download_url ~= ""
		table.sort(m.languages)
		models[#models + 1] = m
	end
	table.sort(models, function(a, b)
		return (a.label .. a.model_id) < (b.label .. b.model_id)
	end)
	return models
end

local function selected_model()
	for _, m in ipairs(state.models) do
		if m.dir == state.selected then
			return m
		end
	end
	return state.models[1]
end

local function draw()
	if not (win and win:valid()) then
		return
	end
	local lines, hls = {}, {}
	state.row_lines = {}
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

	local profile = require("flcc").profile() or "-"
	local data_dir = vim.fn.stdpath("data") .. "/flcc"
	-- label spans follow the text, whose width depends on the profile name
	local parts = { { "Profile", profile }, { "Models", tostring(#state.models) }, { "Data", home(data_dir) } }
	local text, spans = "", {}
	for _, p in ipairs(parts) do
		local label = " " .. fit(p[1], 10)
		spans[#spans + 1] = { #text + 1, #text + #label, "Comment" }
		text = text .. label .. p[2] .. "  "
	end
	add(text, spans)

	heading("Models")
	local header = "   " .. fit("status", 11) .. fit("model", 26) .. fit("id", 14) .. fit("installed", 31) .. "target"
	add(header, { { 0, #header, "Comment" } })
	for _, m in ipairs(state.models) do
		local mark = m.dir == (selected_model() or {}).dir and "▸ " or "  "
		local st = state.working == m.dir and "… working" or status_text[m.status] or m.status
		local line = " "
			.. mark
			.. fit(st, 11)
			.. fit(m.label, 26)
			.. fit(m.model_id, 14)
			.. fit(m.installed_version or "-", 31)
			.. m.version
		state.row_lines[m.dir] = #lines + 1
		add(line, {
			{ 3, 3 + 11, status_hl[m.status] or "Normal" },
		})
	end

	local m = selected_model()
	if m then
		heading("Selected model")
		local prefix = " "
		add(prefix .. "Model      " .. m.label .. "   " .. m.model_id, { { 1, 11, "Comment" } })
		add(prefix .. "Languages  " .. table.concat(m.languages, ", "), { { 1, 11, "Comment" } })
		add(prefix .. "Directory  " .. home(m.dir), { { 1, 11, "Comment" } })
		add(prefix .. "Installed  " .. (m.installed_version or "not installed"), { { 1, 11, "Comment" } })
		add(prefix .. "Target     " .. m.version, { { 1, 11, "Comment" } })
		add(
			prefix .. "Download   " .. fit(m.download_url or "(no download_url in config)", WIDTH - 12),
			{ { 1, 11, "Comment" } }
		)
		if state.message ~= "" then
			local label = prefix .. "Status     "
			add(label .. state.message, {
				{ 1, 11, "Comment" },
				{ #label, #label + #state.message, state.busy and "DiagnosticWarn" or "Normal" },
			})
		end
	end
	add("")
	add(" Enter download/update · u update outdated · r refresh · j/k select · q close", { { 1, 12, "Comment" } })

	local buf = win.buf
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, h in ipairs(hls) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
	end
	if m and state.row_lines[m.dir] then
		pcall(vim.api.nvim_win_set_cursor, win.win, { state.row_lines[m.dir], 0 })
	end
	local height = math.min(#lines, vim.o.lines - 6)
	if vim.api.nvim_win_get_height(win.win) ~= height then
		win.opts.height = height
		win:update()
	end
end

local function refresh()
	pcall(require("flcc").reload)
	state.models = collect()
	if
		not state.selected
		or not vim.tbl_contains(
			vim.tbl_map(function(m)
				return m.dir
			end, state.models),
			state.selected
		)
	then
		state.selected = state.models[1] and state.models[1].dir or nil
	end
	if win and win:valid() then
		draw()
	end
end

local function move(delta)
	if #state.models == 0 then
		return
	end
	local idx = 1
	for i, m in ipairs(state.models) do
		if m.dir == state.selected then
			idx = i
			break
		end
	end
	idx = math.max(1, math.min(#state.models, idx + delta))
	state.selected = state.models[idx].dir
	draw()
end

-- the running download or unzip; killed and cleaned up if nvim quits mid-install
local job = nil
-- model.xml goes last: it carries the version, so a half-finished install still reads as outdated
local MODEL_FILES = { "flcc.bpe", "flcc.json", "flcc.model", "model.xml" }
local STAGED = ".flcc-new"

local function cancel_job()
	local j = job
	job = nil
	if not j then
		return
	end
	if j.proc then
		pcall(j.proc.kill, j.proc, "sigterm")
	end
	vim.fn.delete(j.tmp, "rf")
	for _, name in ipairs(MODEL_FILES) do
		os.remove(j.dir .. "/" .. name .. STAGED)
	end
end

vim.api.nvim_create_autocmd("VimLeavePre", {
	group = vim.api.nvim_create_augroup("flcc_models", { clear = true }),
	callback = cancel_job,
})

-- runs cmd for the current job; on_done(ok, stderr) is called on the main loop unless the job was cancelled
local function run(j, cmd, on_done)
	local ok, proc = pcall(vim.system, cmd, { text = true }, function(res)
		vim.schedule(function()
			if job ~= j then
				return
			end
			j.proc = nil
			on_done(res.code == 0, vim.trim((res.stderr or ""):gsub("\n.*", "")))
		end)
	end)
	if not ok then
		on_done(false, "could not run " .. cmd[1] .. ": " .. tostring(proc))
		return
	end
	j.proc = proc
end

-- staged copies are renamed over the old files, so a model the server has mapped keeps its old inode
local function install_files(src_dir, dir)
	for _, name in ipairs(MODEL_FILES) do
		local ok, err = vim.uv.fs_copyfile(src_dir .. "/" .. name, dir .. "/" .. name .. STAGED)
		if not ok then
			return false, err
		end
	end
	for _, name in ipairs(MODEL_FILES) do
		local ok, err = vim.uv.fs_rename(dir .. "/" .. name .. STAGED, dir .. "/" .. name)
		if not ok then
			return false, err
		end
	end
	-- older installs kept the downloaded jar next to the model
	for _, jar in ipairs(vim.fn.glob(dir .. "/local-model-*.jar", false, true)) do
		os.remove(jar)
	end
	return true
end

local function run_downloads(list, restart_after)
	if state.busy then
		return
	end
	if #list == 0 then
		state.message = "all models are up to date"
		draw()
		return
	end
	for _, m in ipairs(list) do
		if not m.has_url then
			state.message = m.label .. " has no download_url in flcc.json"
			draw()
			return
		end
	end
	local ui = require("flcc.ui")
	state.busy = true
	local function finish(ok, msg)
		state.busy, state.working = false, nil
		state.message = msg
		pcall(refresh)
		if ok then
			ui.finish("download", msg)
			ui.notify(msg, vim.log.levels.INFO)
			-- a running server keeps the old weights mapped until it reloads them
			if restart_after and require("flcc").status().state ~= "stopped" then
				require("flcc").restart()
			end
		else
			ui.fail("download", msg)
		end
		draw()
	end

	local function step(i)
		if i > #list then
			finish(true, ("installed %d model(s)"):format(#list))
			return
		end
		local m = list[i]
		local j = { tmp = vim.fn.tempname(), dir = m.dir }
		job = j
		local jar, ex = j.tmp .. "/model.jar", j.tmp .. "/extract"
		vim.fn.mkdir(ex, "p")
		vim.fn.mkdir(m.dir, "p")
		state.working = m.dir
		state.message = ("downloading %s %s (%d/%d)"):format(m.label, m.version, i, #list)
		ui.progress("download", state.message)
		draw()
		local function fail(msg)
			cancel_job()
			finish(false, msg)
		end
		local curl = { "curl", "-fL", "--retry", "3", "--retry-delay", "2", "-sS", "-o", jar, m.download_url }
		run(j, curl, function(ok, err)
			if not ok then
				return fail(("download failed for %s: %s"):format(m.label, err))
			end
			state.message = ("unpacking %s (%d/%d)"):format(m.label, i, #list)
			ui.progress("download", state.message)
			draw()
			-- -j drops the jar's versioned folder; unzip checks each file's CRC while extracting
			local patterns = vim.tbl_map(function(n)
				return "*" .. n
			end, MODEL_FILES)
			run(
				j,
				vim.list_extend({ "unzip", "-qoj", jar }, vim.list_extend(patterns, { "-d", ex })),
				function(uok, uerr)
					if not uok then
						return fail(("unzip failed for %s: %s"):format(m.label, uerr))
					end
					for _, name in ipairs(MODEL_FILES) do
						if not vim.uv.fs_stat(ex .. "/" .. name) then
							return fail(("archive for %s has no %s"):format(m.label, name))
						end
					end
					local got = read_version(ex)
					if got ~= m.version then
						return fail(
							("%s archive is version %s, flcc.json wants %s"):format(m.label, tostring(got), m.version)
						)
					end
					local iok, ierr = install_files(ex, m.dir)
					if not iok then
						return fail(("could not install %s: %s"):format(m.label, tostring(ierr)))
					end
					vim.fn.delete(j.tmp, "rf")
					job = nil
					step(i + 1)
				end
			)
		end)
	end
	step(1)
end

function M.install_selected()
	local m = selected_model()
	if m then
		run_downloads({ m }, true)
	end
end

function M.update_all()
	local outdated = {}
	for _, m in ipairs(state.models) do
		if m.status ~= "ok" then
			outdated[#outdated + 1] = m
		end
	end
	run_downloads(outdated, true)
end

function M.close()
	local w = win
	win = nil
	if w and w:valid() then
		w:close()
	end
end

function M.open()
	if win and win:valid() then
		win:focus()
		return
	end
	refresh()
	win = Snacks.win({
		position = "float",
		width = WIDTH,
		height = 24,
		border = "rounded",
		title = " FLCC Models ",
		title_pos = "center",
		footer = " [enter] download/update   [u] update outdated   [r] refresh   [q] close ",
		footer_pos = "center",
		enter = true,
		backdrop = false,
		fixbuf = true,
		bo = { modifiable = false, filetype = "flcc_models" },
		wo = { cursorline = true, wrap = false },
		keys = {
			q = M.close,
			["<Esc>"] = M.close,
			["<CR>"] = function()
				M.install_selected()
			end,
			u = function()
				M.update_all()
			end,
			r = function()
				refresh()
			end,
			j = function()
				move(1)
			end,
			k = function()
				move(-1)
			end,
		},
		on_close = function()
			M.close()
		end,
	})
	refresh()
end

function M.toggle()
	if win and win:valid() then
		M.close()
	else
		M.open()
	end
end

-- Exposed for tests/inspection.
M.state = state
M.refresh = refresh

return M
