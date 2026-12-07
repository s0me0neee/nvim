local function project_root(fname)
	return vim.fs.root(fname, { "Cargo.toml", "rust-project.json" })
end

-- returns true if the list changed
local function add_to_list(list, path)
	if vim.list_contains(list, path) then
		return false
	end
	table.insert(list, path)
	return true
end

-- rust-analyzer walks a detached file's whole parent dir (~20s in ~), so exclude its subdirs
local function exclude_subdirs(ra, fname)
	ra.files = ra.files or {}
	ra.files.exclude = ra.files.exclude or {}
	local dir = vim.fs.dirname(fname)
	local changed = false
	for name, kind in vim.fs.dir(dir) do
		if kind == "directory" then
			changed = add_to_list(ra.files.exclude, vim.fs.joinpath(dir, name)) or changed
		end
	end
	return changed
end

local function add_detached(ra, fname)
	ra.detachedFiles = ra.detachedFiles or {}
	local changed = add_to_list(ra.detachedFiles, fname)
	return exclude_subdirs(ra, fname) or changed
end

-- a detachedFiles change alone doesn't reload the workspace, so reload once rust-analyzer has pulled the new settings
local reload_armed = {}
local function reload_after_config_pull(client)
	if reload_armed[client.id] then
		return
	end
	reload_armed[client.id] = true
	local method = "workspace/configuration"
	local own = client.handlers[method]
	client.handlers[method] = function(...)
		client.handlers[method] = own
		reload_armed[client.id] = nil
		-- scheduled so the reload is sent after this request's response
		vim.schedule(function()
			-- a handler is required: without one Client:request errors before sending
			client:request("rust-analyzer/reloadWorkspace", nil, function() end)
		end)
		return (own or vim.lsp.handlers[method])(...)
	end
end

return {
	{
		"mrcjkb/rustaceanvim",
		init = function()
			-- rustaceanvim only sends detachedFiles for a nil root on a new client, so register each file here
			vim.api.nvim_create_autocmd("LspAttach", {
				group = vim.api.nvim_create_augroup("rust_detached_files", { clear = true }),
				pattern = "*.rs",
				callback = function(args)
					local client = vim.lsp.get_client_by_id(args.data.client_id)
					local fname = vim.api.nvim_buf_get_name(args.buf)
					-- a detached path that doesn't exist yet breaks workspace loading
					if not client or client.name ~= "rust-analyzer" or not vim.uv.fs_stat(fname) then
						return
					end
					local ra = client.settings["rust-analyzer"]
					local root = project_root(fname)
					local manifest = root and vim.fs.joinpath(root, "Cargo.toml")
					local changed = false
					if not root then
						changed = add_detached(ra, fname)
					-- with detached files active, rust-analyzer no longer discovers projects added later
					elseif ra.detachedFiles and vim.uv.fs_stat(manifest) then
						ra.linkedProjects = ra.linkedProjects or {}
						changed = add_to_list(ra.linkedProjects, manifest)
					end
					if changed then
						-- rustaceanvim refreshes hints only on the first ready status; re-arm it for this reload
						require("rustaceanvim.server_status").reset_client_state(client.id)
						reload_after_config_pull(client)
						client:notify("workspace/didChangeConfiguration", { settings = client.settings })
					end
				end,
			})
		end,
		opts = {
			tools = {
				-- Use plain `cargo test` for runnables instead of auto-switching to
				-- `cargo nextest run`, which strips --nocapture and hides test output.
				enable_nextest = false,
			},
			server = {
				-- an unsaved standalone file can't be a detached file yet, so start on first write instead
				auto_attach = function(bufnr)
					if vim.bo[bufnr].buftype ~= "" then
						return false
					end
					local fname = vim.api.nvim_buf_get_name(bufnr)
					if fname == "" then
						return false
					end
					if vim.uv.fs_stat(fname) or project_root(fname) then
						return true
					end
					vim.api.nvim_create_autocmd("BufWritePost", {
						buffer = bufnr,
						once = true,
						callback = function()
							require("rustaceanvim.lsp").start(bufnr)
						end,
					})
					return false
				end,
				-- nil for standalone files -> rustaceanvim's detached mode
				root_dir = project_root,
				settings = function(root, defaults)
					local server = require("rustaceanvim.config.server")
					local settings = server.load_rust_analyzer_settings(root, { default_settings = defaults })
					local fname = vim.api.nvim_buf_get_name(0)
					-- must be set at initialize or the first file flashes "Failed to discover workspace"
					if vim.uv.fs_stat(fname) and not project_root(fname) then
						add_detached(settings["rust-analyzer"], fname)
					end
					return settings
				end,
				default_settings = {
					["rust-analyzer"] = {
						cargo = { features = "all" },
						hover = { actions = { references = { enable = true } } },
						completion = { callable = { snippets = "add_parentheses" } },
					},
				},
			},
		},
	},
}
