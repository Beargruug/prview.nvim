-- Floating windows: a markdown editor for comments and a read-only viewer.
local M = {}

local function float(buf, title, footer, height, enter)
	local width = math.min(100, vim.o.columns - 8)
	height = math.max(3, math.min(height, vim.o.lines - 8))
	return vim.api.nvim_open_win(buf, enter ~= false, {
		relative = "editor",
		row = math.floor((vim.o.lines - height) / 2) - 1,
		col = math.floor((vim.o.columns - width) / 2),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " " .. title .. " ",
		title_pos = "center",
		footer = footer and (" " .. footer .. " ") or nil,
		footer_pos = footer and "center" or nil,
	})
end

local function close(win)
	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_win_close(win, true)
	end
end

--- Markdown editor. Calls on_submit(text) with non-empty text.
---@param opts { title: string, lines?: string[], cursor?: integer[], allow_empty?: boolean }
function M.input(opts, on_submit)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].filetype = "markdown"
	vim.bo[buf].bufhidden = "wipe"
	local prefill = opts.lines and #opts.lines > 0
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.lines or { "" })
	local win = float(buf, opts.title, "<CR>/<C-s> submit · q cancel", 12)
	vim.wo[win].wrap = true

	local function submit()
		local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
		vim.cmd.stopinsert()
		close(win)
		if text ~= "" or opts.allow_empty then
			on_submit(text)
		end
	end
	local function cancel()
		vim.cmd.stopinsert()
		close(win)
	end

	local o = { buffer = buf, nowait = true }
	vim.keymap.set("n", "<CR>", submit, o)
	vim.keymap.set({ "n", "i" }, "<C-s>", submit, o)
	vim.keymap.set("n", "q", cancel, o)
	vim.keymap.set("n", "<Esc>", cancel, o)

	if opts.cursor then
		vim.api.nvim_win_set_cursor(win, opts.cursor)
	elseif not prefill then
		vim.cmd.startinsert()
	end
end

--- Read-only markdown viewer. `maps` is { [lhs] = fn(close) }.
function M.show(title, lines, maps, footer)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = "markdown"
	local win = float(buf, title, footer or "q close", #lines + 1)
	vim.wo[win].wrap = true
	vim.wo[win].conceallevel = 2

	local function c()
		close(win)
	end
	local o = { buffer = buf, nowait = true }
	vim.keymap.set("n", "q", c, o)
	vim.keymap.set("n", "<Esc>", c, o)
	for lhs, fn in pairs(maps or {}) do
		vim.keymap.set("n", lhs, function()
			fn(c)
		end, o)
	end
	return buf, win
end

function M.split_lines(s)
	return vim.split((s or ""):gsub("\r", ""), "\n", { plain = true })
end

return M
