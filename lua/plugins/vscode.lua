-- VS Code already auto-closes pairs and comments code natively
if not vim.g.vscode then
	return {}
end

return {
	{ "nvim-mini/mini.pairs", enabled = false },
	{ "folke/ts-comments.nvim", enabled = false },
}
