return {
	{
		"neovim/nvim-lspconfig",
		opts = {
			servers = {
				["*"] = {
					keys = {
						{ "<c-k>", false, mode = "i" },
						{
							"<leader>ca",
							function()
								require("tiny-code-action").code_action()
							end,
							desc = "Code Action",
							mode = { "n", "x" },
							has = "codeAction",
						},
					},
				},
				tsc = {
					mason = false, -- use the TS 7 tsc already on PATH
					cmd = { "tsc", "--lsp", "--stdio" },
					-- lspconfig's root_dir blocks on `tsc --version` per project; this one only skips that check
					root_dir = function(bufnr, on_dir)
						local locks = { "package-lock.json", "yarn.lock", "pnpm-lock.yaml", "bun.lockb", "bun.lock" }
						local project_root = vim.fs.root(bufnr, { locks, { ".git" } })
						local deno_lock_root = vim.fs.root(bufnr, { "deno.lock" })
						local deno_root = vim.fs.root(bufnr, { "deno.json", "deno.jsonc" })
						-- a closer deno project belongs to denols
						if deno_lock_root and (not project_root or #deno_lock_root > #project_root) then
							return
						end
						if deno_root and (not project_root or #deno_root >= #project_root) then
							return
						end
						-- rooting at $HOME would have tsc watch everything under it
						local fallback = vim.fn.getcwd()
						if fallback == vim.env.HOME then
							fallback = vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr))
						end
						on_dir(project_root or fallback)
					end,
					-- tsc 7 only reads the js/ts, typescript, javascript and editor sections
					settings = {
						["js/ts"] = {
							inlayHints = {
								parameterNames = {
									enabled = "all",
									suppressWhenArgumentMatchesName = true,
								},
								parameterTypes = { enabled = true },
								variableTypes = { enabled = true },
								functionLikeReturnTypes = { enabled = false },
								enumMemberValues = { enabled = true },
							},
							referencesCodeLens = {
								enabled = true,
								showOnAllFunctions = true,
							},
							implementationsCodeLens = { enabled = true },
							preferences = { preferTypeOnlyAutoImports = true },
						},
					},
				},
				ty = {
					cmd = { "ty", "server" },
					mason = false,
					-- configurationFile overrides project config, so only set it when the project has none
					before_init = function(_, config)
						local found = vim.fs.find(function(name, dir)
							if name == "ty.toml" then
								return true
							end
							if name ~= "pyproject.toml" then
								return false
							end
							local ok, lines = pcall(vim.fn.readfile, dir .. "/" .. name)
							return ok
								and vim.iter(lines):any(function(l)
									return l:match("^%s*%[tool%.ty[%].]")
								end)
						end, {
							upward = true,
							path = config.root_dir or vim.fn.getcwd(),
							stop = vim.env.HOME,
						})
						if #found == 0 then
							-- mutate in place: client.settings shares this table
							config.settings.ty.configurationFile = vim.fn.stdpath("config") .. "/ty.toml"
						end
					end,
					settings = {
						ty = {
							inlayHints = {
								variableTypes = true,
								callArgumentNames = true,
							},
							completions = {
								completeFunctionParentheses = true,
							},
						},
					},
				},
				kotlin_lsp = {
					cmd = { "kotlin-lsp", "--stdio" },
					mason = false, -- brew's JetBrains/utils tap; Mason's registry pin is stale
				},
				lua_ls = {
					settings = {
						Lua = {
							hint = {
								enable = true,
								setType = true,
								paramType = true,
								paramName = "All",
								await = true,
								awaitPropagate = true,
							},
						},
					},
				},
			},
		},
	},
}
