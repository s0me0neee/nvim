return {
	{
		"tiagovla/tokyodark.nvim",
		lazy = true,
		opts = {
			transparent_background = false,
			-- default=true links survive `hi clear` and leak into every theme loaded after this one
			custom_highlights = function(highlights)
				return vim.tbl_map(function(hl)
					return vim.tbl_extend("force", hl, { default = false })
				end, highlights)
			end,
		},
	},
}
