-- minuet trims the prefix by chars, so its start shifts every keystroke, and DeepSeek's
-- cache hits nothing once the prompt start moves. Back it up to a line that only moves
-- every 16 lines; the extra lines are mostly cache hits.
local function stable_prefix(prefix)
	local row, col = unpack(vim.api.nvim_win_get_cursor(0))
	local first = row - 1 - select(2, prefix:gsub("\n", ""))
	if first <= 0 then
		return prefix
	end
	local start = math.floor(first / 16) * 16
	local lines = vim.api.nvim_buf_get_lines(0, start, row - 1, false)
	lines[#lines + 1] = vim.api.nvim_get_current_line():sub(1, col)
	return table.concat(lines, "\n")
end

-- Source code only: minuet's default prompt prepends language and indentation comments.
local function fim_prompt(prefix)
	return stable_prefix(prefix)
end

-- Qwen2.5-Coder uses its own FIM tokens, in prefix -> suffix -> middle order.
local function qwen_fim_prompt(before, after)
	return "<|fim_prefix|>" .. before .. "<|fim_suffix|>" .. after .. "<|fim_middle|>"
end

return {
	"milanglacier/minuet-ai.nvim",
	dependencies = { "nvim-lua/plenary.nvim" },
	enabled = false,
	opts = {
		-- DeepSeek latency is flat from 1000 to 4000 chars; this only bounds tokens.
		-- Keep local completions fast and local; 2000 chars made the 3B model slower and more easily distracted.
		context_window = 1000,
		-- DeepSeek never caches the suffix, so a short one raises the hit rate.
		context_ratio = 0.85,
		-- Minuet fires one request per completion; there's no prev/next key to
		-- cycle them anyway.
		n_completions = 1,
		-- The default 1000ms throttle skips the request after you stop typing if
		-- one was sent less than a second earlier, leaving an old suggestion.
		throttle = 25,
		-- Measured vs 300: typed text already shown as ghost text 33->74% (py), 20->34% (lua),
		-- same cache-miss tokens; 150 adds ~6 points at ~3.5x the misses, 75 hits timeouts.
		-- Local model: 100ms was the best speed/quality compromise; 200ms added a visible pause.
		debounce = 100,
		add_single_line_entry = true,
		-- Only auto-trigger in normal, editable editor buffers. This excludes terminal,
		-- help, quickfix, prompt/picker input, nofile/scratch, and other UI buffers.
		enable_predicates = {
			function()
				local buf = vim.api.nvim_get_current_buf()
				return vim.api.nvim_buf_is_valid(buf)
					and vim.bo[buf].buftype == ""
					and vim.bo[buf].modifiable
					and vim.fn.win_gettype() == ""
			end,
		},
		-- Switch between "codestral" and "openai_fim_compatible" (DeepSeek) to compare.
		-- Minuet's default is 3s; a cold Ollama load plus inference exceeds that.
		request_timeout = 30,
		provider = "openai_fim_compatible",
		provider_options = {
			-- codestral = {
			-- 	api_key = "CODESTRAL_API_KEY",
			-- 	end_point = "https://codestral.mistral.ai/v1/fim/completions",
			-- 	model = "codestral-latest",
			-- 	template = { prompt = fim_prompt },
			-- 	optional = { max_tokens = 64, top_p = 0.7 },
			-- },
			-- Local Ollama (`brew services start ollama`), tested 2026-12-11: no faster than
			-- DeepSeek on an M3 and far less accurate. api_key = "TERM", name = "Ollama",
			-- end_point = "http://localhost:11434/v1/completions", model = "qwen2.5-coder:1.5b-base-q8_0".
			-- FLCC bridge is disabled for now; keep Mellum 4B via Ollama as the provider.
			-- To re-enable FLCC Java later: end_point = "http://127.0.0.1:8016/v1/completions",
			-- model = "auto", and uncomment the filetype transform below.
			openai_fim_compatible = {
				api_key = "TERM",
				name = "Mellum-4b-DPO (Ollama)",
				end_point = "http://127.0.0.1:11434/v1/completions",
				model = "mellum4-dpo-compact",
				stream = false,
				template = {
					prompt = function(before)
						return before
					end,
					-- Leave `suffix` enabled: Ollama's template inserts
					-- <|fim_prefix|>, <|fim_suffix|> and <|fim_middle|>.
				},
				-- FLCC bridge needs the filetype; Ollama/Mellum does not:
				-- transform = {
				-- 	function(req)
				-- 		req.body.filetype = vim.bo.filetype
				-- 		return req
				-- 	end,
				-- },
				optional = {
					max_tokens = 32,
					temperature = 0,
					top_p = 0.9,
					-- Single line only: stop at the first newline, not just a blank line.
					stop = { "\n", "<|im_end|>" },
				},
			},
			-- Previous DeepSeek provider, kept for easy switching:
			-- openai_fim_compatible = {
			-- 	api_key = "DEEPSEEK_API_KEY",
			-- 	name = "deepseek",
			-- 	end_point = "https://api.deepseek.com/beta/completions",
			-- 	model = "deepseek-flash",
			-- 	stream = false,
			-- 	template = { prompt = fim_prompt },
			-- 	optional = { max_tokens = 64, top_p = 0.7 },
			-- },
		},

		virtualtext = {
			auto_trigger_ft = { "*" },
			show_on_completion_menu = true,
			-- No keys here: minuet's mappings swallow <Tab> when nothing is shown, so
			-- accepting goes through blink's <Tab> chain via ai_accept below.
			keymap = {
				accept = nil,
				accept_line = nil,
				accept_n_lines = nil,
				prev = nil,
				next = nil,
				dismiss = nil,
			},
		},
	},
	config = function(_, opts)
		require("minuet").setup(opts)

		-- <Tab> accepts the ghost text's current line; with none shown, blink falls back to a plain Tab.
		LazyVim.cmp.actions.ai_accept = function()
			local vt = require("minuet.virtualtext").action
			if vt.is_visible() then
				LazyVim.create_undo()
				vt.accept_line()
				return true
			end
		end

		-- <S-Tab> keeps only nvim's default snippet back-jump, so it never inserts a Tab.
		vim.keymap.set("i", "<S-Tab>", function()
			if vim.snippet.active({ direction = -1 }) then
				vim.snippet.jump(-1)
			end
		end, { desc = "Snippet jump back" })

		-- Let minuet cancel the previous request (its default). Keeping stale jobs
		-- alive behind Ollama's single slot caused queueing and inflated p95.

		local backend = require("minuet.backends." .. opts.provider)
		local complete = backend.complete
		local seq, shown, latest = 0, 0, nil
		backend.complete = function(context, callback)
			seq = seq + 1
			local id = seq
			latest = callback
			local buf = vim.api.nvim_get_current_buf()
			local row, col = unpack(vim.api.nvim_win_get_cursor(0))
			local before = vim.api.nvim_get_current_line():sub(1, col)
			complete(context, function(data)
				if id <= shown or vim.fn.mode() ~= "i" then
					return -- a newer response is already on screen, or we left insert
				end
				local now_row, now_col = unpack(vim.api.nvim_win_get_cursor(0))
				if vim.api.nvim_get_current_buf() ~= buf or now_row ~= row or now_col < col then
					return
				end
				local now = vim.api.nvim_get_current_line():sub(1, now_col)
				if now:sub(1, col) ~= before then
					return
				end
				local typed = now:sub(col + 1)
				local kept = {}
				for _, item in ipairs(data or {}) do
					if item:sub(1, #typed) == typed and #item > #typed then
						kept[#kept + 1] = item:sub(#typed + 1)
					end
				end
				if #kept > 0 then
					shown = id
					latest(kept)
				end
			end)
		end
	end,
}
