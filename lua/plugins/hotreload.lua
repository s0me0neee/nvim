-- external edits reload without a FocusGained; drop on nvim 0.13, which has this in core (nvim/autoread.lua)
return {
	"diogo464/hotreload.nvim",
	event = "VeryLazy",
	opts = {},
}
