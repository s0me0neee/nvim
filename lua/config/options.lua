-- Default options that are always set: https://github.com/LazyVim/LazyVim/blob/main/lua/lazyvim/config/options.lua
vim.opt.tabstop = 4
vim.opt.shiftwidth = 4
vim.opt.softtabstop = 4
vim.opt.swapfile = false
-- highlight only the current line number, not the whole line
vim.opt.cursorline = true
vim.opt.cursorlineopt = "number"
vim.opt.scrolloff = 3
vim.opt.background = "dark"

vim.g.lazyvim_python_lsp = "ty"
vim.g.lazyvim_ts_lsp = "tsc"
-- copilot as inline ghost text, not a blink menu entry
vim.g.ai_cmp = false

-- launcher-started nvim lacks zshrc's PATH, and the TS 7 tsc lives in bun's bin
local bun_bin = vim.fn.expand("~/.bun/bin")
if not vim.env.PATH:find(bun_bin, 1, true) then
	vim.env.PATH = bun_bin .. ":" .. vim.env.PATH
end

-- without win32yank, nvim pastes via Get-Clipboard, whose CRLF output leaves ^M on every line;
-- strip the CRs, and write raw UTF-8 so non-ASCII text skips the console codepage
if vim.fn.has("win32") == 1 and vim.g.clipboard == nil and vim.fn.executable("win32yank.exe") == 0 then
	local paste = {
		"powershell",
		"-NoProfile",
		"-NoLogo",
		"-Command",
		"$b = [Text.Encoding]::UTF8.GetBytes(([string](Get-Clipboard -Raw)).Replace([string][char]13, '')); "
			.. "[Console]::OpenStandardOutput().Write($b, 0, $b.Length)",
	}
	vim.g.clipboard = {
		name = "clip (no CR)",
		copy = { ["+"] = { "clip" }, ["*"] = { "clip" } },
		paste = { ["+"] = paste, ["*"] = paste },
		cache_enabled = 0,
	}
end

--require("vim._core.ui2").enable({})

if vim.g.neovide then
	vim.keymap.set("v", "<D-c>", '"+y') -- Copy
	vim.keymap.set("n", "<D-v>", '"+P') -- Paste normal mode
	vim.keymap.set("v", "<D-v>", '"+P') -- Paste visual mode
	vim.keymap.set("c", "<D-v>", "<C-R>+") -- Paste command mode
	vim.keymap.set("i", "<D-v>", "<C-R>+") -- Paste insert mode
	vim.keymap.set("t", "<D-v>", '<C-\\><C-n>"+Pi', { noremap = true })
	vim.o.guifont = "Maple Mono NF CN:h16.5:w1.5"
	vim.g.neovide_opacity = 1
	vim.g.neovide_scale_factor = 1.0
	vim.g.neovide_normal_opacity = 0.5
	vim.g.neovide_window_blurred = false
	vim.g.neovide_padding_top = 3
	vim.o.linespace = 6
	-- linespace is grid-wide; the braille dashboard art needs it at 0 to stay contiguous
	local neovide = vim.api.nvim_create_augroup("neovide_options", { clear = true })
	vim.api.nvim_create_autocmd({ "FileType", "BufEnter" }, {
		group = neovide,
		callback = function()
			vim.o.linespace = vim.bo.filetype == "snacks_dashboard" and 0 or 6
		end,
	})
	-- Neovide blends Normal's bg at neovide_normal_opacity even when cleared, so make it a neutral black (transparent.lua excludes Normal)
	vim.api.nvim_create_autocmd("User", {
		group = neovide,
		pattern = "TransparentClear",
		callback = function()
			local normal = vim.api.nvim_get_hl(0, { name = "Normal" })
			normal.bg = 0x000000
			vim.api.nvim_set_hl(0, "Normal", normal)
		end,
	})
	-- noice draws the cmdline; needs Neovide >= 0.17.2 or the statusline stretches into the bottom gap
	vim.o.cmdheight = 0
	vim.g.neovide_show_border = false
	-- acrylic floats: Neovide blurs what's behind any float with winblend > 0 and tints it with NormalFloat's bg
	vim.o.winblend = 25
	vim.o.pumblend = 25
	vim.g.neovide_floating_blur_amount_x = 8
	vim.g.neovide_floating_blur_amount_y = 8
	vim.g.neovide_floating_shadow = true
	vim.g.neovide_floating_z_height = 6
	vim.g.neovide_light_angle_degrees = 45
	vim.g.neovide_light_radius = 5
	vim.g.neovide_floating_corner_radius = 0.4
	vim.g.neovide_macos_simple_fullscreen = false
	-- the see-through title bar draws the title over the grid; a blank title hides it
	vim.o.title = true
	vim.o.titlestring = " "
end

-- set here, before plugins load, so it applies before the first LSP attach
vim.lsp.config("harper_ls", {
	filetypes = { "markdown" },
	-- harper errors on every configuration request without a settings object
	settings = { ["harper-ls"] = {} },
})
