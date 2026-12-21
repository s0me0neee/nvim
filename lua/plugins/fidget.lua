return {
	{
		"j-hui/fidget.nvim",
		-- loads with the first LSP; flcc's require("fidget.progress") loads it earlier when needed
		event = "LspAttach",
		opts = {},
	},
	{
		"folke/noice.nvim",
		opts = {
			-- fidget shows LSP progress; two spinners for the same event is noise
			lsp = { progress = { enabled = false } },
		},
	},
}
