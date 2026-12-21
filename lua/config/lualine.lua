local opts = {
	options = {
		component_separators = "",
		section_separators = { left = "", right = "" },
		disabled_filetypes = { statusline = { "dashboard", "alpha", "starter" } },
	},

	sections = {
		-- lualine_a = { "mode" },
		lualine_a = {
			{
				"mode",
				fmt = function(str)
					local map = {
						["NORMAL"] = "通常",
						["INSERT"] = "挿入",
						["VISUAL"] = "視覚",
						["V-LINE"] = "行視覚",
						["V-BLOCK"] = "矩形視覚",
						["REPLACE"] = "置換",
						["COMMAND"] = "命令",
						["TERMINAL"] = "端末",
					}
					return map[str] or str
				end,
			},
		},

		lualine_b = {
			"branch",
			{
				"diagnostics",
				sources = { "nvim_diagnostic" },
				sections = { "error", "warn" },
			},
			{ "filename", path = 1, file_status = false },
			{
				function()
					return vim.bo.modified and "M" or (vim.bo.modifiable == false or vim.bo.readonly) and "R" or ""
				end,
				padding = { left = 0, right = 1 },
			},
			{
				"%w",
				cond = function()
					return vim.wo.previewwindow
				end,
			},
			{
				"%r",
				cond = function()
					return vim.bo.readonly
				end,
			},
			{
				"%q",
				cond = function()
					return vim.bo.buftype == "quickfix"
				end,
			},
		},

		lualine_c = {},

		lualine_x = {},

		lualine_y = {
			-- Search result: /pattern (current/total)
			{
				function()
					if vim.v.hlsearch == 0 then
						return ""
					end
					local last_search = vim.fn.getreg("/")
					if not last_search or last_search == "" then
						return ""
					end
					-- statusline would read % in the pattern as an item
					last_search = last_search:gsub("%%", "%%%%")
					-- recomputed on every redraw, so cap the time spent in big files
					local searchcount = vim.fn.searchcount({ recompute = 1, maxcount = 9999, timeout = 50 })
					if searchcount.incomplete == 1 then
						return last_search .. " (?/?)"
					end
					if searchcount.total == 0 then
						return last_search
					end
					local total = searchcount.incomplete == 2 and ">" .. searchcount.maxcount or searchcount.total
					return last_search .. " (" .. searchcount.current .. "/" .. total .. ")"
				end,
				-- color = { fg = "#ff9e64" }, -- auto theme will override this to match your scheme
			},
			function()
				local reg = vim.fn.reg_recording()
				return reg ~= "" and "Recording @" .. reg or ""
			end,
			"filetype",
		},

		lualine_z = {
			"%l:%c",
			"%p%%/%L",
		},
	},

	inactive_sections = {
		lualine_c = { "%f %y %m" },
		lualine_x = {},
	},
}

-- a string theme makes lualine reload its colors on every ColorScheme by itself
opts.options.theme = "auto"
require("lualine").setup(opts)

-- lualine's refresh events skip macro recording, so the indicator waited for a cursor move or its 1s timer
vim.api.nvim_create_autocmd({ "RecordingEnter", "RecordingLeave" }, {
	group = vim.api.nvim_create_augroup("lualine_macro", { clear = true }),
	callback = function()
		-- queued, so it renders after RecordingLeave returns and reg_recording() is cleared
		require("lualine").refresh({ place = { "statusline" } })
	end,
})
