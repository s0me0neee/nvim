-- snacks 2.32.0: a preview update scheduled before the picker closed errors on the nil picker.preview; make it a no-op
return {
	{
		"folke/snacks.nvim",
		init = function()
			local function patch()
				local ok, picker = pcall(require, "snacks.picker.core.picker")
				if not ok or picker.__preview_nil_guard then
					return
				end
				picker.__preview_nil_guard = true

				local update_titles = picker.update_titles
				picker.update_titles = function(self, ...)
					if self.closed or not self.preview then
						return
					end
					return update_titles(self, ...)
				end

				local show_preview = picker.show_preview
				picker.show_preview = function(self, ...)
					if self.closed or not self.preview then
						return
					end
					return show_preview(self, ...)
				end
			end

			-- snacks.nvim is loaded at startup by LazyVim; patch once the UI is up.
			vim.api.nvim_create_autocmd("User", {
				pattern = "VeryLazy",
				once = true,
				group = vim.api.nvim_create_augroup("SnacksPreviewGuard", { clear = true }),
				callback = patch,
			})
		end,
	},
}
