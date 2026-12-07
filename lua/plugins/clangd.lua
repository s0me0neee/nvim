local style = vim.fn.stdpath("config") .. "/.clang-format"

return {
	{
		"neovim/nvim-lspconfig",
		opts = {
			servers = {
				clangd = {
					-- applies only without compile_commands.json; Apple clangd ignores ~/.config/clangd
					init_options = { fallbackFlags = { "-std=c23", "-Wall", "-Wextra" } },
				},
			},
		},
	},
	{
		"stevearc/conform.nvim",
		opts = {
			formatters = {
				["clang-format"] = {
					-- clang-format isn't on PATH; Xcode CLT ships it behind xcrun
					command = "xcrun",
					prepend_args = function(_, ctx)
						local names = { ".clang-format", "_clang-format" }
						local found = vim.fs.find(names, { upward = true, path = ctx.dirname, stop = vim.env.HOME })
						-- no project style (stop excludes $HOME itself) -> use the nvim config's copy
						return #found == 0 and { "clang-format", "--style=file:" .. style } or { "clang-format" }
					end,
				},
			},
			formatters_by_ft = {
				c = { "clang-format" },
				cpp = { "clang-format" },
				objc = { "clang-format" },
				objcpp = { "clang-format" },
				cuda = { "clang-format" },
			},
		},
	},
}
