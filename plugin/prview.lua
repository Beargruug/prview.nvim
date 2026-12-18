if vim.g.loaded_prview then
	return
end
vim.g.loaded_prview = true

vim.api.nvim_create_user_command("PR", function(o)
	require("prview").command(o.args)
end, {
	nargs = "?",
	desc = "Review GitHub pull requests in diffview",
	complete = function()
		return { "submit", "close", "refresh", "info", "help" }
	end,
})
