return {
	"slugbyte/lackluster.nvim",
	lazy = true,
	init = function()
		-- lackluster never runs `hi clear`, so groups it doesn't define would keep the previous theme's colors
		vim.api.nvim_create_autocmd("ColorSchemePre", {
			pattern = "lackluster*",
			command = "hi clear",
		})
	end,
}
