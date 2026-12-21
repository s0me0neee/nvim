return {
	{
		"rachartier/tiny-inline-diagnostic.nvim",
		-- not VeryLazy: ty/ruff attach before it fires, and the plugin only hooks buffers on LspAttach
		event = "LspAttach",
		opts = {
			preset = "classic",
			transparent_bg = false,
			transparent_cursorline = true,
			disabled_ft = {},
			options = {
				show_source = { enabled = false, if_many = false },
				use_icons_from_diagnostic = false,
				set_arrow_to_diag_color = false,
				throttle = 20,
				softwrap = 30,
				-- display_count needs multilines.enabled
				add_messages = {
					messages = true,
					display_count = true,
					use_max_severity = false,
					show_multiple_glyphs = true,
				},
				multilines = {
					enabled = true,
					always_show = false,
					trim_whitespaces = false,
					tabstop = 4,
					severity = nil,
				},
				show_all_diags_on_cursorline = false,
				show_diags_only_under_cursor = false,
				show_related = { enabled = false, max_count = 3 },
				enable_on_insert = false,
				enable_on_select = false,
				overflow = { mode = "wrap", padding = 0 },
				break_line = { enabled = false, after = 30 },
				format = nil,
				virt_texts = { priority = 2048 },
				overwrite_events = nil,
				override_open_float = false,
			},
		},
	},
	{
		"neovim/nvim-lspconfig",
		opts = { diagnostics = { virtual_text = false } },
	},
}
