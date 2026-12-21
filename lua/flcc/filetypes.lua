-- nvim filetype -> flcc.json language key; side-effect free so callers can check a buffer without starting the server.
-- the cpp bundle is JetBrains' objectivec model, so it covers C and objc too
return {
	java = "java",
	python = "python",
	rust = "rust",
	cpp = "cpp",
	c = "cpp",
	cuda = "cpp",
	objc = "cpp",
	objcpp = "cpp",
	javascript = "javascript",
	javascriptreact = "javascriptreact",
	typescript = "typescript",
	typescriptreact = "typescriptreact",
	go = "go",
}
