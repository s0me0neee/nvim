-- Loaded from keymaps.lua when running inside vscode-neovim.

-- leader maps that VS Code can serve natively (set by LazyVim's vscode extra)
local keep = {
	["  "] = true, -- <leader><space>: Quick Open
	[" /"] = true, -- find in files
	[" ss"] = true, -- go to symbol
	[" fT"] = true, -- toggle terminal
}

-- every other leader map opens Neovim UI (pickers, floats, plugin panels) that VS Code never shows
for _, mode in ipairs({ "n", "x", "o" }) do
	for _, map in ipairs(vim.api.nvim_get_keymap(mode)) do
		if map.lhs:sub(1, 1) == " " and #map.lhs > 1 and not keep[map.lhs] then
			pcall(vim.keymap.del, mode, map.lhs)
		end
	end
end

vim.keymap.set({ "n", "x" }, "<leader>ca", function()
	require("vscode").action("editor.action.quickFix")
end, { desc = "Code Action" })

vim.keymap.set("n", "<leader>e", function()
	require("vscode").action("workbench.view.explorer")
end, { desc = "Explorer" })
