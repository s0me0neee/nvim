-- camelCase/snake_case-aware w/e/b/ge that skip insignificant punctuation
-- Ex-command form (not a lua function) so dot-repeat works
return {
	"chrisgrieser/nvim-spider",
	vscode = true,
	opts = {},
	keys = {
		{ "w", "<cmd>lua require('spider').motion('w')<CR>", mode = { "n", "o", "x" }, desc = "Spider w" },
		{ "e", "<cmd>lua require('spider').motion('e')<CR>", mode = { "n", "o", "x" }, desc = "Spider e" },
		{ "b", "<cmd>lua require('spider').motion('b')<CR>", mode = { "n", "o", "x" }, desc = "Spider b" },
		{ "ge", "<cmd>lua require('spider').motion('ge')<CR>", mode = { "n", "o", "x" }, desc = "Spider ge" },
		-- keep vim's cw = "change to end of word" (spider's cw would act like dw)
		{
			"cw",
			function()
				-- same clipboard rule as keymaps.lua's c: only a named register keeps the changed text
				local reg = vim.v.register
				local blackhole = (reg == '"' or reg == "+" or reg == "*") and '"_' or ""
				return blackhole .. "c<cmd>lua require('spider').motion('e')<CR>"
			end,
			expr = true,
			desc = "Change to end of subword",
		},
	},
}
