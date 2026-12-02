# revue.nvim

Branch-scoped review layer for [codediff.nvim](https://github.com/esmuellert/codediff.nvim) and [fugitive](https://github.com/tpope/vim-fugitive). Comment inline on a diff or note any file in the repository, then send all comments to [sidekick.nvim](https://github.com/folke/sidekick.nvim) with one key.

![Commenting on a codediff hunk and a line range, inserting a file reference, browsing past comments in the popup, then sending both comments to the sidekick agent pane](assets/demo.gif)

## Requirements

- Neovim >= 0.10
- [codediff.nvim](https://github.com/esmuellert/codediff.nvim) and/or [vim-fugitive](https://github.com/tpope/vim-fugitive)
- [sidekick.nvim](https://github.com/folke/sidekick.nvim) (send only)

## Install

```lua
{
  "ruicsh/revue.nvim",
  dependencies = {
    { "esmuellert/codediff.nvim", optional = true },
    { "tpope/vim-fugitive", optional = true },
    { "folke/sidekick.nvim", optional = true },
  },
  event = "VeryLazy",
  opts = {},
}
```

Load the plugin before opening a review surface (`VeryLazy` or `lazy = false`); review keys are buffer-local to the diff and status buffers. revue.nvim follows the current codediff tab. sidekick.nvim loads on demand and is only needed to send.

## Review surfaces

| Surface                       | Positions come from                                |
| ----------------------------- | -------------------------------------------------- |
| codediff diff (both layouts)  | the codediff lifecycle: window → side, path → file |
| fugitive `:Git` status buffer | the buffer text: `@@` headers and sigils           |
| any file buffer (`:Revue note`) | the cursor line, anchored through edits          |

A fugitive status buffer renders git: file entries, section headings, and, after `>` expands a hunk, the unified diff. A hunk-line comment is stored as the *file* line and side from the `@@ -a,b +c,d @@` header. A file-entry comment is file-level (line 0). A comment in a collapsed hunk shows a count until expanded.

The status buffer is rebuilt whenever the index changes; marks are re-derived after every rebuild and on expand/collapse.

Staged and unstaged are separate scopes: the same line appears in both with different content, so they are two comments. The scope is part of the sent location (`src/api.ts:12 (staged)`), so the agent reads the index, not the working tree.

codediff panes that do not show the working tree get the same treatment: `staged`, `commit:abc1234`, `rev:abc1234..def5678`, `conflict:2`. A working-tree diff stays unscoped.

`:Revue note` in any file buffer of the repository adds a note on the cursor line without opening a diff. Notes are working-tree line comments, so a note and a working-tree diff comment on the same line are one comment. The note is anchored to its line with an extmark: inserting or deleting lines above it moves the note, and `:write` records the new line number. Running the command on a line that already has a note edits it. Notes show up in `[n`/`]n`, the comment list, and the send payload like any other comment.

## Options

```lua
opts = {
  sidekick = {
    -- sidekick tool that receives the comments; nil = sidekick's current tool
    tool = "claude",
  },
  -- Mute the "comment added" style messages and warnings. Errors still show,
  -- so a failed send is never silent.
  silent = false,
  -- Past comment texts offered by <C-p>/<C-n> in the popup. Defaults: the last
  -- 50 comments, kept for 30 days. `max_entries = false` removes the count cap;
  -- `ttl = false` keeps entries forever. `ttl` also takes "12h", "2w", or a
  -- number of seconds.
  history = {
    max_entries = 50,
    ttl = "30d",
  },
  -- Replace the popup's reference picker. Called as `reference(function(cb) ... end)`;
  -- call `cb` with a repository-relative path, or `cb(nil)` when cancelled.
  -- Defaults to `vim.ui.select` over the repository's files. `false` disables it.
  reference = nil,
  -- Keys are buffer-local to the codediff panes. Omit a key to keep its
  -- default; set it to false to disable that action.
  keys = {
    add_comment = "<localleader>a", -- add at the cursor, or on a visual range
    file_comment = "<localleader>A", -- add or edit the file-level comment
    edit_comment = "<localleader>e", -- edit the comment at the cursor
    delete_comment = "<localleader>d", -- delete the comment at the cursor
    list_comments = "<localleader>l", -- list every comment and jump to one
    next_comment = "]n", -- jump to the next comment in the file
    prev_comment = "[n", -- jump to the previous comment in the file
    send_comments = "<localleader>s", -- send to sidekick, then clear
    close_review = "<localleader>q", -- clear comments and close the review tab
    -- Comment popup only. Walk back and forward through past comment texts.
    prev_history = "<C-p>", -- older comment
    next_history = "<C-n>", -- newer comment, then the draft
    reference = "<C-f>", -- insert a reference to another file
  },
}
```

## Keys

| Key              | Option                | Action                                                       |
| ---------------- | --------------------- | ------------------------------------------------------------ |
| `<localleader>a` | `add_comment`         | Add a comment at the cursor line, or on the visual selection |
| `<localleader>A` | `file_comment`        | Add or edit a file-level comment                             |
| `<localleader>e` | `edit_comment`        | Edit the comment at the cursor                               |
| `<localleader>d` | `delete_comment`      | Delete the comment at the cursor                             |
| `<localleader>l` | `list_comments`       | List all comments and jump to one                            |
| `]n`             | `next_comment`        | Next comment                                                 |
| `[n`             | `prev_comment`        | Previous comment                                             |
| `<localleader>s` | `send_comments`       | Send all comments to sidekick, then clear them               |
| `<localleader>q` | `close_review`        | Clear comments and close the review tab                      |
| `<C-p>`           | `prev_history`        | Popup: insert an older past comment                          |
| `<C-n>`           | `next_history`        | Popup: move forward and restore the draft                    |
| `<C-f>`           | `reference`           | Popup: insert a reference to another file                    |

Diff buffers stay editable: no plugin key shadows a normal Vim editing key. In a fugitive status buffer `close_review` clears comments and detaches keys without closing the tab. `:Revue note` is a command, not a keymap, so it works in ordinary file buffers without adding bindings there.

`add_comment` works in visual mode: select lines, press `<localleader>a`. Ranges are line-based; a character-wise selection comments every line it touches. In a fugitive hunk the selection maps to file lines; a selection spanning both sides is refused, not guessed. The box sits under the last selected line; the range is highlighted with `RevueRange` (linked to `Visual`). Edit and delete find a range comment from any line it covers.

`<localleader>` is resolved when keys are installed (codediff session open), so set `vim.g.maplocalleader` before opening codediff. Popup: `<C-s>` submits, `<Esc>` or `q` cancels, `<C-p>`/`<C-n>` walk through your past comment texts and back to the draft. `<C-f>` inserts a reference to another file: the default picker lists the repository's tracked and untracked files and inserts `@path` plus a trailing space at the cursor, highlighted with `RevueReference` (linked to `Identifier`). Set `reference = function(cb)` to use your own picker; call `cb("path")` or `cb(nil)`, or set `reference = false` to disable the action. The default `vim.ui.select` list is fine for a small repo; on a large one, point `reference` at your picker.

Comment text is remembered per repository, newest first, so a previous comment can be reused in a later review or on another branch. By default the last 50 texts are kept for 30 days; `history.max_entries` and `history.ttl` change both limits. The history survives sending and closing a review.

## Storage

One JSON store per repo and branch: `~/.local/share/nvim/revue/<repo>-<branch>.json`. Branches never share comments. A codediff and a fugitive review of the same branch share the file. On first load after upgrading from `reviewer.nvim`, the old `reviewer/` directory moves to `revue/`, so existing comments and history carry over.

Identity is `file`, `line`, `side`, `scope`. `scope` names the slice: working tree (empty), `staged`, `unstaged`, `untracked` in fugitive; `staged`, `conflict:2`, `commit:abc1234`, `rev:abc1234..def5678` in codediff. Comments are isolated by content, not surface: a staged line commented in fugitive and the same index line in codediff are one comment; a working-tree and a commit comment on the same line are two. Notes from `:Revue note` are working-tree comments, so they share identity with a working-tree diff comment on the same line.

A note in an ordinary file buffer is anchored to its line with an extmark. Its stored line number follows inserts and deletes above it and is written on `:write`, so the payload points at the line the note sits on rather than the line it was typed on.

Each comment records its first line's text and the short HEAD at write time. Before sending, revue.nvim compares it against the same slice and prompts if the line changed. Old-side and revision comments carry no excerpt.

## Send format

`<localleader>s` sends a markdown list: a header naming the state and saying what to do with the list, then each comment's reference line, text, quoted code, and a blank line.

```
Comments from a code review (`~` = old side). Apply each one to the code; do not review the code.
Comments were made against HEAD abc1234 on branch main.

1. `src/api.ts:23`
endpoint does not handle errors
> const data = await res.json()

2. `src/utils.ts:~10`
old implementation was cleaner

3. `src/api.ts`
whole file needs a pass

4. `src/db.ts:8-19`
this block duplicates the retry logic
> if (!retry) throw err

```

`~` marks the old (left) side; the header mentions it only when present. Inline diffs never produce one. A bare path is file-level. `start-end` is multi-line. Comment text is flattened to one line. After sending, comments and marks are removed.

The payload is sidekick text: new-side comments use the tool's file reference (`@file#L10-20` for Claude, `@file :L10-L20` elsewhere) and expand to the file. Old-side comments keep `file:~10`, since a reference would point at the current file where the line no longer exists. `unstaged` and `untracked` keep the reference: their content is the working tree. `staged` keeps it while the file has no unstaged edits; otherwise plain form. `conflict:N`, `commit:`, `rev:` always plain, the only form that names where the line lives.

## Health check

Run `:checkhealth revue` after installing or upgrading. It reports the Neovim and git versions, whether codediff.nvim and vim-fugitive are installed, and whether every function revue calls still exists in them. A codediff or fugitive release that renames an internal function is reported there by name, instead of failing later on `:CodeDiff`.

## Tests

```bash
make test           # headless unit tests
make test-fugitive  # end-to-end against a real fugitive status buffer
make test-codediff  # end-to-end against a real codediff session
```

- `tests/test_revue.lua`: store CRUD, branch-scoped paths, scope isolation, fugitive position derivation, notes outside a diff and their write tracking, markdown shape, stale-anchor check, clear-on-success / keep-on-failure.
- `tests/test_fugitive.lua`: real `:Git` buffer in a throwaway repo; hunk expand, cursor-to-line/side mapping, comment box follows the hunk through collapse, expand, rebuild. Skips without vim-fugitive.
- `tests/test_codediff.lua`: real `:CodeDiff` session in a throwaway repo; checks the revision panes show (`staged`, no scope, `rev:`, `commit:`). Skips without codediff.nvim.

## License

MIT license — see [LICENSE](LICENSE).
