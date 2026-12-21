return {
	"xzbdmw/colorful-menu.nvim",
	config = function()
		require("colorful-menu").setup({
			ls = {
				lua_ls = { arguments_hl = "@comment" },
				gopls = {
					align_type_to_right = true,
					add_colon_before_type = false,
					preserve_type_when_truncate = true,
				},
				ts_ls = { extra_info_hl = "@comment" },
				vtsls = { extra_info_hl = "@comment" },
				-- tsc and ty are rendered by lua/colorful-menu-ext, which reads these
				tsc = {
					extra_info_hl = "@comment",
					-- auto-import module on the right edge, like rust-analyzer
					align_type_to_right = true,
					-- resolve on-screen functions to show their params
					resolve_signatures = true,
				},
				ty = {
					extra_info_hl = "@comment",
					align_type_to_right = true,
				},
				["rust-analyzer"] = {
					extra_info_hl = "@comment",
					align_type_to_right = true,
					preserve_type_when_truncate = true,
				},
				clangd = {
					extra_info_hl = "@comment",
					align_type_to_right = true,
					import_dot_hl = "@comment",
					preserve_type_when_truncate = true,
				},
				zls = { align_type_to_right = true },
				roslyn = { extra_info_hl = "@comment" },
				dartls = { extra_info_hl = "@comment" },
				basedpyright = { extra_info_hl = "@comment" },
				pylsp = { extra_info_hl = "@comment", arguments_hl = "@comment" },
				fallback = true,
				fallback_extra_info_hl = "@comment",
			},
			fallback_highlight = "@variable",
		})
	end,
}
