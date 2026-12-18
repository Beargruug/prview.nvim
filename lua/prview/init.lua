-- prview: review GitHub pull requests inside diffview.nvim.
local gh = require("prview.gh")
local state = require("prview.state")
local ui = require("prview.ui")

local M = {}
local ns = vim.api.nvim_create_namespace("prview")

local function notify(msg, level)
	vim.notify("prview: " .. msg, level or vim.log.levels.INFO)
end

local function err(msg)
	notify(msg, vim.log.levels.ERROR)
	-- full text in :messages too (fidget may truncate multi-line notifications)
	vim.api.nvim_echo({ { "prview: " .. msg, "ErrorMsg" } }, true, {})
end

local function endpoint(fmt, ...)
	local r = state.review
	return ("repos/%s/%s/pulls/%d"):format(r.owner, r.repo, r.number) .. fmt:format(...)
end

---------------------------------------------------------------------------
-- diffview glue
---------------------------------------------------------------------------

local function review_view()
	local r = state.review
	if not (r and r.tabpage and vim.api.nvim_tabpage_is_valid(r.tabpage)) then
		return nil
	end
	local ok, lib = pcall(require, "diffview.lib")
	return ok and lib.tabpage_to_view(r.tabpage) or nil
end

--- Iterate the real (non-null) file windows of the review view: fn(win, path, side).
local function each_diff_win(fn)
	local view = review_view()
	local entry = view and view.panel.cur_file
	if not (entry and view.cur_layout) then
		return
	end
	for _, w in ipairs(view.cur_layout.windows) do
		local f = w.file
		if f and not f.nulled and f.bufnr and vim.api.nvim_buf_is_valid(f.bufnr) then
			if fn(w, entry.path, f.symbol == "a" and "LEFT" or "RIGHT") then
				return
			end
		end
	end
end

--- Where the cursor is: { path, side, bufnr, line } or nil outside a PR diff buffer.
local function cursor_ctx()
	local win, found = vim.api.nvim_get_current_win(), nil
	each_diff_win(function(w, path, side)
		if w.id == win then
			found = { path = path, side = side, bufnr = w.file.bufnr, line = vim.fn.line(".") }
			return true
		end
	end)
	if not found then
		err("cursor is not in a PR diff buffer")
	end
	return found
end

local function covers(item, line)
	return line >= (item.start_line or item.line) and line <= item.line
end

local function at(path, side, line)
	local r, threads, pending = state.review, {}, {}
	for _, t in ipairs(r.threads) do
		local c = t.root
		if c.path == path and (c.side or "RIGHT") == side and covers(c, line) then
			table.insert(threads, t)
		end
	end
	for _, p in ipairs(r.pending) do
		if p.path == path and p.side == side and covers(p, line) then
			table.insert(pending, p)
		end
	end
	return threads, pending
end

local function first_line(s)
	return (ui.split_lines(s)[1] or ""):sub(1, 80)
end

local function render_buf(buf, path, side)
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	local r = state.review
	local anchors = {} -- line -> { text chunks }

	local function mark_range(item, sign, hl)
		for l = item.start_line or item.line, item.line do
			pcall(vim.api.nvim_buf_set_extmark, buf, ns, l - 1, 0, { sign_text = sign, sign_hl_group = hl })
		end
	end

	for _, t in ipairs(r.threads) do
		local c = t.root
		if c.path == path and (c.side or "RIGHT") == side then
			mark_range(c, "┃", "DiagnosticInfo")
			local a = anchors[c.line] or {}
			anchors[c.line] = a
			local replies = #t.replies > 0 and (" (+%d)"):format(#t.replies) or ""
			table.insert(a, { ("  @%s: %s%s"):format(c.user.login, first_line(c.body), replies), "DiagnosticInfo" })
		end
	end
	for _, p in ipairs(r.pending) do
		if p.path == path and p.side == side then
			mark_range(p, "┃", "DiagnosticWarn")
			local a = anchors[p.line] or {}
			anchors[p.line] = a
			table.insert(a, { "  ✎ " .. first_line(p.body), "DiagnosticWarn" })
		end
	end

	for line, chunks in pairs(anchors) do
		pcall(vim.api.nvim_buf_set_extmark, buf, ns, line - 1, 0, {
			virt_text = chunks,
			virt_text_pos = "eol",
			sign_text = "💬",
		})
	end
end

local attach_keymaps -- forward decl

local function render()
	if not state.review then
		return
	end
	each_diff_win(function(w, path, side)
		render_buf(w.file.bufnr, path, side)
		attach_keymaps(w.file.bufnr)
		vim.wo[w.id].signcolumn = "yes"
	end)
end

---------------------------------------------------------------------------
-- actions
---------------------------------------------------------------------------

local function refresh_comments(cb)
	local r = state.review
	gh.api_list(endpoint("/comments"), r.cwd, function(e, comments)
		if e then
			return err(e)
		end
		r.threads = state.build_threads(comments)
		render()
		if cb then
			cb()
		end
	end)
end

local function add_pending(item)
	local r = state.review
	local sets = r.files[item.path]
	if sets == nil then
		return err(item.path .. " is not part of this PR")
	end
	if sets and not (sets[item.side][item.line] and sets[item.side][item.start_line or item.line]) then
		return err("GitHub only accepts comments on lines inside the diff hunks (changed lines + context)")
	end
	item.id = state.next_id()
	table.insert(r.pending, item)
	state.save()
	render()
	return item
end

--- Comment on the cursor line or the visual selection.
local function comment(suggest)
	local c = cursor_ctx()
	if not c then
		return
	end
	local l1, l2 = c.line, c.line
	local mode = vim.fn.mode()
	if mode == "v" or mode == "V" or mode == "\22" then
		l1, l2 = vim.fn.line("v"), vim.fn.line(".")
		if l1 > l2 then
			l1, l2 = l2, l1
		end
		vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
	end

	local opts = { title = ("Comment %s:%s%s (%s)"):format(c.path, l1, l1 ~= l2 and "-" .. l2 or "", c.side) }
	if suggest then
		if c.side ~= "RIGHT" then
			return err("suggestions only work on the new (right) side")
		end
		local code = vim.api.nvim_buf_get_lines(c.bufnr, l1 - 1, l2, false)
		opts.title = "Suggestion " .. opts.title:sub(9)
		opts.lines = vim.list_extend({ "```suggestion" }, code)
		table.insert(opts.lines, "```")
		opts.cursor = { 2, 0 }
	end

	ui.input(opts, function(text)
		add_pending({
			path = c.path,
			side = c.side,
			line = l2,
			start_line = l1 ~= l2 and l1 or nil,
			body = text,
		})
	end)
end

local function pick(items, prompt, format, cb)
	if #items == 1 then
		return cb(items[1])
	end
	vim.ui.select(items, { prompt = prompt, format_item = format }, function(choice)
		if choice then
			cb(choice)
		end
	end)
end

local function reply(threads)
	pick(threads, "Reply to thread", function(t)
		return ("@%s: %s"):format(t.root.user.login, first_line(t.root.body))
	end, function(t)
		ui.input({ title = "Reply to @" .. t.root.user.login }, function(text)
			gh.api_post(endpoint("/comments/%d/replies", t.root.id), { body = text }, state.review.cwd, function(e)
				if e then
					return err(e)
				end
				notify("reply posted")
				refresh_comments()
			end)
		end)
	end)
end

local function pending_label(p)
	return first_line(p.body)
end

local function edit_pending(list)
	pick(list, "Edit pending comment", pending_label, function(p)
		ui.input({ title = "Edit pending comment", lines = ui.split_lines(p.body), cursor = { 1, 0 } }, function(text)
			p.body = text
			state.save()
			render()
		end)
	end)
end

local function delete_pending(list)
	pick(list, "Delete pending comment", pending_label, function(p)
		local r = state.review
		for i, q in ipairs(r.pending) do
			if q.id == p.id then
				table.remove(r.pending, i)
				break
			end
		end
		state.save()
		render()
		notify("pending comment deleted")
	end)
end

local function date(c)
	return (c.created_at or ""):sub(1, 10)
end

local function open_thread()
	local c = cursor_ctx()
	if not c then
		return
	end
	local threads, pending = at(c.path, c.side, c.line)
	if #threads == 0 and #pending == 0 then
		return notify("no comments on this line")
	end

	local lines = {}
	local function add_body(prefix, body)
		for _, l in ipairs(ui.split_lines(body)) do
			table.insert(lines, prefix .. l)
		end
	end
	for i, t in ipairs(threads) do
		if i > 1 then
			vim.list_extend(lines, { "", "---", "" })
		end
		table.insert(lines, ("**@%s** · %s"):format(t.root.user.login, date(t.root)))
		add_body("", t.root.body)
		for _, rep in ipairs(t.replies) do
			vim.list_extend(lines, { "", ("> **@%s** · %s"):format(rep.user.login, date(rep)) })
			add_body("> ", rep.body)
		end
	end
	for i, p in ipairs(pending) do
		if i > 1 or #threads > 0 then
			vim.list_extend(lines, { "", "---", "" })
		end
		table.insert(lines, "**pending** (not submitted yet)")
		add_body("", p.body)
	end

	local footer = {}
	local maps = {}
	if #threads > 0 then
		table.insert(footer, "r reply")
		maps.r = function(close)
			close()
			reply(threads)
		end
	end
	if #pending > 0 then
		table.insert(footer, "e edit · d delete")
		maps.e = function(close)
			close()
			edit_pending(pending)
		end
		maps.d = function(close)
			close()
			delete_pending(pending)
		end
	end
	table.insert(footer, "q close")
	ui.show(("%s:%d"):format(c.path, c.line), lines, maps, table.concat(footer, " · "))
end

local function jump_thread(dir)
	local c = cursor_ctx()
	if not c then
		return
	end
	local r, lines = state.review, {}
	for _, t in ipairs(r.threads) do
		if t.root.path == c.path and (t.root.side or "RIGHT") == c.side then
			table.insert(lines, t.root.line)
		end
	end
	for _, p in ipairs(r.pending) do
		if p.path == c.path and p.side == c.side then
			table.insert(lines, p.line)
		end
	end
	table.sort(lines)
	local target
	if dir > 0 then
		for _, l in ipairs(lines) do
			if l > c.line then
				target = l
				break
			end
		end
	else
		for i = #lines, 1, -1 do
			if lines[i] < c.line then
				target = lines[i]
				break
			end
		end
	end
	if not target then
		return notify("no more comments in this file")
	end
	vim.api.nvim_win_set_cursor(0, { target, 0 })
	vim.cmd("normal! zz")
end

function M.info()
	local r = state.review
	if not r then
		return err("no active review")
	end
	local pr = r.pr
	local lines = {
		"# " .. pr.title,
		"",
		("**#%d** by @%s · %s%s · `%s` ← `%s`"):format(
			pr.number,
			pr.author.login,
			pr.state:lower(),
			pr.isDraft and " (draft)" or "",
			pr.baseRefName,
			pr.headRefName
		),
		pr.url,
		"",
	}
	vim.list_extend(lines, ui.split_lines(pr.body ~= "" and pr.body or "_No description._"))
	ui.show("PR #" .. pr.number, lines, {
		o = function()
			vim.ui.open(pr.url)
		end,
	}, "o open in browser · q close")
end

local EVENTS = { Comment = "COMMENT", Approve = "APPROVE", ["Request changes"] = "REQUEST_CHANGES" }

local ADD_THREAD = [[
mutation($review: ID!, $path: String!, $line: Int!, $side: DiffSide!, $startLine: Int, $startSide: DiffSide, $body: String!) {
  addPullRequestReviewThread(input: {
    pullRequestReviewId: $review, path: $path, body: $body,
    line: $line, side: $side, startLine: $startLine, startSide: $startSide
  }) { thread { id } }
}]]

local function submitted(event, n, cb)
	state.save()
	notify(("review submitted (%s, %d comments)"):format(event:lower(), n))
	refresh_comments()
	if cb then
		cb()
	end
end

--- GitHub allows one draft (PENDING) review per user per PR, e.g. one started
--- on github.com. If it exists, add our comments to it and submit it instead.
local function submit_into_draft(draft, event, body, cb)
	local r = state.review
	local queue = vim.list_slice(r.pending)
	local n = #queue

	local function next_comment()
		local p = table.remove(queue, 1)
		if not p then
			local payload = { event = event, body = body }
			return gh.api_post(endpoint("/reviews/%d/events", draft.id), payload, r.cwd, function(e)
				if e then
					return err(e)
				end
				submitted(event, n, cb)
			end)
		end
		local vars = { review = draft.node_id, path = p.path, line = p.line, side = p.side, body = p.body }
		if p.start_line then
			vars.startLine, vars.startSide = p.start_line, p.side
		end
		gh.graphql(ADD_THREAD, vars, r.cwd, function(e, res)
			e = e or (res.errors and res.errors[1] and res.errors[1].message)
			if e then
				state.save()
				return err(e)
			end
			-- now lives in the GitHub draft: drop locally so a retry won't duplicate it
			for i, q in ipairs(r.pending) do
				if q.id == p.id then
					table.remove(r.pending, i)
					break
				end
			end
			next_comment()
		end)
	end

	notify("adding to your existing draft review on GitHub…")
	next_comment()
end

--- Submit pending comments as one review. event: "approve" | "comment" | "request_changes".
function M.submit_review(opts, cb)
	local r = state.review
	if not r then
		return err("no active review")
	end
	local event, body = opts.event:upper(), opts.body or ""

	gh.gh_json({ "api", "user" }, r.cwd, function(e, me)
		if e then
			return err(e)
		end
		gh.api_list(endpoint("/reviews"), r.cwd, function(e2, reviews)
			if e2 then
				return err(e2)
			end
			for _, rv in ipairs(reviews) do
				if rv.state == "PENDING" and rv.user and rv.user.login == me.login then
					return submit_into_draft(rv, event, body, cb)
				end
			end

			local comments = {}
			for _, p in ipairs(r.pending) do
				table.insert(comments, {
					path = p.path,
					line = p.line,
					side = p.side,
					start_line = p.start_line,
					start_side = p.start_line and p.side or nil,
					body = p.body,
				})
			end
			local payload = { commit_id = r.head, event = event, body = body, comments = comments }
			gh.api_post(endpoint("/reviews"), payload, r.cwd, function(e3)
				if e3 then
					return err(e3)
				end
				r.pending = {}
				submitted(event, #comments, cb)
			end)
		end)
	end)
end

function M.submit()
	local r = state.review
	if not r then
		return err("no active review")
	end
	gh.gh_json({ "api", "user" }, r.cwd, function(e, me)
		if e then
			return err(e)
		end
		local own = me.login == r.pr.author.login
		local choices = own and { "Comment" } or { "Comment", "Approve", "Request changes" }
		local prompt = ("Submit review with %d pending comment(s)%s"):format(
			#r.pending,
			own and " (your own PR: GitHub only allows Comment)" or ""
		)
		vim.ui.select(choices, { prompt = prompt }, function(choice)
			if not choice then
				return
			end
			local event = EVENTS[choice]
			local optional = event == "APPROVE" or #r.pending > 0
			local title = choice .. ": review summary" .. (optional and " (optional)" or "")
			ui.input({ title = title, allow_empty = optional }, function(body)
				M.submit_review({ event = event, body = body })
			end)
		end)
	end)
end

---------------------------------------------------------------------------
-- viewed files (synced with GitHub's "Viewed" checkbox)
---------------------------------------------------------------------------

local function decorate_panel()
	local r, view = state.review, review_view()
	local p = view and view.panel
	if not (r and p and p.components and p.bufid and vim.api.nvim_buf_is_valid(p.bufid)) then
		return
	end
	if not vim.b[p.bufid].prview_attached then
		vim.b[p.bufid].prview_attached = true
		vim.keymap.set("n", "x", M.toggle_viewed, { buffer = p.bufid, nowait = true, desc = "prview: toggle viewed" })
	end
	vim.api.nvim_buf_clear_namespace(p.bufid, ns, 0, -1)
	local done, total = 0, 0
	for path in pairs(r.files) do
		total = total + 1
		done = done + (r.viewed[path] and 1 or 0)
	end

	local lines = vim.api.nvim_buf_get_lines(p.bufid, 0, -1, false)
	for l, text in ipairs(lines) do
		local comp = p.components.comp:get_comp_on_line(l)
		if comp and comp.name == "file" then
			local file = comp.context
			local viewed = r.viewed[file.path]
			-- tick (or blank, to keep names aligned) in front of every file
			vim.api.nvim_buf_set_extmark(p.bufid, ns, l - 1, 0, {
				virt_text = { viewed and { "✓ ", "DiagnosticOk" } or { "  ", "Normal" } },
				virt_text_pos = "inline",
			})
			-- dim viewed filenames
			local s = viewed and text:find(file.basename, 1, true)
			if s then
				vim.api.nvim_buf_set_extmark(p.bufid, ns, l - 1, s - 1, {
					end_col = s - 1 + #file.basename,
					hl_group = "Comment",
					priority = 200,
				})
			end
		elseif comp and comp.name == "title" and text:match("^Changes") then
			vim.api.nvim_buf_set_extmark(p.bufid, ns, l - 1, 0, {
				virt_text = { { ("  %d/%d viewed"):format(done, total), done == total and "DiagnosticOk" or "Comment" } },
				virt_text_pos = "eol",
			})
		end
	end
end

local function viewed_count()
	local r, n = state.review, 0
	for path in pairs(r.files) do
		if r.viewed[path] then
			n = n + 1
		end
	end
	return n, vim.tbl_count(r.files)
end

local VIEWED_QUERY = [[
query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      id
      files(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { path viewerViewedState }
      }
    }
  }
}]]

local function load_viewed()
	local r = state.review
	local vars = { owner = r.owner, repo = r.repo, number = r.number }
	gh.graphql(VIEWED_QUERY, vars, r.cwd, function(e, pages)
		if e then
			return err(e)
		end
		r.viewed = {}
		for _, page in ipairs(pages) do
			local pr = page.data.repository.pullRequest
			r.pr_id = pr.id
			for _, f in ipairs(pr.files.nodes) do
				if f.viewerViewedState == "VIEWED" then
					r.viewed[f.path] = true
				end
			end
		end
		decorate_panel()
	end, true)
end

--- Toggle "viewed" for the file under the cursor (diff buffer or file panel).
function M.toggle_viewed()
	local r, view = state.review, review_view()
	if not (r and view) then
		return err("no active review")
	end
	if not r.pr_id then
		return err("viewed state still loading")
	end
	local in_panel = view.panel:is_focused()
	local entry = in_panel and view.panel:get_item_at_cursor() or view.panel.cur_file
	if not (entry and entry.path) then
		return
	end
	local path = entry.path
	local now = not r.viewed[path]
	r.viewed[path] = now or nil
	decorate_panel()
	local done, total = viewed_count()
	notify(("%s %s (%d/%d viewed)"):format(now and "✓" or "✗", path, done, total))

	-- Marked as viewed from inside the diff: open the next unviewed file.
	if now and not in_panel then
		local files = view.panel:ordered_file_list()
		local idx = 1
		for i, f in ipairs(files) do
			if f == entry then
				idx = i
				break
			end
		end
		local next_file
		for k = 1, #files - 1 do
			local f = files[(idx - 1 + k) % #files + 1] -- search forward, wrapping around
			if not r.viewed[f.path] then
				next_file = f
				break
			end
		end
		if next_file then
			view:set_file(next_file, true, true)
		elseif done == total then
			notify("all files viewed — press S to submit")
		end
	end

	local mutation = now and "markFileAsViewed" or "unmarkFileAsViewed"
	local q = ("mutation($id: ID!, $path: String!) { %s(input: {pullRequestId: $id, path: $path}) { clientMutationId } }"):format(
		mutation
	)
	gh.graphql(q, { id = r.pr_id, path = path }, r.cwd, function(e)
		if e then
			r.viewed[path] = (not now) or nil -- roll back
			decorate_panel()
			err(e)
		end
	end)
end

local function hook_panel()
	local view = review_view()
	if not view then
		return
	end
	local p = view.panel
	local orig = p.redraw
	p.redraw = function(self, ...)
		orig(self, ...)
		decorate_panel()
	end
end

function M.help()
	ui.show("prview keys", {
		"`x`        toggle file as viewed (also works in the file panel)",
		"`c`        comment on line / visual selection",
		"`s`        suggestion on line / visual selection",
		"`<CR>`     open comments on this line (r reply · e edit · d delete)",
		"`]t` `[t`  next / prev comment in file",
		"`p`        PR description",
		"`S`        submit review",
		"`R`        reload comments from GitHub",
		"`Q`        close review (pending comments are kept)",
		"",
		"Diffview keys still work: `<tab>`/`<s-tab>` files, `]c`/`[c` hunks, `<leader>e` file panel.",
	})
end

function M.refresh()
	if not state.review then
		return err("no active review")
	end
	refresh_comments(function()
		notify("comments reloaded")
	end)
end

attach_keymaps = function(buf)
	if vim.b[buf].prview_attached then
		return
	end
	vim.b[buf].prview_attached = true
	local function map(mode, lhs, fn, desc)
		vim.keymap.set(mode, lhs, fn, { buffer = buf, nowait = true, desc = "prview: " .. desc })
	end
	map({ "n", "x" }, "c", function()
		comment(false)
	end, "comment")
	map({ "n", "x" }, "s", function()
		comment(true)
	end, "suggestion")
	map("n", "<CR>", open_thread, "open comments")
	map("n", "]t", function()
		jump_thread(1)
	end, "next comment")
	map("n", "[t", function()
		jump_thread(-1)
	end, "prev comment")
	map("n", "x", M.toggle_viewed, "toggle viewed")
	map("n", "p", M.info, "PR description")
	map("n", "S", M.submit, "submit review")
	map("n", "R", M.refresh, "reload comments")
	map("n", "Q", M.close, "close review")
	map("n", "?", M.help, "help")
end

---------------------------------------------------------------------------
-- open / close
---------------------------------------------------------------------------

local function git_root()
	local out = vim.fn.systemlist({ "git", "rev-parse", "--show-toplevel" })
	return vim.v.shell_error == 0 and out[1] or nil
end

--- Remote whose URL points at owner/repo, falling back to origin.
local function find_remote(cwd, owner, repo)
	local needle = ("[:/]%s/%s%%.?g?i?t?$"):format(vim.pesc(owner), vim.pesc(repo)):lower()
	for _, line in ipairs(vim.fn.systemlist({ "git", "-C", cwd, "remote", "-v" })) do
		local name, url = line:match("^(%S+)%s+(%S+)")
		if url and url:lower():find(needle) then
			return name
		end
	end
	return "origin"
end

function M.close()
	local r = state.review
	if not r then
		return
	end
	state.save()
	state.review = nil
	if r.tabpage and vim.api.nvim_tabpage_is_valid(r.tabpage) then
		vim.api.nvim_set_current_tabpage(r.tabpage)
		vim.cmd("DiffviewClose")
	end
	if #r.pending > 0 then
		notify(("%d pending comment(s) saved for #%d"):format(#r.pending, r.number))
	end
end

function M.open(number)
	local cwd = git_root()
	if not cwd then
		return err("not inside a git repository")
	end
	M.setup()
	if state.review then
		M.close()
	end
	notify(("loading PR #%d…"):format(number))

	local fields = "number,title,body,author,url,state,isDraft,baseRefName,headRefName,baseRefOid,headRefOid"
	gh.gh_json({ "pr", "view", tostring(number), "--json", fields }, cwd, function(e, pr)
		if e then
			return err(e)
		end
		local owner, repo = pr.url:match("github%.com/([^/]+)/([^/]+)/pull/")
		local remote = find_remote(cwd, owner, repo)
		local fetch = { "fetch", "--no-tags", "-q", remote, ("refs/pull/%d/head"):format(number), pr.baseRefName }

		gh.git(fetch, cwd, function(e2)
			if e2 then
				return err(e2)
			end
			gh.git({ "merge-base", pr.baseRefOid, pr.headRefOid }, cwd, function(e3, base)
				if e3 then
					return err(e3)
				end
				local r = {
					owner = owner,
					repo = repo,
					number = number,
					pr = pr,
					cwd = cwd,
					base = base,
					head = pr.headRefOid,
					files = {},
					threads = {},
					viewed = {},
				}
				local ep = ("repos/%s/%s/pulls/%d"):format(owner, repo, number)
				gh.api_list(ep .. "/files", cwd, function(e4, files)
					if e4 then
						return err(e4)
					end
					for _, f in ipairs(files) do
						r.files[f.filename] = state.commentable_lines(f.patch)
					end
					r.pending = state.load_pending(r)
					state.review = r
					vim.cmd(("DiffviewOpen %s..%s"):format(base, r.head))
					r.tabpage = vim.api.nvim_get_current_tabpage()
					hook_panel()
					load_viewed()
					local msg = ("#%d %s — press ? for keys"):format(number, pr.title)
					if #r.pending > 0 then
						msg = msg .. (" (%d pending comments restored)"):format(#r.pending)
					end
					notify(msg)
					refresh_comments()
				end)
			end)
		end)
	end)
end

--- PR picker (telescope if available, vim.ui.select otherwise).
function M.pick()
	local cwd = git_root()
	if not cwd then
		return err("not inside a git repository")
	end
	local fields = "number,title,author,headRefName,isDraft,reviewDecision"
	gh.gh_json({ "pr", "list", "--limit", "100", "--json", fields }, cwd, function(e, prs)
		if e then
			return err(e)
		end
		if #prs == 0 then
			return notify("no open PRs")
		end
		local function fmt(pr)
			local status = (pr.reviewDecision or ""):lower():gsub("_", " ")
			return ("#%-5d %s  @%s%s%s"):format(
				pr.number,
				pr.title,
				pr.author.login,
				pr.isDraft and "  [draft]" or "",
				status ~= "" and ("  [%s]"):format(status) or ""
			)
		end

		local ok = pcall(require, "telescope")
		if not ok then
			return vim.ui.select(prs, { prompt = "Pull requests", format_item = fmt }, function(pr)
				if pr then
					M.open(pr.number)
				end
			end)
		end

		local actions = require("telescope.actions")
		local action_state = require("telescope.actions.state")
		require("telescope.pickers")
			.new({}, {
				prompt_title = "Pull requests",
				finder = require("telescope.finders").new_table({
					results = prs,
					entry_maker = function(pr)
						local s = fmt(pr)
						return { value = pr, display = s, ordinal = s }
					end,
				}),
				sorter = require("telescope.config").values.generic_sorter({}),
				attach_mappings = function(bufnr)
					actions.select_default:replace(function()
						local entry = action_state.get_selected_entry()
						actions.close(bufnr)
						if entry then
							M.open(entry.value.number)
						end
					end)
					return true
				end,
			})
			:find()
	end)
end

---------------------------------------------------------------------------
-- programmatic API (handy for AI tools / RPC)
---------------------------------------------------------------------------

function M.get_status()
	local r = state.review
	if not r then
		return { active = false }
	end
	return {
		active = true,
		pr_number = r.number,
		owner = r.owner,
		repo = r.repo,
		files = vim.tbl_keys(r.files),
		pending = #r.pending,
	}
end

--- { path, line, body, side? = "RIGHT", start_line? }
function M.add_comment(opts)
	if not state.review then
		return err("no active review")
	end
	return add_pending({
		path = opts.path,
		line = opts.line,
		start_line = opts.start_line,
		side = opts.side or "RIGHT",
		body = opts.body,
	})
end

function M.list_pending_comments()
	return state.review and vim.deepcopy(state.review.pending) or {}
end

---------------------------------------------------------------------------
-- setup
---------------------------------------------------------------------------

function M.command(args)
	local a = vim.trim(args or "")
	if a == "" then
		return M.pick()
	end
	local sub = {
		submit = M.submit,
		close = M.close,
		refresh = M.refresh,
		info = M.info,
		help = M.help,
	}
	if sub[a] then
		return sub[a]()
	end
	local n = tonumber(a:match("^#?(%d+)$") or a:match("/pull/(%d+)"))
	if not n then
		return err("usage: :PR [number|url|submit|close|refresh|info|help]")
	end
	M.open(n)
end

local did_setup = false
function M.setup()
	if did_setup then
		return
	end
	did_setup = true
	local group = vim.api.nvim_create_augroup("prview", { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = { "DiffviewDiffBufWinEnter", "DiffviewViewPostLayout" },
		callback = function()
			vim.schedule(render)
		end,
	})
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = "DiffviewViewClosed",
		callback = function()
			local r = state.review
			if r and not (r.tabpage and vim.api.nvim_tabpage_is_valid(r.tabpage)) then
				state.save()
				state.review = nil
			end
		end,
	})
end

return M
