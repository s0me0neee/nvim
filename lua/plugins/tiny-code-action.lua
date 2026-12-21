-- the plugin's snacks picker re-resolves the action on confirm (jdtls then returns broken edits)
-- and lets <CR> close the picker mid-preview (snacks then errors on the missing preview)
local resolving = false

local function preview(ctx)
	-- the picker may have closed while the preview's LSP resolve blocked
	if not ctx or not ctx.picker or ctx.picker.closed then
		return false
	end
	local win = ctx.win
	if type(win) ~= "number" or not vim.api.nvim_win_is_valid(win) then
		return false
	end
	local previewer = require("tiny-code-action.previewers.snacks").term_previewer({
		bufnr = ctx.picker:filter().current_buf,
		cwd = vim.fn.getcwd(),
	})
	-- jdtls prompts mid-resolve (organize imports); nvim-jdtls's prompt takes over the picker window and closes it
	local blocked
	local handlers = vim.lsp.handlers
	local client_command = handlers["workspace/executeClientCommand"]
	handlers["workspace/executeClientCommand"] = function(_, params)
		blocked = params and params.command or "client command"
		return nil, vim.lsp.rpc_response_error(vim.lsp.protocol.ErrorCodes.RequestCancelled, "previewing")
	end
	resolving = true
	local ok, ret = pcall(previewer, ctx)
	resolving = false
	handlers["workspace/executeClientCommand"] = client_command
	if blocked then
		-- drop the half-resolved action so confirm resolves again and the prompt runs then
		ctx.item._resolved_action = nil
		if ctx.picker.closed or not vim.api.nvim_win_is_valid(win) then
			return false
		end
		ctx.preview:reset()
		ctx.preview:minimal()
		ctx.preview:set_lines({
			"No preview: the server needs your input to resolve this action.",
			"It will ask after you confirm.",
			"",
			"(" .. blocked .. ")",
		})
		return true
	end
	if not ok then
		if
			ctx.picker.closed
			or not vim.api.nvim_win_is_valid(win)
			or tostring(ret):find("Window is not valid", 1, true)
		then
			return false
		end
		error(ret)
	end
	return ret
end

local function confirm(picker, item)
	-- <CR> during the preview's blocking resolve runs inside it; retry once that resolve is cached
	if resolving then
		vim.defer_fn(function()
			confirm(picker, item)
		end, 20)
		return
	end
	local bufnr = picker:filter().current_buf
	picker:close()
	local client = item and vim.lsp.get_client_by_id(item.client_id)
	if not client then
		return
	end
	require("tiny-code-action.pickers.snacks").apply_action(
		item.action,
		client,
		item.context,
		bufnr,
		item._resolved_action
	)
end

return {
	"rachartier/tiny-code-action.nvim",
	dependencies = { "folke/snacks.nvim" },
	event = "LspAttach",
	opts = {
		backend = "delta",
		picker = {
			"snacks",
			-- custom opts replace the plugin's snacks defaults, so keep its layout
			opts = { layout = "vertical", preview = preview, confirm = confirm },
		},
	},
}
