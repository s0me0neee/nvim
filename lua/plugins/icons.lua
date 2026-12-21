return {
	-- the real devicons; LazyVim otherwise ships mini.icons and mocks this module
	{
		"nvim-tree/nvim-web-devicons",
		lazy = true,
		opts = {},
	},
	-- disabling mini.icons drops LazyVim's devicons preload mock and makes snacks/trouble take their devicons branch
	{ "nvim-mini/mini.icons", enabled = false },
}
