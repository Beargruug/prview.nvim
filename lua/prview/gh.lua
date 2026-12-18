-- Thin async wrappers around the `gh` and `git` CLIs.
-- Every callback runs on the main loop (vim.schedule'd), with (err, result).
local M = {}

M.log_path = vim.fn.stdpath("log") .. "/prview.log"

local function log_failure(cmd, opts, res)
	local f = io.open(M.log_path, "a")
	if not f then
		return
	end
	f:write(("==== %s  exit=%d  cwd=%s\n"):format(os.date("%Y-%m-%d %H:%M:%S"), res.code, opts.cwd or ""))
	f:write("cmd:    " .. table.concat(cmd, " "):gsub("\n", " ") .. "\n")
	if opts.stdin then
		f:write("stdin:  " .. opts.stdin .. "\n")
	end
	f:write("stderr: " .. (res.stderr or "") .. "\n")
	f:write("stdout: " .. (res.stdout or "") .. "\n\n")
	f:close()
end

local function run(cmd, opts, cb)
	opts = opts or {}
	vim.system(cmd, { text = true, cwd = opts.cwd, stdin = opts.stdin }, function(res)
		vim.schedule(function()
			if res.code ~= 0 then
				log_failure(cmd, opts, res)
				local msg = vim.trim(res.stderr or "")
				-- `gh api` puts GitHub's error body (the useful part) on stdout
				local ok, body = pcall(vim.json.decode, res.stdout or "")
				if ok and type(body) == "table" then
					local details = { body.message }
					for _, e in ipairs(type(body.errors) == "table" and body.errors or {}) do
						table.insert(details, type(e) == "table" and (e.message or vim.inspect(e)) or tostring(e))
					end
					msg = msg .. "\n" .. table.concat(details, "\n")
				elseif vim.trim(res.stdout or "") ~= "" then
					msg = msg .. "\n" .. vim.trim(res.stdout)
				end
				cb(("%s failed: %s"):format(cmd[1] .. " " .. (cmd[2] or ""), msg))
			else
				cb(nil, res.stdout)
			end
		end)
	end)
end

local function decode(cb)
	return function(err, out)
		if err then
			return cb(err)
		end
		local ok, data = pcall(vim.json.decode, out, { luanil = { object = true, array = true } })
		if not ok then
			return cb("could not parse JSON: " .. tostring(data))
		end
		cb(nil, data)
	end
end

function M.git(args, cwd, cb)
	run(vim.list_extend({ "git" }, args), { cwd = cwd }, function(err, out)
		cb(err, out and vim.trim(out))
	end)
end

function M.gh_json(args, cwd, cb)
	run(vim.list_extend({ "gh" }, args), { cwd = cwd }, decode(cb))
end

--- GET a REST endpoint, following pagination, returning one flat list.
function M.api_list(endpoint, cwd, cb)
	run({ "gh", "api", "--paginate", "--slurp", endpoint }, { cwd = cwd }, decode(function(err, pages)
		if err then
			return cb(err)
		end
		local all = {}
		for _, page in ipairs(pages) do
			vim.list_extend(all, page)
		end
		cb(nil, all)
	end))
end

--- GraphQL query/mutation. With paginate=true the query must take `$endCursor`
--- and results come back as a list of pages.
function M.graphql(query, vars, cwd, cb, paginate)
	local cmd = { "gh", "api", "graphql", "-f", "query=" .. query }
	if paginate then
		vim.list_extend(cmd, { "--paginate", "--slurp" })
	end
	for k, v in pairs(vars) do
		vim.list_extend(cmd, { type(v) == "number" and "-F" or "-f", k .. "=" .. tostring(v) })
	end
	run(cmd, { cwd = cwd }, decode(cb))
end

--- POST a JSON payload to a REST endpoint.
function M.api_post(endpoint, payload, cwd, cb)
	run(
		{ "gh", "api", "--method", "POST", endpoint, "--input", "-" },
		{ cwd = cwd, stdin = vim.json.encode(payload) },
		decode(cb)
	)
end

return M
