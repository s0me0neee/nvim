return {
	"L3MON4D3/LuaSnip",
	config = function(_, opts)
		require("luasnip").setup(opts)
		-- loads ~/.config/nvim/luasnippets/<filetype>.lua
		require("luasnip.loaders.from_lua").lazy_load()
		-- LazyVim's snippet_stop asks LuaSnip whether anything is expandable, and
		-- resolving a treesitter postfix snippet briefly edits the buffer to parse
		-- the node. <esc> is an expr mapping, so that edit is textlocked (E565).
		-- Stopping only needs to unlink the snippet the cursor already sits in.
		LazyVim.cmp.actions.snippet_stop = function()
			local ls = require("luasnip")
			if ls.in_snippet() then
				ls.unlink_current()
				return true
			end
		end
	end,
}
