-- Holds the active review and persists pending comments to disk.
local M = {}

---@class prview.Pending
---@field id integer local id
---@field path string
---@field line integer
---@field side "LEFT"|"RIGHT"
---@field start_line? integer
---@field body string

---@class prview.Review
---@field owner string
---@field repo string
---@field number integer
---@field pr table      gh pr view JSON
---@field cwd string    git toplevel
---@field base string   merge-base sha
---@field head string   head sha
---@field files table<string, {LEFT: table<integer, true>, RIGHT: table<integer, true>}|false>
---@field threads table[] { root = comment, replies = comment[] }
---@field pending prview.Pending[]
---@field tabpage? integer diffview tab

---@type prview.Review?
M.review = nil

local function store_path(r)
	local dir = vim.fn.stdpath("data") .. "/prview"
	vim.fn.mkdir(dir, "p")
	return ("%s/%s_%s_%d.json"):format(dir, r.owner, r.repo, r.number)
end

function M.load_pending(r)
	local f = io.open(store_path(r), "r")
	if not f then
		return {}
	end
	local ok, data = pcall(vim.json.decode, f:read("*a"))
	f:close()
	return (ok and type(data) == "table") and data or {}
end

function M.save()
	local r = M.review
	if not r then
		return
	end
	local path = store_path(r)
	if #r.pending == 0 then
		os.remove(path)
		return
	end
	local f = assert(io.open(path, "w"))
	f:write(vim.json.encode(r.pending))
	f:close()
end

function M.next_id()
	local max = 0
	for _, p in ipairs(M.review.pending) do
		max = math.max(max, p.id)
	end
	return max + 1
end

--- Lines GitHub accepts comments on, per side, parsed from a unified diff patch.
--- Returns false when there is no patch (binary / too large): skip validation then.
function M.commentable_lines(patch)
	if not patch then
		return false
	end
	local sets = { LEFT = {}, RIGHT = {} }
	local old, new
	for line in (patch .. "\n"):gmatch("(.-)\n") do
		local o, n = line:match("^@@ %-(%d+),?%d* %+(%d+),?%d* @@")
		if o then
			old, new = tonumber(o), tonumber(n)
		elseif old then
			local c = line:sub(1, 1)
			if c == " " then
				sets.LEFT[old], sets.RIGHT[new] = true, true
				old, new = old + 1, new + 1
			elseif c == "-" then
				sets.LEFT[old] = true
				old = old + 1
			elseif c == "+" then
				sets.RIGHT[new] = true
				new = new + 1
			end
		end
	end
	return sets
end

--- Group REST review comments into threads, dropping outdated ones (line == nil).
function M.build_threads(comments)
	local roots, by_id = {}, {}
	table.sort(comments, function(a, b)
		return a.created_at < b.created_at
	end)
	for _, c in ipairs(comments) do
		if not c.in_reply_to_id then
			local t = { root = c, replies = {} }
			by_id[c.id] = t
			if c.line ~= nil then
				table.insert(roots, t)
			end
		end
	end
	for _, c in ipairs(comments) do
		local t = c.in_reply_to_id and by_id[c.in_reply_to_id]
		if t then
			table.insert(t.replies, c)
		end
	end
	return roots
end

return M
