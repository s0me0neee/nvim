-- Auto-loaded by LazyVim (lazyvim.config.init).

require("config.term-jump").setup()

local function hl_bg(group)
	local hl = vim.api.nvim_get_hl(0, { name = group, link = false })
	return not hl.reverse and hl.bg or nil
end

local function rgb(c)
	return bit.rshift(c, 16), bit.band(bit.rshift(c, 8), 0xff), bit.band(c, 0xff)
end

-- a candidate equal to the menu bg (lackluster's CursorLine == Pmenu) would hide the selection
local function dark_bg(group, menu_bg)
	local bg = hl_bg(group)
	if not bg or bg == menu_bg then
		return nil
	end
	local r, g, b = rgb(bg)
	return (0.299 * r + 0.587 * g + 0.114 * b) / 255 < 0.35 and bg or nil
end

local function mix(a, b, t)
	local ar, ag, ab = rgb(a)
	local br, bg, bb = rgb(b)
	local function ch(x, y)
		return math.floor(x + (y - x) * t + 0.5)
	end
	return ch(ar, br) * 0x10000 + ch(ag, bg) * 0x100 + ch(ab, bb)
end

-- reversed or bright selections swap/wash out the per-token label colors, so use a plain dark bg
local function blink_selection()
	local menu_bg = hl_bg("Pmenu")
	local bg = dark_bg("PmenuSel", menu_bg) or dark_bg("Visual", menu_bg) or dark_bg("CursorLine", menu_bg)
	-- only bright candidates left: tint the menu bg toward the theme's selection color instead
	local bright = hl_bg("PmenuSel") or hl_bg("Visual")
	if not bg and menu_bg and bright then
		bg = mix(menu_bg, bright, 0.2)
	end
	vim.api.nvim_set_hl(0, "BlinkCmpMenuSelection", { bg = bg })
end
blink_selection()
vim.api.nvim_create_autocmd("ColorScheme", {
	group = vim.api.nvim_create_augroup("blink_selection", { clear = true }),
	callback = blink_selection,
})

-- same group name as LazyVim's so this replaces its yank highlight instead of stacking on it
vim.api.nvim_create_autocmd("TextYankPost", {
	group = vim.api.nvim_create_augroup("lazyvim_highlight_yank", { clear = true }),
	callback = function()
		vim.hl.on_yank({ timeout = 500, higroup = "IncSearch" })
	end,
})

vim.api.nvim_create_autocmd("FileType", {
	group = vim.api.nvim_create_augroup("indent_spaces4", { clear = true }),
	pattern = { "nim", "mermaid" },
	callback = function()
		vim.bo.expandtab = true
		vim.bo.shiftwidth = 4
		vim.bo.tabstop = 4
		vim.bo.softtabstop = 0
	end,
})

vim.api.nvim_create_autocmd("FileType", {
	group = vim.api.nvim_create_augroup("rust_keys", { clear = true }),
	pattern = "rust",
	callback = function()
		-- rustaceanvim isn't loaded in VS Code; rust-analyzer's extension covers these there
		if vim.g.vscode then
			return
		end
		vim.keymap.set("n", "<leader>r", function()
			vim.cmd.RustLsp({ "runnables", bang = false })
		end, { buffer = true, desc = " Rust runnables" })
		vim.keymap.set("n", "<leader>ck", function()
			vim.cmd.RustLsp({ "hover", "actions" })
		end, { buffer = true, desc = " Rust hover actions" })
		vim.keymap.set("n", "<leader>cx", function()
			vim.cmd.RustLsp("expandMacro")
		end, { buffer = true, desc = " Expand macro" })
	end,
})

-- true when every signature in the strings has an empty "()" right after `label`
local function takes_no_params(label, texts)
	local found = false
	for _, s in ipairs(texts) do
		if type(s) == "string" then
			local init = 1
			while true do
				local b, e = s:find(label, init, true)
				if not b then
					break
				end
				init = e + 1
				-- "strip" inside "rstrip()" isn't this function
				if b == 1 or not s:sub(b - 1, b - 1):match("[%w_$]") then
					local after = s:sub(e + 1):gsub("^%b<>", ""):gsub("^%b[]", "")
					if after:match("^%(%)") then
						found = true
					elseif after:match("^%(") then
						return false
					end
				end
			end
			-- ty describes some callables without their name: "(..) -> R", "Overload[() -> A, () -> B]"
			if not s:find(label, 1, true) then
				for args in s:gmatch("(%b())%s*%->") do
					if args ~= "()" then
						return false
					end
					found = true
				end
			end
		end
	end
	return found
end

-- blink's auto-brackets leave the cursor inside "()" even when the function takes no params
vim.api.nvim_create_autocmd("User", {
	group = vim.api.nvim_create_augroup("blink_skip_empty_parens", { clear = true }),
	pattern = "BlinkCmpAccept",
	callback = function(ev)
		local item = ev.data.item
		if not item or (item.kind ~= 2 and item.kind ~= 3 and item.kind ~= 4) then
			return
		end
		-- event data is a stripped copy; the menu still holds the original with its resolved signature
		local ok, menu = pcall(require, "blink.cmp.completion.windows.menu")
		for _, it in ipairs(ok and menu.items or {}) do
			if
				it.label == item.label
				and it.kind == item.kind
				and it.client_id == item.client_id
				and it.sortText == item.sortText
			then
				item = it
				break
			end
		end
		local texts = {
			-- tsc only has the signature after resolve, which colorful-menu-ext did for on-screen rows
			require("colorful-menu-ext.resolve").detail(item) or item.detail,
			vim.tbl_get(item, "labelDetails", "description"),
			vim.tbl_get(item, "labelDetails", "detail"),
		}
		if not takes_no_params(item.label, texts) then
			return
		end
		local col = vim.api.nvim_win_get_cursor(0)[2]
		if vim.api.nvim_get_current_line():sub(col - 1, col) ~= "()" then
			return
		end
		-- blink steps into the parens with queued <C-g>U<Left> keys; queue a <Right> after them
		local right = vim.api.nvim_replace_termcodes("<C-g>U<Right>", true, true, true)
		vim.api.nvim_feedkeys(right, "n", false)
	end,
})

-- force-kill LSP clients on exit: a rust-analyzer busy indexing misses the graceful window and outlives nvim
vim.api.nvim_create_autocmd("VimLeavePre", {
	group = vim.api.nvim_create_augroup("lsp_force_exit", { clear = true }),
	callback = function()
		for _, client in ipairs(vim.lsp.get_clients()) do
			client:stop(true)
		end
	end,
})
