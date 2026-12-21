-- JS/TS formatting and linting through Bun's built-in `bun fmt` / `bun lint`
local fmt_filetypes = {
	"css",
	"scss",
	"graphql",
	"javascript",
	"javascriptreact",
	"json",
	"jsonc",
	"svelte",
	"typescript",
	"typescriptreact",
	"vue",
}
local lint_filetypes = { "javascript", "javascriptreact", "typescript", "typescriptreact" }

-- bun fmt honours prettier/oxfmt configs, bunfig.toml [fmt] and .editorconfig; --find-config-path only sees the first two
local function has_fmt_config(file)
	local dir = vim.fs.dirname(file)
	if vim.system({ "bun", "fmt", "--find-config-path", file }, { cwd = dir }):wait().code == 0 then
		return true
	end
	-- stop excludes $HOME itself, so a ~/.editorconfig doesn't count as a project config
	for _, path in
		ipairs(
			vim.fs.find(
				{ "bunfig.toml", ".editorconfig" },
				{ upward = true, path = dir, stop = vim.env.HOME, limit = math.huge }
			)
		)
	do
		if not path:match("bunfig%.toml$") then
			return true
		end
		local ok, lines = pcall(vim.fn.readfile, path)
		if ok and vim.iter(lines):any(function(l)
			return l:match("^%s*%[fmt%]")
		end) then
			return true
		end
	end
	return false
end

return {
	{
		"stevearc/conform.nvim",
		opts = function(_, opts)
			opts.formatters = opts.formatters or {}
			opts.formatters.bun_fmt = {
				command = "bun",
				stdin = true,
				args = function(_, ctx)
					local args = { "fmt", "--stdin-filepath", ctx.filename }
					-- outside a configured project keep the old biome fallback style: tabs, no semicolons
					if not has_fmt_config(ctx.filename) then
						vim.list_extend(args, { "--use-tabs", "--no-semi" })
					end
					return args
				end,
				cwd = function(_, ctx)
					return ctx.dirname
				end,
			}
			opts.formatters_by_ft = opts.formatters_by_ft or {}
			for _, ft in ipairs(fmt_filetypes) do
				opts.formatters_by_ft[ft] = { "bun_fmt" }
			end
		end,
	},
	{
		"mfussenegger/nvim-lint",
		opts = function(_, opts)
			local eslint = require("lint.linters.eslint")
			opts.linters = opts.linters or {}
			-- bun lint prints ESLint's JSON format, so eslint's parser reads it
			opts.linters.bun_lint = {
				cmd = "bun",
				args = {
					"lint",
					"--format",
					"json",
					"--stdin",
					"--stdin-filename",
					function()
						return vim.api.nvim_buf_get_name(0)
					end,
				},
				stdin = true,
				stream = "stdout",
				ignore_exitcode = true,
				parser = function(output, bufnr)
					local diagnostics = eslint.parser(output, bufnr)
					for _, d in ipairs(diagnostics) do
						d.source = "bun lint"
					end
					return diagnostics
				end,
			}
			opts.linters_by_ft = opts.linters_by_ft or {}
			for _, ft in ipairs(lint_filetypes) do
				opts.linters_by_ft[ft] = { "bun_lint" }
			end
		end,
	},
}
