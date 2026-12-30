--- Lua interface to the FLCC completion server.
--- Reads the model configuration from ~/.config/nvim/flcc.json.
--- The first request starts this nvim's own server (Rust, flcc/ in the config, built with cargo on first use);
--- it stops when nvim exits.
--- Usage:
---   local flcc = require("flcc")
---   local res, err = flcc.complete("java", prefix, suffix)
---   local res, err = flcc.complete_current()
local M = {}

local defaults = {
	endpoint = "http://127.0.0.1:8016",
	timeout = 30,
	curl = "curl",
	-- false: don't spawn a server, use `endpoint` (also implied by passing endpoint to setup)
	manage_server = true,
	-- how long a call waits for a freshly started server
	start_timeout = 60,
}

local ft_to_lang = require("flcc.filetypes")

local cfg = vim.deepcopy(defaults)
local config_path = os.getenv("FLCC_CONFIG") or (vim.fn.stdpath("config") .. "/flcc.json")
-- the model in use per language, and the raw config it was picked from
local file_models = {}
local file_data = { models = {}, providers = {}, use = {} }
local DEFAULT_PROVIDER = "flcc"
M.DEFAULT_PROVIDER = DEFAULT_PROVIDER
local profile = nil
local file_mtime = nil
local host = "127.0.0.1"
-- why flcc.json couldn't be used; nil when it loaded fine
local config_error = nil
-- setup() was given an endpoint, which flcc.json's bridge must not override
local endpoint_set = false
local ui = require("flcc.ui")

local function mtime(path)
	local st = vim.uv.fs_stat(path)
	return st and (st.mtime.sec * 1e9 + st.mtime.nsec) or nil
end

local function config_failed(msg)
	-- with no usable config nothing requests completions, so this is the only signal
	if msg ~= config_error then
		vim.schedule(function()
			ui.notify(msg, vim.log.levels.WARN)
		end)
	end
	config_error = msg
	return false
end

local function read_file_config()
	-- first, so a missing or broken file is not read again on every keystroke
	file_mtime = mtime(config_path)
	local f = io.open(config_path, "r")
	if not f then
		return config_failed("no config at " .. config_path)
	end
	local content = f:read("*a")
	f:close()
	local ok, data = pcall(vim.json.decode, content)
	if not ok or type(data) ~= "table" then
		return config_failed(("%s is not valid JSON: %s"):format(vim.fn.fnamemodify(config_path, ":~"), tostring(data)))
	end
	if type(data.models) ~= "table" or vim.tbl_isempty(data.models) then
		return config_failed(vim.fn.fnamemodify(config_path, ":~") .. " has no models")
	end
	local providers, use = data.providers or {}, data.use or {}
	local models = vim.deepcopy(data.models)
	for lang, provider in pairs(use) do
		if provider ~= DEFAULT_PROVIDER then
			local m = (providers[provider] or {})[lang]
			if not m then
				return config_failed(("flcc.json: use: %s has no %s model"):format(provider, lang))
			end
			models[lang] = m
		end
	end
	config_error = nil
	if data.profile then
		profile = data.profile
	end
	if type(data.bridge) == "table" then
		host = data.bridge.host or host
		if data.bridge.port and not endpoint_set then
			cfg.endpoint = "http://" .. host .. ":" .. data.bridge.port
		end
	end
	file_models = models
	file_data = { models = data.models, providers = providers, use = use }
	return true
end

read_file_config()

-- hot reload: the server polls flcc.json itself; this keeps the Lua view in step
local function refresh()
	if mtime(config_path) ~= file_mtime then
		read_file_config()
	end
end

-- Managed server -------------------------------------------------------------

local is_win = vim.fn.has("win32") == 1
local crate_dir = vim.fn.stdpath("config") .. "/flcc"
local binary = crate_dir .. "/target/release/flcc" .. (is_win and ".exe" or "")
local server =
	{ proc = nil, port = nil, err = nil, waiters = {}, logs = nil, active = nil, loading = nil, started = nil }
-- short rolling logs for the status panel
local events, history = {}, {}
local MAX_EVENTS, MAX_HISTORY = 12, 15

local function push(list, max, item)
	table.insert(list, 1, item)
	list[max + 1] = nil
end

local function event(text)
	push(events, MAX_EVENTS, { time = os.time(), text = text })
end

-- the server reports model loads and config reloads as stdout lines; runs on the main loop
local function on_line(line)
	local lang = line:match("^LOADING language=(%S+)")
	if lang then
		server.loading = lang
		ui.progress("load", lang)
		return
	end
	local loaded, ms = line:match("^HOTLOAD language=(%S+) .*load_ms=([%d.]+)")
	if loaded then
		server.loading, server.active, server.load_error = nil, loaded, nil
		server.device = line:match(" device=(.+)$")
		local text = ("%s loaded in %d ms"):format(loaded, tonumber(ms))
		event(text .. (server.device and (" on " .. server.device) or ""))
		ui.finish("load", text)
		local m = file_models[loaded]
		if m and m.format == "qwen" and m.gpu ~= false and server.device == "cpu" then
			ui.notify(
				("%s runs on the CPU, which is slow. For the GPU: %s, then press b in :FlccModels"):format(
					m.model_id or loaded,
					is_win and "install the Vulkan SDK" or "install glslc (shaderc)"
				),
				vim.log.levels.WARN
			)
		end
		return
	end
	local failed, err = line:match("^LOAD_FAILED language=(%S+) error=(.*)")
	if failed then
		server.loading = nil
		server.load_error = { language = failed, text = err }
		event(failed .. " failed to load")
		ui.fail("load", ("loading %s failed: %s"):format(failed, err))
		return
	end
	-- a language that shares the loaded model took over (e.g. typescript -> typescriptreact)
	local switched = line:match("^ACTIVE language=(%S+)")
	if switched then
		server.active = switched
		return
	end
	local unloaded = line:match("^UNLOADED language=(%S+)")
	if unloaded then
		if server.active == unloaded then
			server.active = nil
		end
		event(unloaded .. " unloaded")
		return
	end
	local reload_err = line:match("^RELOAD failed, keeping previous config: (.*)")
	if reload_err then
		event("config reload failed")
		ui.notify("flcc.json not reloaded: " .. reload_err, vim.log.levels.WARN)
		return
	end
	local new_profile = line:match("^RELOAD profile=(%S*)")
	if new_profile then
		event("config reloaded")
		ui.notify("config reloaded" .. (new_profile ~= "" and (" (" .. new_profile .. ")") or ""))
	end
end

local function log_paths()
	local dir = vim.fn.stdpath("state") .. "/flcc"
	vim.fn.mkdir(dir, "p")
	-- logs of instances that are gone (crashed nvims) would otherwise pile up
	for name in vim.fs.dir(dir) do
		local pid = tonumber(name:match("^%a+%-(%d+)%.log$"))
		if pid and pid ~= vim.fn.getpid() and vim.uv.kill(pid, 0) ~= 0 then
			os.remove(dir .. "/" .. name)
		end
	end
	local pid = vim.fn.getpid()
	return { server = ("%s/server-%d.log"):format(dir, pid), build = ("%s/build-%d.log"):format(dir, pid) }
end

local function newest_source()
	local newest = 0
	local sources = { crate_dir .. "/Cargo.toml", crate_dir .. "/Cargo.lock" }
	for name, kind in vim.fs.dir(crate_dir .. "/src", { depth = 4 }) do
		if kind == "file" and name:match("%.rs$") then
			sources[#sources + 1] = crate_dir .. "/src/" .. name
		end
	end
	for _, path in ipairs(sources) do
		newest = math.max(newest, mtime(path) or 0)
	end
	return newest
end

-- the binary is stale when any crate source is newer than it
local function needs_build()
	local built = mtime(binary)
	return not built or newest_source() > built
end

-- what a failed build or start depended on; it is retried only once one of these changes
local function failure_stamp()
	return table.concat({ mtime(config_path) or 0, mtime(binary) or 0, newest_source() }, ":")
end

-- GUI nvims often miss ~/.cargo/bin on PATH
local function cargo()
	local found = vim.fn.exepath("cargo")
	if found ~= "" then
		return found
	end
	local home = vim.env.CARGO_HOME or (vim.uv.os_homedir() .. "/.cargo")
	return home .. "/bin/cargo"
end

local function flush_waiters(err)
	local waiters = server.waiters
	server.waiters = {}
	for _, fn in ipairs(waiters) do
		vim.schedule(function()
			fn(err)
		end)
	end
end

local function spawn()
	local logs = server.logs
	local fh = io.open(logs.server, "w")
	-- callbacks of a stopped server can fire after a restart; they must not touch the new one's state
	local id = {}
	server.id = id
	ui.progress("start", "launching")
	-- one line buffer per stream, so a stderr chunk can't split a stdout line
	-- runs in a fast libuv callback: only plain state here, everything else is scheduled
	local function reader()
		local partial = ""
		return function(_, data)
			if not data then
				return
			end
			if fh then
				fh:write(data)
				fh:flush()
			end
			if server.id ~= id then
				return
			end
			partial = partial .. data
			for line in partial:gmatch("([^\n]*)\n") do
				if not server.port and line ~= "" then
					id.output = (id.output or "") .. "\n" .. line
				end
				local port = not server.port and tonumber(line:match("^FLCC_READY port=(%d+)"))
				if port then
					-- set right away: a blocking caller may be in vim.wait for it
					server.port, server.started = port, os.time()
					flush_waiters(nil)
					vim.schedule(function()
						event("ready on port " .. port)
						ui.finish("start", "ready on port " .. port)
					end)
				else
					vim.schedule(function()
						if server.id == id then
							on_line(line)
						end
					end)
				end
			end
			partial = partial:match("[^\n]*$")
		end
	end
	local ok, proc = pcall(vim.system, { binary }, {
		-- the open pipe is the lifeline: the server exits on EOF, so even a killed nvim frees it
		stdin = true,
		env = {
			FLCC_CONFIG = config_path,
			FLCC_PORT = "0",
			FLCC_EXIT_ON_STDIN_EOF = "1",
		},
		stdout = reader(),
		stderr = reader(),
	}, function(res)
		if fh then
			fh:close()
			fh = nil
		end
		if server.id ~= id then
			return
		end
		server.id = nil
		local was_ready = server.port ~= nil
		server.proc, server.port, server.active, server.loading, server.started = nil, nil, nil, nil, nil
		if not was_ready then
			server.err = id.timed_out
					and ("FLCC server not ready after %ds, killed (see %s)"):format(cfg.start_timeout, logs.server)
				or ("FLCC server exited before it was ready (code %d, see %s)"):format(res.code, logs.server)
			server.err = server.err .. (id.output or "")
			server.failed = failure_stamp()
			flush_waiters(server.err)
		end
		local msg = was_ready
				and ("server exited unexpectedly (code %d); it restarts on the next request"):format(res.code)
			or server.err
		vim.schedule(function()
			event(was_ready and "server exited" or "server failed to start")
			ui.finish("load")
			if was_ready then
				ui.finish("start")
				ui.notify(msg, vim.log.levels.WARN)
			else
				ui.fail("start", msg)
			end
		end)
	end)
	if not ok then
		server.err = "could not start FLCC server: " .. tostring(proc)
		server.failed = failure_stamp()
		flush_waiters(server.err)
		ui.fail("start", server.err)
		return
	end
	server.proc = proc
	-- a server that never reports ready would otherwise hold every waiting request forever
	vim.defer_fn(function()
		if server.id == id and not server.port and server.proc == proc then
			id.timed_out = true
			pcall(proc.kill, proc, "sigkill")
		end
	end, cfg.start_timeout * 1000)
end

-- stops the process but keeps waiting requests, which a restart then serves
local function stop_server()
	local proc = server.proc
	if not proc then
		return
	end
	server.proc, server.port, server.id = nil, nil, nil
	server.active, server.loading, server.started = nil, nil, nil
	-- EOF on stdin makes the server free the model and exit; wait() SIGKILLs it if that takes over 2s
	pcall(proc.write, proc, nil)
	pcall(proc.wait, proc, 2000)
	if server.logs then
		os.remove(server.logs.server)
	end
	ui.finish("start")
	ui.finish("load")
	event("server stopped")
end

local function build_failed(msg)
	server.building = false
	server.build_error = msg
	event("build failed")
	ui.fail("build", msg)
	if needs_build() then
		server.err, server.failed = msg, failure_stamp()
		flush_waiters(msg)
	elseif not server.proc and #server.waiters > 0 then
		-- a manual rebuild failed, but the existing binary is still good
		spawn()
	end
end

-- cargo feature for this machine's GPU, and whether its headers must be fetched;
-- nil on macOS (Metal is always on) and where the Vulkan build tools are missing
local function gpu_feature()
	if vim.fn.has("mac") == 1 then
		return nil
	end
	local sdk = vim.env.VULKAN_SDK
	-- cmake finds the SDK's own glslc
	if sdk and sdk ~= "" and vim.uv.fs_stat(sdk .. (is_win and "/Include" or "/include") .. "/vulkan/vulkan.hpp") then
		return "vulkan"
	end
	if is_win or vim.fn.executable("glslc") == 0 then
		return nil
	end
	for _, dir in ipairs({ "/usr/include", "/usr/local/include" }) do
		if vim.uv.fs_stat(dir .. "/vulkan/vulkan.hpp") and vim.uv.fs_stat(dir .. "/spirv/unified1/spirv.hpp") then
			return "vulkan"
		end
	end
	return "vulkan", true
end

-- compiles the crate, then (re)starts the server on the new binary; a running one keeps serving meanwhile
local function build(cpu_only)
	local feature, fetch_headers
	if not cpu_only then
		feature, fetch_headers = gpu_feature()
	end
	server.logs = server.logs or log_paths()
	if is_win then
		-- Windows can't replace a running exe
		stop_server()
	end
	server.building, server.build_error, server.build_line = true, nil, nil
	server.build_started = os.time()
	local t0 = vim.uv.hrtime()
	-- the first build compiles llama.cpp and takes minutes; later ones only relink
	ui.progress("build", "cargo build --release")
	-- --target-dir: a CARGO_TARGET_DIR or cargo config would put the binary where spawn() doesn't look
	local args = {
		cargo(),
		"build",
		"--release",
		"--manifest-path",
		crate_dir .. "/Cargo.toml",
		"--target-dir",
		crate_dir .. "/target",
	}
	if feature then
		vim.list_extend(args, { "--features", feature })
	end
	local output = {}
	local function collect(_, data)
		if not data then
			return
		end
		output[#output + 1] = data
		local line = data:match("([^\n]+)%s*$")
		if line then
			server.build_line = vim.trim(line)
			vim.schedule(function()
				if server.building then
					ui.progress("build", server.build_line)
				end
			end)
		end
	end
	local function on_exit(res)
		vim.schedule(function()
			local text = vim.trim(table.concat(output))
			local fh = io.open(server.logs.build, "w")
			if fh then
				fh:write(text, "\n")
				fh:close()
			end
			if res.code ~= 0 then
				local lines = vim.split(text, "\n")
				local tail = table.concat(vim.list_slice(lines, math.max(1, #lines - 15)), "\n")
				if feature then
					-- a broken GPU toolchain shouldn't take completion down with it
					server.gpu_error = tail
					ui.finish("build", feature .. " build failed")
					ui.notify(feature .. " build failed, compiling for the CPU instead", vim.log.levels.WARN)
					build(true)
					return
				end
				build_failed(("server build failed (full log: %s):\n"):format(server.logs.build) .. tail)
				return
			end
			if feature then
				server.gpu_error = nil
			end
			server.building, server.err, server.failed = false, nil, nil
			-- cargo skips relinking when only mtimes changed; without this the binary would look stale forever
			local now = os.time()
			vim.uv.fs_utime(binary, now, now)
			local done = ("built in %.1f s"):format((vim.uv.hrtime() - t0) / 1e9)
			event(done)
			ui.finish("build", done)
			if cfg.manage_server then
				stop_server()
				spawn()
			end
		end)
	end
	local function compile(headers)
		local env = nil
		if headers then
			local theirs = vim.env.CMAKE_PREFIX_PATH
			env = { CMAKE_PREFIX_PATH = headers .. (theirs and theirs ~= "" and ";" .. theirs or "") }
		end
		local ok, err = pcall(vim.system, args, { stdout = collect, stderr = collect, env = env }, on_exit)
		if not ok then
			build_failed("could not run cargo, is Rust installed? " .. tostring(err))
		end
	end
	if not fetch_headers then
		compile()
		return
	end
	ui.progress("build", "fetching Vulkan headers")
	require("flcc.headers").ensure(crate_dir .. "/target", function(headers, err)
		if headers then
			compile(headers)
			return
		end
		server.gpu_error = "could not fetch the Vulkan headers: " .. err
		ui.notify(server.gpu_error .. "\ncompiling for the CPU instead", vim.log.levels.WARN)
		build(true)
	end)
end

local function start()
	if server.proc or server.building then
		return
	end
	-- a failure is reported once; retrying on every keystroke would rebuild or respawn in a loop
	if server.err and server.failed == failure_stamp() then
		return
	end
	server.err, server.failed = nil, nil
	server.logs = server.logs or log_paths()
	if needs_build() then
		build()
	else
		spawn()
	end
end

-- with a callback, runs it once the server is up (or failed); without, blocks until then
local function ensure_server(callback)
	if not cfg.manage_server or server.port then
		if callback then
			callback(nil)
		end
		return nil
	end
	start()
	if server.err and not server.proc and not server.building then
		if callback then
			vim.schedule(function()
				callback(server.err)
			end)
		end
		return server.err
	end
	if callback then
		table.insert(server.waiters, callback)
		return nil
	end
	if server.building then
		return "FLCC server is still building"
	end
	vim.wait(cfg.start_timeout * 1000, function()
		return server.port ~= nil or (server.err ~= nil and not server.proc and not server.building)
	end, 50)
	if server.port then
		return nil
	end
	return server.err or ("FLCC server not ready after " .. cfg.start_timeout .. "s")
end

function M.stop()
	stop_server()
	flush_waiters("FLCC server stopped")
end

function M.restart()
	stop_server()
	server.err, server.failed = nil, nil
	start()
end

-- compiles the server even when its binary looks current; progress and errors show in the panels
function M.build()
	if server.building then
		ui.notify("already compiling")
		return
	end
	build()
end

-- false while a request would have to wait for the server to build or start
function M.ready()
	return not cfg.manage_server or server.port ~= nil
end

-- a reinstalled model gets a fresh chance
function M.clear_load_error(languages)
	if server.load_error and vim.tbl_contains(languages, server.load_error.language) then
		server.load_error = nil
	end
end

-- true when flcc.json has a model for this language; cheap enough to call per keystroke
function M.has_language(language)
	refresh()
	return language ~= nil and file_models[language] ~= nil
end

-- every configured model as { provider, language, in_use, model }, whichever is in use
function M.model_entries()
	refresh()
	local out = {}
	local function add(provider, models)
		for language, model in pairs(models) do
			local in_use = (file_data.use[language] or DEFAULT_PROVIDER) == provider
			out[#out + 1] = { provider = provider, language = language, in_use = in_use, model = vim.deepcopy(model) }
		end
	end
	add(DEFAULT_PROVIDER, file_data.models)
	for provider, models in pairs(file_data.providers) do
		add(provider, models)
	end
	return out
end

-- switches languages to a provider by rewriting only the "use" block of flcc.json; returns an error or nil
function M.use(languages, provider)
	refresh()
	if config_error then
		return config_error
	end
	local models = provider == DEFAULT_PROVIDER and file_data.models or file_data.providers[provider] or {}
	local use = vim.deepcopy(file_data.use)
	for _, lang in ipairs(languages) do
		if not models[lang] then
			return ("%s has no %s model"):format(provider, lang)
		end
		use[lang] = provider
	end
	-- binary mode keeps the file's own line endings on Windows
	local f, err = io.open(config_path, "rb")
	if not f then
		return err
	end
	local text = f:read("*a")
	f:close()
	local eol = text:find("\r\n", 1, true) and "\r\n" or "\n"
	local rows, langs = {}, vim.tbl_keys(use)
	table.sort(langs)
	for _, lang in ipairs(langs) do
		rows[#rows + 1] = ("    %s: %s"):format(vim.json.encode(lang), vim.json.encode(use[lang]))
	end
	local block = "{" .. eol .. table.concat(rows, "," .. eol) .. eol .. "  }"
	local s, e = text:match('"use"%s*:%s*()%b{}()')
	if s then
		text = text:sub(1, s - 1) .. block .. text:sub(e)
	else
		text = text:gsub("{", function()
			return "{" .. eol .. '  "use": ' .. block .. ","
		end, 1)
	end
	local ok, data = pcall(vim.json.decode, text)
	if not ok or not vim.deep_equal(data.use, use) then
		return "could not edit the use block of flcc.json, change it by hand"
	end
	f, err = io.open(config_path, "wb")
	if not f then
		return err
	end
	f:write(text)
	f:close()
	read_file_config()
	M.clear_load_error(languages)
end

-- everything the status panel shows; plain data, safe to read at any time
function M.status()
	-- a server can keep serving while its replacement compiles
	local state = server.port and "ready"
		or server.building and "building"
		or server.proc and "starting"
		or server.err and "error"
		or "stopped"
	return {
		managed = cfg.manage_server,
		state = state,
		pid = server.proc and server.proc.pid,
		port = server.port,
		started = server.started,
		active = server.active,
		loading = server.loading,
		device = server.active and server.device,
		error = server.err,
		config_error = config_error,
		load_error = server.load_error,
		building = server.building,
		build_error = server.build_error,
		gpu_error = server.gpu_error,
		build_line = server.build_line,
		build_started = server.build_started,
		binary = not mtime(binary) and "missing" or needs_build() and "outdated" or "ok",
		log = server.logs and server.logs.server,
		config = config_path,
		profile = profile,
		models = vim.deepcopy(file_models),
		filetypes = vim.deepcopy(ft_to_lang),
		events = vim.deepcopy(events),
		history = vim.deepcopy(history),
	}
end

function M.server_info()
	return {
		managed = cfg.manage_server,
		pid = server.proc and server.proc.pid,
		port = server.port,
		error = server.err,
		logs = server.logs,
	}
end

vim.api.nvim_create_autocmd("VimLeavePre", {
	group = vim.api.nvim_create_augroup("flcc_server", { clear = true }),
	callback = M.stop,
})

function M.setup(opts)
	read_file_config()
	opts = opts or {}
	if opts.endpoint and opts.manage_server == nil then
		opts.manage_server = false
	end
	endpoint_set = endpoint_set or opts.endpoint ~= nil
	cfg = vim.tbl_deep_extend("force", cfg, opts)
	if cfg.manage_server then
		start()
	else
		M.stop()
	end
	return M
end

function M.reload()
	return read_file_config()
end

function M.profile()
	refresh()
	return profile
end

function M.model_config(language)
	refresh()
	return vim.deepcopy(file_models[language])
end

function M.language_for_filetype(ft)
	return ft_to_lang[ft]
end

function M.available_languages()
	refresh()
	local keys = vim.tbl_keys(file_models)
	if #keys == 0 then
		return { "java", "python", "cpp", "rust" }
	end
	table.sort(keys)
	return keys
end

function M.endpoint(opts)
	if opts and opts.endpoint then
		return opts.endpoint
	end
	if cfg.manage_server then
		-- a wildcard bind address isn't something to connect to
		local addr = (host == "0.0.0.0" or host == "::") and "127.0.0.1" or host
		return server.port and ("http://" .. addr .. ":" .. server.port) or nil
	end
	return cfg.endpoint
end

local function parse(result)
	if result.code ~= 0 then
		local stderr = result.stderr and vim.trim(result.stderr) or ""
		return nil, stderr ~= "" and stderr or ("curl exited with " .. result.code)
	end
	local ok, decoded = pcall(vim.json.decode, result.stdout)
	if not ok or type(decoded) ~= "table" then
		return nil, "invalid JSON from FLCC server: " .. tostring(result.stdout):sub(1, 200)
	end
	if decoded.error then
		return nil, tostring(decoded.error)
	end
	-- the engine emits <UNK> for tokens its BPE can't decode; such a line can't be inserted as-is
	if type(decoded.candidates) == "table" then
		-- older servers send no scores
		local raw_scores = type(decoded.scores) == "table" and decoded.scores or {}
		local candidates, scores, seen = {}, {}, {}
		for i, c in ipairs(decoded.candidates) do
			-- different token paths can decode to the same text; keep the first, best-scored one
			if type(c) == "string" and not c:find("<UNK>", 1, true) and not seen[c] then
				seen[c] = true
				candidates[#candidates + 1] = c
				scores[#candidates] = tonumber(raw_scores[i])
			end
		end
		decoded.candidates, decoded.scores = candidates, scores
	end
	return decoded
end

local function fail(callback, err)
	if callback then
		vim.schedule(function()
			callback(nil, err)
		end)
	end
	return nil, err
end

-- with a callback the request runs in the background and callback(res, err) is scheduled on the main loop
local function request(args, stdin, callback)
	local on_exit = callback and function(result)
		vim.schedule(function()
			callback(parse(result))
		end)
	end
	local ok, proc = pcall(vim.system, args, { text = true, stdin = stdin }, on_exit)
	if not ok then
		-- vim.system throws when the binary is missing
		return fail(callback, "could not run " .. args[1] .. ": " .. tostring(proc))
	end
	if not callback then
		return parse(proc:wait())
	end
end

-- the managed server's port is only known once it is up, so build the URL after ensure_server
local function send(path, curl_args, stdin, opts, callback)
	local function go()
		local endpoint = M.endpoint(opts)
		if not endpoint then
			return fail(callback, server.err or "FLCC server is not running")
		end
		local args = vim.list_extend({ opts.curl or cfg.curl }, curl_args)
		args[#args + 1] = endpoint .. path
		return request(args, stdin, callback)
	end
	if opts.endpoint then
		return go()
	end
	if callback then
		ensure_server(function(err)
			if err then
				callback(nil, err)
			else
				go()
			end
		end)
		return nil
	end
	local err = ensure_server()
	if err then
		return nil, err
	end
	return go()
end

--- Complete a line through the FLCC server; blocking unless callback(res, err) is given.
--- @param language string one of java/python/cpp/rust
--- @param prefix string text before the cursor
--- @param suffix string text after the cursor
--- @param opts? table
--- @param callback? fun(res: table?, err: string?)
--- @return table? result, string? err
function M.complete(language, prefix, suffix, opts, callback)
	if type(language) == "table" then
		local o = language
		callback = prefix
		language, prefix, suffix, opts = o.language, o.prefix, o.suffix, o
	end
	opts = opts or {}
	if not language or prefix == nil then
		return fail(callback, "flcc.complete requires language, prefix and suffix")
	end
	local body = vim.json.encode({
		language = language,
		prefix = prefix,
		suffix = suffix or "",
		filename = opts.filename or "",
		-- a newer request with the same client makes the server abandon this one
		client = opts.client,
	})
	local t0 = vim.uv.hrtime()
	local function record(res, err)
		if res and res.superseded then
			return
		end
		push(history, MAX_HISTORY, {
			time = os.time(),
			language = res and res.language or language,
			-- wall time as nvim sees it, including the curl round trip and any server start
			ms = (vim.uv.hrtime() - t0) / 1e6,
			engine_ms = res and res.engine_ms,
			load_ms = res and res.cold_load and res.load_ms or nil,
			prompt = res and res.prompt_tokens,
			reused = res and res.reused_tokens,
			candidates = res and res.candidates,
			scores = res and res.scores,
			error = err,
		})
	end
	local args = {
		"-sS",
		"--max-time",
		tostring(opts.timeout or cfg.timeout),
		"-H",
		"Content-Type: application/json",
		"--data-binary",
		"@-",
	}
	if callback then
		return send("/complete", args, body, opts, function(res, err)
			record(res, err)
			callback(res, err)
		end)
	end
	local res, err = send("/complete", args, body, opts)
	record(res, err)
	return res, err
end

--- Query the server's /health; blocking unless callback(res, err) is given.
--- @param opts? table
--- @param callback? fun(res: table?, err: string?)
function M.health(opts, callback)
	opts = opts or {}
	return send("/health", { "-sS", "--max-time", tostring(opts.timeout or 3) }, nil, opts, callback)
end

--- Complete at the current buffer cursor using the current filetype.
--- @param opts? table
--- @param callback? fun(res: table?, err: string?)
--- @return table? result, string? err
function M.complete_current(opts, callback)
	opts = vim.tbl_extend("force", {}, opts or {})
	if opts.filename == nil then
		local name = vim.api.nvim_buf_get_name(0)
		opts.filename = name ~= "" and name or ""
	end
	local language = M.language_for_filetype(vim.bo.filetype)
	if not language then
		return fail(callback, "unsupported filetype for FLCC: " .. vim.bo.filetype)
	end
	local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	local line = lines[row] or ""
	local before = table.concat(vim.list_slice(lines, 1, row - 1), "\n")
	if before ~= "" then
		before = before .. "\n"
	end
	local prefix = before .. line:sub(1, col)
	local suffix = line:sub(col + 1)
	if row < #lines then
		suffix = suffix .. "\n" .. table.concat(vim.list_slice(lines, row + 1, #lines), "\n")
	end
	return M.complete(language, prefix, suffix, opts, callback)
end

return M
