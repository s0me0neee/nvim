-- Shared by the :FlccStatus and :FlccModels panels: text layout, server/error sections and buffer painting.
local M = {}

local state_hl = {
	ready = "DiagnosticOk",
	building = "DiagnosticWarn",
	starting = "DiagnosticWarn",
	error = "DiagnosticError",
	stopped = "Comment",
}
local binary_text =
	{ ok = "built", outdated = "outdated, press b to compile", missing = "not compiled, press b to compile" }

-- pads or truncates to n display cells, always leaving the last one blank as a column gap
function M.fit(s, n)
	s = tostring(s or ""):gsub("[\r\n]+", "⏎")
	if vim.fn.strdisplaywidth(s) > n - 1 then
		local chars = n - 2
		-- wide characters take two cells, so cutting by count may still be too long
		while chars > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(s, 0, chars)) > n - 2 do
			chars = chars - 1
		end
		s = vim.fn.strcharpart(s, 0, chars) .. "…"
	end
	return s .. (" "):rep(n - vim.fn.strdisplaywidth(s))
end

function M.home(path)
	return path and vim.fn.fnamemodify(path, ":~") or "-"
end

function M.duration(seconds)
	if seconds < 60 then
		return seconds .. "s"
	elseif seconds < 3600 then
		return ("%dm%02ds"):format(math.floor(seconds / 60), seconds % 60)
	end
	return ("%dh%02dm"):format(math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
end

local function wrap(text, width)
	local out = {}
	for _, line in ipairs(vim.split(vim.trim(text), "\r?\n")) do
		line = line:gsub("\t", "    ")
		repeat
			out[#out + 1] = vim.fn.strcharpart(line, 0, width)
			line = vim.fn.strcharpart(line, width)
		until line == ""
	end
	return out
end

-- a page is lines plus highlight spans {line, col_start, col_end, group}
function M.new_page(width)
	return { lines = {}, hls = {}, width = width }
end

function M.add(page, text, spans)
	page.lines[#page.lines + 1] = text
	for _, s in ipairs(spans or {}) do
		page.hls[#page.hls + 1] = { #page.lines - 1, s[1], s[2], s[3] }
	end
end

function M.heading(page, text, hl)
	M.add(page, "")
	M.add(page, " " .. text, { { 1, 1 + #text, hl or "Title" } })
end

function M.field(page, label, value, value_hl)
	local prefix = " " .. M.fit(label, 11)
	M.add(page, prefix .. value, {
		{ 0, #prefix, "Comment" },
		value_hl and { #prefix, #prefix + #value, value_hl } or nil,
	})
end

function M.server(page, st)
	local extra = {}
	if st.pid then
		extra[#extra + 1] = "pid " .. st.pid
	end
	if st.port then
		extra[#extra + 1] = "port " .. st.port
	end
	if st.started then
		extra[#extra + 1] = "up " .. M.duration(os.time() - st.started)
	end
	if not st.managed then
		extra[#extra + 1] = "external endpoint"
	end
	local prefix, status = " " .. M.fit("Server", 11), "● " .. st.state
	M.add(page, prefix .. status .. "   " .. table.concat(extra, "  "), {
		{ 0, #prefix, "Comment" },
		{ #prefix, #prefix + #status, state_hl[st.state] or "Normal" },
	})
	if st.building then
		local text = ("compiling for %s   %s"):format(M.duration(os.time() - st.build_started), st.build_line or "")
		M.field(page, "Binary", M.fit(text, page.width - 13), "DiagnosticWarn")
	else
		M.field(page, "Binary", binary_text[st.binary], st.binary ~= "ok" and "DiagnosticWarn" or nil)
	end
end

-- everything currently wrong, in full; `more` is a list of extra {title, text}
function M.errors(page, st, more)
	local list = {}
	if st.config_error then
		list[#list + 1] = { "Config", st.config_error }
	end
	if st.build_error then
		list[#list + 1] = { "Compile", st.build_error }
	end
	if st.gpu_error then
		list[#list + 1] = { "Compile for the GPU (running on the CPU instead)", st.gpu_error }
	end
	if st.error and st.error ~= st.build_error then
		list[#list + 1] = { "Server", st.error }
	end
	if st.load_error then
		list[#list + 1] = { "Loading " .. st.load_error.language, st.load_error.text }
	end
	vim.list_extend(list, more or {})
	if #list == 0 then
		return
	end
	M.heading(page, "Errors", "DiagnosticError")
	for _, e in ipairs(list) do
		M.add(page, "   " .. e[1], { { 3, 3 + #e[1], "DiagnosticError" } })
		for _, line in ipairs(wrap(e[2], page.width - 6)) do
			M.add(page, "     " .. line)
		end
	end
end

local painted = {}

-- rewrites the window only when the page changed, so an idle panel costs nothing and keeps selections
function M.paint(win, ns, page)
	local last = painted[ns]
	if last and last.buf == win.buf and vim.deep_equal(last.page, page) then
		return
	end
	painted[ns] = { buf = win.buf, page = page }
	local buf = win.buf
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, page.lines)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	for _, h in ipairs(page.hls) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
	end
	local height = math.max(1, math.min(#page.lines, vim.o.lines - 6))
	if vim.api.nvim_win_get_height(win.win) ~= height then
		win.opts.height = height
		win:update()
	end
end

return M
