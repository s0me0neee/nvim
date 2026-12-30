-- Vulkan and SPIR-V headers for the server's GPU build, fetched into flcc/target so they needn't be installed.
local M = {}

local VERSION = "1.4.370.0"
-- the commits of Khronos' vulkan-sdk-<VERSION> tags
local REPOS = {
	["Vulkan-Headers"] = "ca4ece43971296ea761ab4d80425b2bdc142db71",
	["SPIRV-Headers"] = "fb1379425b16e58dcbdda7be0f8604a7f5cdce78",
}

-- calls done(prefix) with a directory for CMAKE_PREFIX_PATH, or done(nil, err)
function M.ensure(target_dir, done)
	local prefix = target_dir .. "/vulkan-headers-" .. VERSION
	if vim.uv.fs_stat(prefix) then
		done(prefix)
		return
	end
	-- installed aside and renamed, so an interrupted or parallel fetch never leaves half a directory
	local work = ("%s/vulkan-headers-tmp-%d"):format(target_dir, vim.fn.getpid())
	vim.fn.delete(work, "rf")
	local steps = {}
	for repo, commit in pairs(REPOS) do
		local src = work .. "/" .. repo
		local archive = src .. ".tar.gz"
		vim.fn.mkdir(src, "p")
		local url = ("https://github.com/KhronosGroup/%s/archive/%s.tar.gz"):format(repo, commit)
		vim.list_extend(steps, {
			{ "curl", "-fsSL", "--retry", "3", "--connect-timeout", "15", "--max-time", "300", "-o", archive, url },
			{ "tar", "-xzf", archive, "-C", src, "--strip-components=1" },
			{ "cmake", "-S", src, "-B", src .. "/build", "-DCMAKE_INSTALL_PREFIX=" .. work .. "/sdk" },
			{ "cmake", "--install", src .. "/build" },
		})
	end
	local function finish(err)
		if not err then
			local _, rename_err = vim.uv.fs_rename(work .. "/sdk", prefix)
			-- another nvim may have finished first
			err = not vim.uv.fs_stat(prefix) and rename_err or nil
		end
		vim.fn.delete(work, "rf")
		done(not err and prefix or nil, err)
	end
	local function run(i)
		if not steps[i] then
			finish()
			return
		end
		local ok, spawn_err = pcall(vim.system, steps[i], { text = true }, function(res)
			vim.schedule(function()
				if res.code ~= 0 then
					finish(("%s failed: %s"):format(steps[i][1], vim.trim(res.stderr or "")))
				else
					run(i + 1)
				end
			end)
		end)
		if not ok then
			finish(tostring(spawn_err))
		end
	end
	run(1)
end

return M
