-- FLCC entry points: inline ghost text while typing, plus manual commands.
require("flcc.ghost").setup()

vim.api.nvim_create_user_command("FlccGhostToggle", function()
	vim.g.flcc_ghost = vim.g.flcc_ghost == false
	if vim.g.flcc_ghost == false then
		require("flcc.ghost").clear()
	end
	vim.notify("FLCC ghost text " .. (vim.g.flcc_ghost == false and "off" or "on"))
end, { desc = "Toggle FLCC ghost text" })

vim.api.nvim_create_user_command("FlccComplete", function()
	-- async so a slow cold model load doesn't freeze the editor
	require("flcc").complete_current(nil, function(res, err)
		if err then
			vim.notify("FLCC: " .. err, vim.log.levels.ERROR)
		elseif #res.candidates == 0 then
			vim.notify("FLCC: no completion", vim.log.levels.INFO)
		else
			vim.notify("FLCC: " .. vim.inspect(res.candidates), vim.log.levels.INFO)
		end
	end)
end, { desc = "FLCC completion at cursor" })

vim.api.nvim_create_user_command("FlccHealth", function()
	local flcc = require("flcc")
	flcc.health(nil, function(res, err)
		if err then
			-- no endpoint while the managed server is down
			local where = flcc.endpoint()
			vim.notify(
				"FLCC: server not reachable" .. (where and (" at " .. where) or "") .. " (" .. err .. ")",
				vim.log.levels.ERROR
			)
		else
			vim.notify("FLCC: " .. vim.inspect(res), vim.log.levels.INFO)
		end
	end)
end, { desc = "Check FLCC server health" })

vim.api.nvim_create_user_command("FlccRestart", function()
	-- progress and failures show through fidget
	require("flcc").restart()
end, { desc = "Restart this nvim's FLCC server" })

vim.api.nvim_create_user_command("FlccBuild", function()
	require("flcc").build()
end, { desc = "Compile the FLCC server and restart it" })

vim.api.nvim_create_user_command("FlccStatus", function()
	require("flcc.status").toggle()
end, { desc = "Toggle the FLCC status panel" })

vim.keymap.set("n", "<leader>af", function()
	require("flcc.status").toggle()
end, { desc = "FLCC status" })

vim.api.nvim_create_user_command("FlccModels", function()
	require("flcc.models").toggle()
end, { desc = "Manage FLCC models (download/update)" })

vim.keymap.set("n", "<leader>am", function()
	require("flcc.models").toggle()
end, { desc = "FLCC model manager" })
