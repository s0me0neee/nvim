local cm = require("colorful-menu")
local utils = require("colorful-menu.utils")
local Kind = cm.Kind

local M = {}

local DOT = "•"
local ARROW = " -> "

-- Apple's libc++ marks pointers with clang nullability qualifiers; noise in a one-line signature
local function strip_nullability(s)
	for _, q in ipairs({ "_Nonnull", "_Nullable", "_Null_unspecified" }) do
		s = s:gsub("%s*%f[%w_]" .. q .. "%f[^%w_]", "")
	end
	return s
end

-- cut params rather than the return type when the row is too wide
local function fit(head, sig, tail)
	local max = utils.max_width()
	if not max or max <= 0 then
		return sig
	end
	local over = vim.fn.strdisplaywidth(head .. sig .. tail) - max
	local keep = vim.fn.strchars(sig) - over - 2
	if over <= 0 or keep < 1 then
		return sig
	end
	return vim.fn.strcharpart(sig, 0, keep) .. "…)"
end

local function shift(hls, by, len, out)
	for _, hl in ipairs(hls) do
		local s, e = math.max(hl.range[1], 0), math.min(hl.range[2], len)
		if s < e then
			table.insert(out, { hl[1], range = { s + by, e + by } })
		end
	end
end

-- clangd's "From <header>" doc line, right-aligned like colorful-menu's clangd renderer
local function append_header(item, result, o)
	local doc = vim.tbl_get(item, "documentation", "value")
	if type(doc) ~= "string" or not vim.startswith(doc, "From ") then
		return
	end
	if vim.fn.strdisplaywidth(result.text) >= utils.max_width() then
		return
	end
	local path = (vim.trim(doc:match("^[^\r\n]*")):sub(6):gsub("^`(.*)`$", "%1"))
	local space = o.align_type_to_right and utils.align_spaces_bell(result.text, path) or "  "
	local start = #result.text + #space
	result.text = result.text .. space .. path
	table.insert(result.highlights, { o.extra_info_hl, range = { start, #result.text } })
end

-- "name(params) -> ret" like the rust/ty/tsc rows; everything else goes to colorful-menu
---@return CMHighlights?
function M.render(item, ls, o)
	local kind = item.kind
	if type(item.detail) ~= "string" or not (kind == Kind.Function or kind == Kind.Method) then
		return nil
	end
	local label = item.label
	-- clangd pads labels where the header-insertion dot would go; keep it so rows line up
	local prefix = vim.startswith(label, DOT) and DOT or label:match("^%s*")
	local name = label:sub(#prefix + 1)
	local ret = strip_nullability((item.detail:gsub("\n", " ")))
	local sig = strip_nullability(vim.tbl_get(item, "labelDetails", "detail") or "")
	sig = fit(prefix .. name, sig, ARROW .. ret)

	local head = name .. sig
	local head_hl = utils.highlight_range("void " .. head .. ";", ls, 5, 5 + #head)
	local ret_hl = utils.highlight_range(ret .. " x;", ls, 0, #ret)

	local result = { text = prefix .. head .. ARROW .. ret, highlights = {} }
	if prefix == DOT then
		table.insert(result.highlights, { o.import_dot_hl, range = { 0, #DOT } })
	end
	shift(head_hl.highlights, #prefix, #head, result.highlights)
	local arrow_at = #prefix + #head
	table.insert(result.highlights, { "@operator", range = { arrow_at + 1, arrow_at + 3 } })
	shift(ret_hl.highlights, arrow_at + #ARROW, #ret, result.highlights)
	if o.extra_info_hl ~= false then
		append_header(item, result, o)
	end
	return result
end

return M
