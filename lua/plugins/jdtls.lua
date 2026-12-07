return {
	"mfussenegger/nvim-jdtls",
	opts = {
		root_dir = function(path)
			-- vim.filetype.get_option (used by nvim-dap) fires FileType on an unnamed scratch buffer
			if path == "" then
				return nil
			end
			local root = vim.fs.root(path, vim.lsp.config.jdtls.root_markers) or vim.fs.dirname(path)
			-- rooting at $HOME makes jdtls crawl everything
			return root ~= vim.env.HOME and root or vim.fn.stdpath("cache") .. "/jdtls/no-project"
		end,
		settings = {
			java = {
				contentProvider = { preferred = "fernflower" },
				inlayHints = {
					variableTypes = { enabled = true },
					parameterTypes = { enabled = true },
				},
				completion = {
					guessMethodArguments = "off",
					chain = { enabled = true },
				},
				compile = { nullAnalysis = { mode = "automatic" } },
				implementationCodeLens = "all",
				symbols = { includeSourceMethodDeclarations = true },
				format = {
					settings = {
						url = vim.fn.stdpath("config") .. "/java-format.xml",
						profile = "nvim",
					},
				},
				configuration = {
					updateBuildConfiguration = "automatic",
					-- folders without a build file compile against the default runtime, not jdtls's own JVM
					runtimes = {
						{
							name = "JavaSE-21",
							path = "/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home",
							default = true,
						},
					},
				},
			},
		},
	},
}
