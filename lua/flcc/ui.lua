-- FLCC progress and notifications through fidget.nvim, falling back to vim.notify without it.
local M = {}

local handles = {}
local titles =
	{ build = "Building server", start = "Starting server", load = "Loading model", download = "Installing model" }

local function fidget_progress()
	local ok, progress = pcall(require, "fidget.progress")
	return ok and progress or nil
end

function M.notify(msg, level)
	level = level or vim.log.levels.INFO
	local ok, fidget = pcall(require, "fidget")
	-- errors go to vim.notify too: fidget messages fade, and a failure should stay readable
	if ok and level < vim.log.levels.ERROR then
		fidget.notify(msg, level, { annote = "flcc" })
	else
		vim.notify("FLCC: " .. msg, level)
	end
end

-- starts the task's spinner, or updates its message if already running
function M.progress(key, message)
	local h = handles[key]
	if h then
		h:report({ message = message })
		return
	end
	local progress = fidget_progress()
	if progress then
		handles[key] =
			progress.handle.create({ title = titles[key] or key, message = message, lsp_client = { name = "flcc" } })
	end
end

function M.finish(key, message)
	local h = handles[key]
	handles[key] = nil
	if h then
		if message then
			h:report({ message = message })
		end
		h:finish()
	end
end

function M.fail(key, message)
	M.finish(key, "failed")
	M.notify(message, vim.log.levels.ERROR)
end

return M
