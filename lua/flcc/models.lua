-- :FlccModels floating model manager: install missing models or update them to the config's pinned version.
local M = {}

local ns = vim.api.nvim_create_namespace("flcc_models")
local WIDTH = 112
-- each model is a separate ~65 MB file; more at once only splits the bandwidth
local MAX_JOBS = 3
local win, timer
local panel = require("flcc.panel")
local ui = require("flcc.ui")
local fit, home = panel.fit, panel.home
local state = {
	models = {},
	selected = nil,
	-- keyed by model dir: running installs and the last failure
	jobs = {},
	errors = {},
	-- models waiting for a free job slot
	queue = {},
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
		if not st or st.type ~= "file" or st.size == 0 then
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
			local dir = vim.fs.normalize(m.dir)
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

local function queued(dir)
	for i, m in ipairs(state.queue) do
		if m.dir == dir then
			return i
		end
	end
end

local function mb(bytes)
	return ("%.0f"):format(bytes / 1e6)
end

-- short text for the status column, longer one for the detail line and fidget
local function job_text(j)
	if j.phase == "unpack" then
		return "unpacking", "unpacking"
	elseif j.total and j.total > 0 then
		local pct = math.min(100, math.floor(j.got * 100 / j.total))
		return ("↓ %d%%"):format(pct), ("downloading %d%% (%s of %s MB)"):format(pct, mb(j.got), mb(j.total))
	end
	return "↓ …", ("downloading (%s MB)"):format(mb(j.got))
end

local function row_status(m)
	if state.jobs[m.dir] then
		return job_text(state.jobs[m.dir]), "DiagnosticWarn"
	elseif queued(m.dir) then
		return "… queued", "DiagnosticWarn"
	elseif state.errors[m.dir] then
		return "✗ failed", "DiagnosticError"
	end
	return status_text[m.status], status_hl[m.status]
end

local function render()
	local page = panel.new_page(math.min(WIDTH, vim.o.columns - 2))
	local flcc = require("flcc")
	local st = flcc.status()
	panel.server(page, st)
	panel.field(page, "Config", home(st.config) .. "   profile " .. (st.profile or "-"))

	state.row_lines = {}
	local m = selected_model()
	panel.heading(page, "Models")
	local header = "   " .. fit("status", 13) .. fit("model", 26) .. fit("id", 14) .. fit("installed", 29) .. "target"
	panel.add(page, header, { { 0, #header, "Comment" } })
	for _, r in ipairs(state.models) do
		local mark = r.dir == m.dir and " ▸ " or "   "
		local text, hl = row_status(r)
		local line = mark
			.. fit(text, 13)
			.. fit(r.label, 26)
			.. fit(r.model_id, 14)
			.. fit(r.installed_version or "-", 29)
			.. r.version
		panel.add(page, line, { { #mark, #mark + #text, hl } })
		state.row_lines[#page.lines] = r.dir
	end
	if not m then
		panel.add(page, "   no models in flcc.json", { { 0, 27, "Comment" } })
	else
		panel.heading(page, "Selected model")
		panel.field(page, "Languages", table.concat(m.languages, ", "))
		panel.field(page, "Directory", home(m.dir))
		panel.field(
			page,
			"Download",
			fit(m.has_url and m.download_url or "(no download_url in config)", page.width - 13)
		)
		if state.jobs[m.dir] then
			panel.field(page, "Progress", (select(2, job_text(state.jobs[m.dir]))), "DiagnosticWarn")
		end
	end

	local failed = {}
	for _, r in ipairs(state.models) do
		if state.errors[r.dir] then
			failed[#failed + 1] = { r.label, state.errors[r.dir] }
		end
	end
	panel.errors(page, st, failed)
	if state.message ~= "" then
		panel.add(page, "")
		panel.add(page, " " .. state.message)
	end
	panel.add(page, "")
	return page
end

local function draw()
	if not (win and win:valid()) then
		return
	end
	panel.paint(win, ns, render())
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
	draw()
end

-- any motion or click onto a row selects it; elsewhere the cursor is free, to scroll through errors
local function select_at_cursor()
	local dir = state.row_lines[vim.api.nvim_win_get_cursor(win.win)[1]]
	if dir and dir ~= state.selected then
		state.selected = dir
		draw()
	end
end

local function cursor_to_selected()
	for line, dir in pairs(state.row_lines) do
		if dir == state.selected then
			vim.api.nvim_win_set_cursor(win.win, { line, 0 })
		end
	end
end

-- model.xml goes last: it carries the version, so a half-finished install still reads as outdated
local MODEL_FILES = { "flcc.bpe", "flcc.json", "flcc.model", "model.xml" }
-- unpacked next to the model, so installing is just renames; the pid keeps parallel nvims apart
local STAGE = ".flcc-new-"

local function remove_stage(j)
	vim.fn.delete(j.stage, "rf")
	-- only succeeds on an empty dir, i.e. when a first install failed
	vim.uv.fs_rmdir(j.model.dir)
end

vim.api.nvim_create_autocmd("VimLeavePre", {
	group = vim.api.nvim_create_augroup("flcc_models", { clear = true }),
	callback = function()
		state.queue = {}
		for _, j in pairs(state.jobs) do
			j.cancelled = true
			if j.proc then
				pcall(j.proc.kill, j.proc, "sigterm")
				pcall(j.proc.wait, j.proc, 500)
			end
			remove_stage(j)
		end
	end,
})

-- stages of nvims that crashed mid-install
local function remove_dead_stages(dir)
	for name in vim.fs.dir(dir) do
		local pid = tonumber(name:match("^%.flcc%-new%-(%d+)$"))
		if pid and pid ~= vim.fn.getpid() and vim.uv.kill(pid, 0) ~= 0 then
			vim.fn.delete(dir .. "/" .. name, "rf")
		end
	end
end

-- on_done(err) runs on the main loop; err is nil on success
local function run(j, cmd, on_done)
	local ok, proc = pcall(vim.system, cmd, { text = true }, function(res)
		vim.schedule(function()
			j.proc = nil
			if res.code == 0 and not j.cancelled then
				on_done(nil)
				return
			end
			local stderr = vim.trim(res.stderr or "")
			on_done(stderr ~= "" and stderr or ("%s exited with code %d"):format(cmd[1], res.code))
		end)
	end)
	if ok then
		j.proc = proc
	else
		on_done(("could not run %s, is it installed? %s"):format(cmd[1], tostring(proc)))
	end
end

local function check_stage(j)
	for _, name in ipairs(MODEL_FILES) do
		if not vim.uv.fs_stat(j.files .. "/" .. name) then
			return "the archive has no " .. name
		end
	end
	local got = read_version(j.files)
	if got ~= j.model.version then
		return ("the archive is version %s, flcc.json wants %s"):format(tostring(got), j.model.version)
	end
end

local function move_files(j)
	for _, name in ipairs(MODEL_FILES) do
		local ok, err = vim.uv.fs_rename(j.files .. "/" .. name, j.model.dir .. "/" .. name)
		if not ok then
			return ("could not install %s: %s"):format(name, tostring(err))
		end
	end
	-- older installs kept the downloaded jar next to the model
	for _, jar in ipairs(vim.fn.glob(j.model.dir .. "/local-model-*.jar", false, true)) do
		os.remove(jar)
	end
end

-- the server notices replaced files by itself, but Windows can't replace a file it has mapped
local function install(j)
	local flcc = require("flcc")
	local st = flcc.status()
	local loaded = st.active or st.loading
	local in_use = vim.fn.has("win32") == 1 and loaded and vim.tbl_contains(j.model.languages, loaded)
	if in_use then
		flcc.stop()
	end
	local err = move_files(j)
	flcc.clear_load_error(j.model.languages)
	if in_use then
		flcc.restart()
	end
	return err
end

local function update_progress(j)
	if j.phase ~= "download" then
		return
	end
	local st = vim.uv.fs_stat(j.jar)
	j.got = st and st.size or 0
	if not j.total and j.got > 0 then
		local f = io.open(j.headers, "r")
		if f then
			-- redirects have headers too; the last length is the file's
			for n in f:read("*a"):lower():gmatch("\ncontent%-length:%s*(%d+)") do
				j.total = tonumber(n)
			end
			f:close()
		end
	end
end

local function tick()
	for _, j in pairs(state.jobs) do
		update_progress(j)
		ui.progress(j.key, (select(2, job_text(j))), "Installing " .. j.model.label)
	end
	draw()
	if timer and not next(state.jobs) and not (win and win:valid()) then
		timer:stop()
		timer:close()
		timer = nil
	end
end

-- runs while a model installs or the panel is open
local function start_ticking()
	if not timer then
		timer = assert(vim.uv.new_timer())
		timer:start(300, 300, vim.schedule_wrap(tick))
	end
end

local pump

-- each model finishes on its own: its row updates at once and a failure doesn't stop the others
local function finish(j, err)
	local m = j.model
	state.jobs[m.dir] = nil
	remove_stage(j)
	if j.cancelled then
		ui.finish(j.key, "cancelled")
		state.message = m.label .. " cancelled"
	elseif err then
		state.errors[m.dir] = err
		ui.fail(j.key, ("installing %s failed: %s"):format(m.label, err))
	else
		ui.finish(j.key, "installed " .. m.version)
		state.message = ("installed %s %s"):format(m.label, m.version)
	end
	refresh()
	pump()
end

local function start_job(m)
	local stage = m.dir .. "/" .. STAGE .. vim.fn.getpid()
	local j = {
		model = m,
		key = "download:" .. m.dir,
		phase = "download",
		got = 0,
		stage = stage,
		jar = stage .. "/model.jar",
		headers = stage .. "/headers",
		files = stage .. "/files",
	}
	state.jobs[m.dir] = j
	-- mkdir throws, e.g. without write permission
	local ok, mkdir_err = pcall(function()
		vim.fn.mkdir(m.dir, "p")
		remove_dead_stages(m.dir)
		vim.fn.mkdir(j.files, "p")
	end)
	if not ok then
		return finish(j, tostring(mkdir_err))
	end
	local curl = { "curl", "-fL", "--retry", "3", "--retry-delay", "2", "-sS", "--connect-timeout", "15" }
	-- give up on a connection that stalls instead of showing the same percentage forever
	vim.list_extend(curl, { "--speed-limit", "1024", "--speed-time", "30" })
	vim.list_extend(curl, { "-D", j.headers, "-o", j.jar, "--url", m.download_url })
	run(j, curl, function(err)
		if err then
			return finish(j, err)
		end
		j.phase = "unpack"
		draw()
		-- -j drops the jar's versioned folder; unzip checks each file's CRC while extracting.
		-- no name patterns: on Windows, MSYS2/Git unzip does not match * across /, and expands it against the cwd
		run(j, { "unzip", "-qoj", j.jar, "-d", j.files }, function(unzip_err)
			if unzip_err then
				return finish(j, "could not unpack the download, it may be damaged:\n" .. unzip_err)
			end
			finish(j, check_stage(j) or install(j))
		end)
	end)
end

pump = function()
	while #state.queue > 0 and vim.tbl_count(state.jobs) < MAX_JOBS do
		start_job(table.remove(state.queue, 1))
	end
	if next(state.jobs) then
		start_ticking()
	end
	draw()
end

local function enqueue(list)
	state.message = ""
	for _, m in ipairs(list) do
		if not state.jobs[m.dir] and not queued(m.dir) then
			state.errors[m.dir] = nil
			if m.has_url then
				table.insert(state.queue, m)
			else
				state.errors[m.dir] = "no download_url in flcc.json"
			end
		end
	end
	pump()
end

function M.install_selected()
	local m = selected_model()
	if m then
		enqueue({ m })
	end
end

function M.update_all()
	local outdated = vim.tbl_filter(function(m)
		return m.status ~= "ok"
	end, state.models)
	enqueue(outdated)
	if #outdated == 0 then
		state.message = "all models are up to date"
		draw()
	end
end

function M.cancel_selected()
	local m = selected_model()
	if not m then
		return
	end
	local i, j = queued(m.dir), state.jobs[m.dir]
	if i then
		table.remove(state.queue, i)
	elseif j then
		-- the exit callback cleans up once the process has let go of its files
		j.cancelled = true
		if j.proc then
			pcall(j.proc.kill, j.proc, "sigterm")
		end
	end
	draw()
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
		footer = " enter install · u install all outdated · x cancel · b compile server · r refresh · q close ",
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
			x = function()
				M.cancel_selected()
			end,
			b = function()
				require("flcc").build()
				draw()
			end,
			r = function()
				state.errors, state.message = {}, ""
				refresh()
			end,
		},
		on_close = function()
			M.close()
		end,
	})
	refresh()
	cursor_to_selected()
	vim.api.nvim_create_autocmd("CursorMoved", { buffer = win.buf, callback = select_at_cursor })
	start_ticking()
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
