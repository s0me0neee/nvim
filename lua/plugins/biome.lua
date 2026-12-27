-- Biome CLI for formatting and linting; biome.json in this config is the fallback
-- not the language server: it races on startup and randomly drops lint rules
local filetypes = {
	"astro",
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
local config_names = { "biome.json", "biome.jsonc", ".biome.json", ".biome.jsonc" }
local fallback = vim.fn.stdpath("config") .. "/biome.json"

-- stop excludes $HOME itself, so dotfiles there don't count as a project config
local function find_up(names, dir)
	return vim.fs.find(names, { upward = true, path = dir, stop = vim.env.HOME, limit = math.huge })
end

local function format_args(_, ctx)
	local args = { "format", "--format-with-errors=true", "--stdin-file-path", "$FILENAME" }
	if #find_up(config_names, ctx.dirname) > 0 then
		return args
	end
	if #find_up({ ".editorconfig" }, ctx.dirname) > 0 then
		-- an external --config-path would hide the project's .editorconfig
		return vim.list_extend(args, { "--use-editorconfig=true", "--semicolons=as-needed" })
	end
	return vim.list_extend(args, { "--config-path", fallback })
end

-- projects set up for prettier keep prettier
local function pick_formatter(bufnr)
	local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr))
	local prettier_root = require("conform.formatters.prettier").cwd(nil, { dirname = dir })
	if #find_up(config_names, dir) == 0 and prettier_root and prettier_root ~= vim.env.HOME then
		return { "prettier", lsp_format = "never" }
	end
	return { "biome", lsp_format = "never" }
end

local function lint_cmd()
	local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(0))
	return vim.fs.find("node_modules/.bin/biome", { upward = true, path = dir })[1] or "biome"
end

local function lint_config_arg()
	local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(0))
	return #find_up(config_names, dir) == 0 and "--config-path=" .. fallback or "--colors=off"
end

local function parse_lint(output, bufnr)
	local ok, report = pcall(vim.json.decode, output, { luanil = { object = true } })
	if not ok or type(report) ~= "table" then
		return {}
	end
	-- biome columns count characters, nvim's count bytes
	local function to_pos(p)
		local line = vim.api.nvim_buf_get_lines(bufnr, p.line - 1, p.line, false)[1] or ""
		return p.line - 1, vim.str_byteindex(line, "utf-32", p.column - 1, false)
	end
	local severities = {
		error = vim.diagnostic.severity.ERROR,
		fatal = vim.diagnostic.severity.ERROR,
		warning = vim.diagnostic.severity.WARN,
		information = vim.diagnostic.severity.INFO,
		hint = vim.diagnostic.severity.HINT,
	}
	local diagnostics = {}
	for _, d in ipairs(report.diagnostics or {}) do
		local loc = d.location
		if loc and loc.start and loc["end"] and loc.start.line > 0 then
			local lnum, col = to_pos(loc.start)
			local end_lnum, end_col = to_pos(loc["end"])
			table.insert(diagnostics, {
				lnum = lnum,
				col = col,
				end_lnum = end_lnum,
				end_col = end_col,
				severity = severities[d.severity] or vim.diagnostic.severity.WARN,
				message = d.message,
				code = d.category,
				source = "biome",
			})
		end
	end
	return diagnostics
end

return {
	{
		"stevearc/conform.nvim",
		opts = function(_, opts)
			opts.formatters = opts.formatters or {}
			opts.formatters.biome = {
				args = format_args,
				-- biome looks for configs from its cwd, not the file
				cwd = function(_, ctx)
					return ctx.dirname
				end,
			}
			opts.formatters_by_ft = opts.formatters_by_ft or {}
			for _, ft in ipairs(filetypes) do
				opts.formatters_by_ft[ft] = pick_formatter
			end
		end,
	},
	{
		"mfussenegger/nvim-lint",
		opts = function(_, opts)
			opts.linters = opts.linters or {}
			opts.linters.biome = {
				cmd = lint_cmd,
				args = { "lint", "--reporter=json", "--max-diagnostics=none", lint_config_arg },
				stdin = false,
				stream = "stdout",
				ignore_exitcode = true,
				parser = parse_lint,
				condition = function(ctx)
					-- nvim-lint only takes a static cwd, so set it per run
					require("lint").linters.biome.cwd = ctx.dirname
					-- biome lints the file on disk, so skip unsaved edits
					return not vim.bo.modified and vim.uv.fs_stat(ctx.filename) ~= nil
				end,
			}
			opts.linters_by_ft = opts.linters_by_ft or {}
			for _, ft in ipairs(filetypes) do
				opts.linters_by_ft[ft] = { "biome" }
			end
		end,
	},
}
