# prview.nvim

Review GitHub pull requests inside [diffview.nvim](https://github.com/sindrets/diffview.nvim).
Inspired by [pr.nvim](https://github.com/0xKitsune/pr.nvim).

`:PR 123` fetches `refs/pull/123/head` + the base branch, then opens
`DiffviewOpen <merge-base>..<head>`, which is the same diff GitHub shows. Existing review
threads show up as signs + end-of-line text. Pending comments stay local
(`stdpath("data")/prview/`) until you submit.

Requires: `gh` (authenticated), diffview.nvim, telescope.nvim (optional). The PR must belong
to the repo you're in (diffview needs the commits locally).

## Commands

| Command | |
|---|---|
| `:PR` | pick an open PR (telescope) |
| `:PR 123` / `:PR #123` / `:PR <url>` | open PR |
| `:PR submit` / `info` / `refresh` / `close` / `help` | |

## Keys (in the diff buffers)

| Key | |
|---|---|
| `x` | toggle file as viewed (synced with GitHub's "Viewed" checkbox; also in the file panel) |
| `c` | comment on line / visual range |
| `s` | suggestion on line / visual range (right side only) |
| `<CR>` | show comments on line; `r` reply, `e` edit pending, `d` delete pending |
| `]t` / `[t` | next / prev comment in file |
| `p` | PR description (`o` opens in browser) |
| `S` | submit review: Comment / Approve / Request changes (works with 0 pending comments) |
| `R` | reload comments |
| `Q` | close review |
| `?` | help |

Diffview's own keys keep working (`<tab>` next file, `]c` next hunk, ...).

Replies post immediately; new comments are batched into the review.

## Lua API

```lua
require("prview").get_status()
require("prview").add_comment({ path = "a.lua", line = 10, body = "..." , side = "RIGHT", start_line = 8 })
require("prview").list_pending_comments()
require("prview").submit_review({ event = "comment", body = "LGTM" }) -- approve | comment | request_changes
```
