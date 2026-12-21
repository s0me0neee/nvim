return {
	"L3MON4D3/LuaSnip",
	config = function(_, opts)
		require("luasnip").setup(opts)
		-- loads ~/.config/nvim/luasnippets/<filetype>.lua
		require("luasnip.loaders.from_lua").lazy_load()
		-- LazyVim's version probes expandability, which edits the buffer for postfix snippets: E565 inside <esc>'s expr map
		-- unlinking the current snippet is all stopping needs
		LazyVim.cmp.actions.snippet_stop = function()
			local ls = require("luasnip")
			if ls.in_snippet() then
				ls.unlink_current()
				return true
			end
		end
	end,
}
