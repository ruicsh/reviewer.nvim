-- Run with `make test` (nvim --headless -l tests/test_revoir.lua).
vim.opt.rtp:append(vim.fn.getcwd())

local store = require("revoir.store")
local send = require("revoir.send")
local location = require("revoir.location")
local fugitive = require("revoir.sources.fugitive")
local hooks = require("revoir.hooks")

local function eq(actual, expected, msg)
  assert(actual == expected, string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)))
end

---Run a test block in its own scope. `main` is at Lua's 200-local limit, so new
---test locals must live in a nested function prototype.
---@param fn function
local function scoped(fn)
  fn()
end

local function main()
  -- A store written under an old plugin name moves into the new directory, and
  -- the old copy goes away, so comments survive a rename. Both earlier names
  -- migrate, and the newest store wins a name collision.
  local current = vim.fn.stdpath("data") .. "/revoir"

  local function write_store(name, body)
    local dir = vim.fn.stdpath("data") .. "/" .. name
    vim.fn.mkdir(dir, "p")
    local path = dir .. "/hash-main.json"
    local handle = assert(io.open(path, "w"))
    handle:write(body)
    handle:close()
    return path
  end

  local revue_file = write_store("revue", '{"from":"revue"}')
  store.setup({})
  eq(vim.fn.filereadable(current .. "/hash-main.json"), 1, "the revue store moves into revoir")
  eq(vim.fn.filereadable(revue_file), 0, "the revue store is removed after the move")

  local reviewer_file = write_store("reviewer", '{"from":"reviewer"}')
  store.setup({})
  local kept = assert(io.open(current .. "/hash-main.json"))
  eq(kept:read("*a"), '{"from":"revue"}', "a newer store wins over an older one")
  kept:close()
  eq(vim.fn.filereadable(reviewer_file), 1, "the losing store is left in place rather than deleted")

  -- Fugitive status buffer: cursor line -> real file line, side, and scope.
  -- Expanded hunks are the real unified diff, so the `@@` header and the
  -- sigils are enough to derive a position.
  local status = {
    "Head: main", -- 1
    "", -- 2
    "Staged (1)", -- 3
    "M src/a.lua", -- 4
    "@@ -10,2 +10,3 @@", -- 5
    " context ten", -- 6
    "+added eleven", -- 7
    " context twelve", -- 8
    "@@ -20,1 +21,1 @@", -- 9
    "-old twenty", -- 10
    "+new twenty", -- 11
    "", -- 12
    "Unstaged (1)", -- 13
    "M src/b.lua", -- 14
    "@@ -30,1 +30,1 @@", -- 15
    "-gone", -- 16
    "\\ No newline at end of file", -- 17
    "+back", -- 18
  }

  local function eq_pos(lnum, file, line, side, scope)
    local p = fugitive.derive(status, lnum)
    assert(p, "no position at status line " .. lnum)
    eq(p.file, file, "file at status line " .. lnum)
    eq(p.line, line, "file line at status line " .. lnum)
    eq(p.side, side, "side at status line " .. lnum)
    eq(p.scope, scope, "scope at status line " .. lnum)
  end

  local function eq_nil_pos(lnum)
    eq(fugitive.derive(status, lnum), nil, "no position at status line " .. lnum)
  end

  eq_pos(6, "src/a.lua", 10, "new", "staged")
  eq_pos(7, "src/a.lua", 11, "new", "staged")
  -- Context lines advance both sides: old 10..11, new 10..12.
  eq_pos(8, "src/a.lua", 12, "new", "staged")
  eq_pos(10, "src/a.lua", 20, "old", "staged")
  eq_pos(11, "src/a.lua", 21, "new", "staged")
  eq_pos(4, "src/a.lua", 0, "new", "staged")
  eq_pos(14, "src/b.lua", 0, "new", "unstaged")
  -- A `\ No newline` marker belongs to no line, and the line after it still
  -- resolves: old 30 was consumed by the deletion only.
  eq_nil_pos(17)
  eq_pos(18, "src/b.lua", 30, "new", "unstaged")
  -- Headers, headings, blanks, and the head summary are not comment targets.
  eq_nil_pos(5)
  eq_nil_pos(3)
  eq_nil_pos(12)
  eq_nil_pos(1)
  -- A hunk with no file entry above it is not part of the status list.
  eq(fugitive.derive({ "@@ -1,1 +1,1 @@", "+orphan" }, 2), nil, "hunk without a file entry")

  -- A file entry is the file-comment anchor; a hunk line, even one that maps
  -- to file line 1, is a line comment. This keeps `a` on fugitive line 1 from
  -- colliding with the file comment.
  eq(fugitive.derive(status, 4).at_file_anchor, true, "file entry is the file-comment anchor")
  eq(
    fugitive.derive({ "Staged (1)", "M src/a.lua", "@@ -1,1 +1,1 @@", "+first" }, 4).at_file_anchor,
    nil,
    "file line 1 is not the file-comment anchor"
  )

  -- codediff's first buffer row is both file line 1 and the file-comment anchor,
  -- so only there does `a` consult the file comment.
  local codediff_source = require("revoir.sources.codediff")
  local hook_mod = require("revoir.hooks")
  local orig_get_cursor = hook_mod.get_cursor_position
  hook_mod.get_cursor_position = function()
    return "src/a.lua", 1, "new"
  end
  eq(codediff_source.position(0).at_file_anchor, true, "codediff line 1 is a file-comment anchor")
  hook_mod.get_cursor_position = function()
    return "src/a.lua", 2, "new"
  end
  eq(codediff_source.position(0).at_file_anchor, false, "codediff line 2 is not a file-comment anchor")
  hook_mod.get_cursor_position = orig_get_cursor

  -- A throwaway repo so the store has a real branch and root to key off.
  local repo = vim.fn.tempname()
  vim.fn.mkdir(repo, "p")
  local function git(...)
    local args = { "git", "-C", repo, ... }
    local out = vim.fn.systemlist(args)
    assert(vim.v.shell_error == 0, "git failed: " .. table.concat(args, " ") .. "\n" .. table.concat(out, "\n"))
    return out
  end
  git("init", "-q")
  git("config", "user.email", "test@example.com")
  git("config", "user.name", "test")
  vim.fn.writefile({ "a" }, repo .. "/a.lua")
  git("add", "a.lua")
  git("commit", "-qm", "init")
  git("checkout", "-qb", "feature-x")
  local root = git("rev-parse", "--show-toplevel")[1]

  -- Run from an unrelated cwd: set_repo must still find the reviewed repo.
  local neutral = vim.fn.tempname()
  vim.fn.mkdir(neutral, "p")
  vim.fn.chdir(neutral)

  store.set_repo(root)
  store.load()
  eq(store.count(), 0, "fresh store")

  store.add("src/a.lua", 3, "line one\nsecond line", "new")
  store.add("src/a.lua", 7, "old impl", "old")
  store.add("src/b.lua", 0, "file note")
  eq(store.count(), 3, "count after add")
  eq(store.get_at_line("src/a.lua", 3, "new").text, "line one\nsecond line", "stored text")
  eq(store.get_file_comment("src/b.lua").line, 0, "file comment line")
  eq(#store.get_for_file("src/a.lua", "old"), 1, "old-side filter")
  eq(#store.get_for_file("src/b.lua", "old"), 1, "file comment shows on old side")
  eq(#store.get_for_file("src/b.lua", "new"), 1, "file comment shows on new side")

  -- Multi-line comments cover every selected line and format as start-end.
  local range = store.add("src/a.lua", 10, "spans lines", "new", 14)
  eq(range.end_line, 14, "range keeps its last line")
  eq(store.add("src/a.lua", 20, "single", "new", 20).end_line, nil, "one-line selection is a plain comment")
  eq(store.get_at_line("src/a.lua", 12, "new").text, "spans lines", "range matches a line inside it")
  eq(store.get_at_line("src/a.lua", 15, "new"), nil, "range does not match the line after it")
  eq(location.format(range), "src/a.lua:10-14", "range location")
  eq(location.format({ file = "f", line = 10, end_line = 14, side = "old" }), "f:~10-14", "old-side range location")

  -- Every comment text joins a repository-wide history, newest first, so the
  -- popup can offer a previous comment for reuse.
  local history = store.history()
  eq(history[1], "single", "newest comment is first in the history")
  eq(history[2], "spans lines", "history walks back through recent comments")
  eq(history[#history], "line one\nsecond line", "a multi-line comment is kept whole")
  local duplicate = store.add("src/a.lua", 21, "single", "new")
  eq(store.history()[1], "single", "reusing the newest text keeps it at the front")
  eq(#store.history(), #history, "repeated text is not duplicated in the history")
  store.delete(duplicate.id)

  -- Retention is configurable: an age window and a count cap.
  local history_file = vim.fn.glob(vim.fn.stdpath("data") .. "/revoir/history-*.json", false, true)[1]
  assert(history_file, "history file exists")
  vim.fn.writefile({
    vim.fn.json_encode({
      { text = "ancient", at = os.time() - 40 * 86400 },
      { text = "recent", at = os.time() },
    }),
  }, history_file)
  store.setup({ ttl = "30d" })
  eq(table.concat(store.history(), ","), "recent", "ttl drops entries older than the window")
  store.setup({ ttl = false })
  eq(#store.history(), 2, "ttl = false keeps entries forever")

  -- The cap applies on read too, so lowering max_entries truncates the popup
  -- right away instead of waiting for the next comment to be written.
  vim.fn.writefile({
    vim.fn.json_encode({
      { text = "newest", at = os.time() },
      { text = "older", at = os.time() },
      { text = "oldest", at = os.time() },
    }),
  }, history_file)
  store.setup({ ttl = false, max_entries = 2 })
  eq(table.concat(store.history(), ","), "newest,older", "max_entries caps the history on read")
  eq(#store.history(), 2, "the cap is applied however often history is read")

  -- A malformed ttl is reported instead of silently keeping entries forever.
  local warned
  local original_notify = vim.notify
  vim.notify = function(msg, level)
    warned = { msg = msg, level = level }
  end
  store.setup({ ttl = "often" })
  vim.notify = original_notify
  assert(warned and warned.level == vim.log.levels.WARN, "an invalid ttl warns")
  eq(table.concat(store.history(), ","), "newest,older,oldest", "an invalid ttl keeps entries forever")

  vim.fn.writefile({ vim.fn.json_encode({ "legacy" }) }, history_file)
  eq(table.concat(store.history(), ","), "legacy", "a legacy string entry is kept")
  store.setup({ max_entries = 1 })
  local third = store.add("src/a.lua", 22, "third", "new")
  eq(table.concat(store.history(), ","), "third", "max_entries caps the history")
  store.delete(third.id)
  store.setup({})

  -- Range marks: sign on the first line, box under the last, highlight between.
  local marks = require("revoir.marks")
  local marks_buf = vim.api.nvim_create_buf(false, true)
  local marks_lines = {}
  for i = 1, 25 do
    marks_lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(marks_buf, 0, -1, false, marks_lines)
  marks.render_for_buffer(marks_buf, "new", "src/a.lua")
  local ns = vim.api.nvim_create_namespace("revoir")
  local sign_found, box_found, highlight_found = false, false, false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(marks_buf, ns, 0, -1, { details = true })) do
    local row, details = mark[2], mark[4]
    if row == 9 and details.sign_text then
      sign_found = true
    end
    if row == 13 and details.virt_lines then
      box_found = true
    end
    if row == 9 and details.end_row == 14 and details.hl_group == "RevoirRange" then
      highlight_found = true
    end
  end
  eq(sign_found, true, "range sign on the first line")
  eq(box_found, true, "comment box under the last line")
  eq(highlight_found, true, "range highlight covers the selected lines")

  -- Long comments wrap to the pane instead of running off it, and a token
  -- wider than the box is split rather than overflowing.
  local wrap_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(wrap_buf, 0, -1, false, { "target" })
  local wrap_previous = vim.api.nvim_win_get_buf(0)
  vim.api.nvim_win_set_buf(0, wrap_buf)
  local long_text = string.rep("alpha beta ", 20) .. string.rep("x", 120)
  local wrapped = store.add("src/wrap.lua", 1, long_text, "new")
  marks.render_for_buffer(wrap_buf, "new", "src/wrap.lua")
  local box_lines = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(wrap_buf, ns, 0, -1, { details = true })) do
    if mark[2] == 0 and mark[4].virt_lines then
      for _, line in ipairs(mark[4].virt_lines) do
        table.insert(box_lines, line[1][1])
      end
    end
  end
  assert(#box_lines > 2, "a long comment wraps into more than one line")
  for _, line in ipairs(box_lines) do
    assert(vim.fn.strdisplaywidth(line) <= vim.fn.winwidth(0), "a wrapped line fits the pane")
  end
  local content = {}
  for i = 2, #box_lines - 1 do
    table.insert(content, (box_lines[i]:gsub("^│ ", ""):gsub(" +│$", ""):gsub("%s+$", "")))
  end
  local function squash(text)
    return (text:gsub("%s+", ""))
  end
  eq(squash(table.concat(content, " ")), squash(long_text), "wrapping keeps every character")
  store.delete(wrapped.id)
  vim.api.nvim_win_set_buf(0, wrap_previous)

  -- A comment box follows the narrowest window in the session's tab. Another
  -- tab showing the same file full width must not widen the box drawn in the
  -- diff pane, or it clips.
  local width_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(width_buf, 0, -1, false, { "target" })
  local width_comment = store.add("src/width.lua", 1, string.rep("word ", 40), "new")
  local previous_buf = vim.api.nvim_win_get_buf(0)
  vim.api.nvim_win_set_buf(0, width_buf)
  vim.cmd("tabnew")
  vim.cmd("vsplit")
  local narrow = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_width(narrow, 30)
  vim.api.nvim_win_set_buf(narrow, width_buf)
  marks.render_for_buffer(width_buf, "new", "src/width.lua")
  local widest = 0
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(width_buf, ns, 0, -1, { details = true })) do
    if mark[2] == 0 and mark[4].virt_lines then
      for _, line in ipairs(mark[4].virt_lines) do
        widest = math.max(widest, vim.fn.strdisplaywidth(line[1][1]))
      end
    end
  end
  assert(widest > 0, "the width comment is drawn")
  assert(widest <= 30, string.format("box fits the narrow pane (drew %d columns)", widest))
  store.delete(width_comment.id)
  vim.cmd("tabclose")
  vim.api.nvim_win_set_buf(0, previous_buf)

  -- Scoped comments: the same file line staged and unstaged are two different
  -- comments, and the location names the scope.
  local staged = store.add("src/a.lua", 50, "staged note", "new", nil, "staged")
  local unstaged = store.add("src/a.lua", 50, "unstaged note", "new", nil, "unstaged")
  eq(store.get_at_line("src/a.lua", 50, "new", "staged").text, "staged note", "staged comment is addressable")
  eq(store.get_at_line("src/a.lua", 50, "new", "unstaged").text, "unstaged note", "unstaged comment is addressable")
  eq(store.get_at_line("src/a.lua", 50, "new"), nil, "unscoped lookup ignores scoped comments")
  eq(location.format(staged), "src/a.lua:50 (staged)", "scope is part of the location")
  eq(location.format(unstaged), "src/a.lua:50 (unstaged)", "each scope keeps its own location")
  assert(send.generate_markdown():find("src/a.lua:50 (staged)", 1, true), "scope in the payload")
  store.delete(staged.id)
  store.delete(unstaged.id)

  -- codediff scope: a pane that shows the index or a commit must not share a
  -- comment identity with the working tree. The new side decides what the pane
  -- shows, so a nil (or WORKING) target is the working tree and stays unscoped.
  eq(hooks.scope(nil), nil, "no session has no scope")
  eq(hooks.scope({ original_revision = "HEAD" }), nil, "working tree is unscoped")
  eq(hooks.scope({ original_revision = "HEAD", modified_revision = "WORKING" }), nil, "WORKING is unscoped")
  eq(hooks.scope({ original_revision = "HEAD", modified_revision = ":0" }), "staged", "index pane is staged")
  eq(hooks.scope({ original_revision = ":3", modified_revision = ":2" }), "conflict:2", "conflict side is scoped")
  eq(
    hooks.scope({ original_revision = "abc1234^", modified_revision = "abc1234" }),
    "commit:abc1234",
    "commit pairs name the commit"
  )
  eq(
    hooks.scope({ original_revision = "abc1234", modified_revision = "def5678" }),
    "rev:abc1234..def5678",
    "two-revision diffs name both sides"
  )
  eq(hooks.scope({ modified_revision = "abc1234" }), "commit:abc1234", "single-side commit is scoped")
  eq(
    hooks.scope({ original_revision = "0123456789abcdef", modified_revision = "fedcba9876543210" }),
    "rev:0123456..fedcba9",
    "hashes are shortened like git does"
  )

  -- Same file line, working tree and commit: two comments, two locations.
  local wt = store.add("src/a.lua", 18, "wt note")
  local commit = store.add("src/a.lua", 18, "commit note", "new", nil, "commit:abc1234")
  eq(store.get_at_line("src/a.lua", 18, "new").text, "wt note", "working-tree lookup ignores the commit comment")
  eq(store.get_at_line("src/a.lua", 18, "new", "commit:abc1234").text, "commit note", "commit comment is addressable")
  eq(location.format(commit), "src/a.lua:18 (commit:abc1234)", "commit scope in the location")
  assert(send.generate_markdown():find("src/a.lua:18 (commit:abc1234)", 1, true), "commit scope in the payload")

  -- Marks follow the pane's slice: the same row carries one comment or the
  -- other, never both.
  local function box_text(row)
    local out = {}
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(marks_buf, ns, 0, -1, { details = true })) do
      if mark[2] == row and mark[4].virt_lines then
        for _, line in ipairs(mark[4].virt_lines) do
          for _, chunk in ipairs(line) do
            table.insert(out, chunk[1])
          end
        end
      end
    end
    return table.concat(out, "\n")
  end
  marks.render_for_buffer(marks_buf, "new", "src/a.lua")
  assert(box_text(17):find("wt note", 1, true), "working-tree pane draws the working-tree comment")
  assert(not box_text(17):find("commit note", 1, true), "working-tree pane hides the commit comment")
  marks.render_for_buffer(marks_buf, "new", "src/a.lua", "commit:abc1234")
  assert(box_text(17):find("commit note", 1, true), "commit pane draws the commit comment")
  assert(not box_text(17):find("wt note", 1, true), "commit pane hides the working-tree comment")
  store.delete(wt.id)
  store.delete(commit.id)

  -- A fugitive status buffer: positions are derived from the buffer text, so a
  -- comment lands on its hunk line, and a collapsed hunk keeps its count on the
  -- file's entry line instead of disappearing.
  local fug_comments = {
    { id = "a", file = "src/a.lua", line = 11, side = "new", scope = "staged", text = "added" },
    { id = "b", file = "src/a.lua", line = 20, side = "old", scope = "staged", text = "removed" },
    { id = "c", file = "src/b.lua", line = 0, side = "new", scope = "unstaged", text = "file note" },
    { id = "d", file = "src/a.lua", line = 40, side = "new", scope = "staged", text = "collapsed" },
    { id = "e", file = "src/a.lua", line = 10, side = "new", scope = "staged", text = "ranged", end_line = 12 },
  }
  local runs, hidden = fugitive.positions(status, fug_comments)
  local by_id = {}
  for _, run in ipairs(runs) do
    by_id[run.comment.id] = run
  end
  eq(by_id.a.row, 6, "comment box on the added line")
  eq(by_id.b.row, 9, "old-side comment box on the removed line")
  eq(by_id.c.row, 13, "file comment box on the entry line")
  eq(by_id.e.row, 5, "range starts on its first visible line")
  eq(by_id.e.last_row, 7, "range ends on its last visible line")
  eq(hidden[3], 1, "collapsed hunk counts on the file entry")
  eq(hidden[13], nil, "a visible file comment is not counted as hidden")

  -- A selection maps to file lines only when every selected row shares one
  -- file, scope, and side.
  local range_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(range_buf, 0, -1, false, status)
  local restore_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_set_current_buf(range_buf)
  local within = fugitive.range(6, 8)
  eq(within and within.file, "src/a.lua", "range file")
  eq(within and within.line, 10, "range starts at the first new-side line")
  eq(within and within.end_line, 12, "range ends at the last new-side line")
  eq(within and within.side, "new", "range side")
  eq(within and within.scope, "staged", "range scope")
  eq(fugitive.range(10, 11), nil, "a range over both sides is refused")
  eq(fugitive.range(5, 8), nil, "a range over a hunk header is refused")
  eq(fugitive.range(14, 14), nil, "a range on a file entry line is refused")
  vim.api.nvim_set_current_buf(restore_buf)
  vim.api.nvim_buf_delete(range_buf, { force = true })

  -- Render it: the box goes on the derived row, not on a stored buffer line.
  local prev_buf = vim.api.nvim_get_current_buf()
  local fug_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(fug_buf, 0, -1, false, status)
  vim.bo[fug_buf].filetype = "fugitive"
  vim.b[fug_buf].fugitive_type = "index"

  local hunk_comment = store.add("src/a.lua", 11, "on the hunk", "new", nil, "staged")
  marks.render_fugitive(fug_buf)
  local fug_box = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(fug_buf, ns, 0, -1, { details = true })) do
    if mark[2] == 6 and mark[4].virt_lines then
      fug_box = true
    end
  end
  eq(fug_box, true, "comment box on the hunk line")
  store.delete(hunk_comment.id)

  -- A file comment and a collapsed line comment share the file's entry row: the
  -- box stays, and the hidden count rides along instead of losing its sign to
  -- the visible one.
  local file_comment = store.add("src/a.lua", 0, "file note", "new", nil, "staged")
  local collapsed_comment = store.add("src/a.lua", 40, "collapsed", "new", nil, "staged")
  marks.render_fugitive(fug_buf)
  local entry_box, entry_count = false, false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(fug_buf, ns, 0, -1, { details = true })) do
    if mark[2] == 3 and mark[4].virt_lines then
      entry_box = true
      for _, virt_line in ipairs(mark[4].virt_lines) do
        if virt_line[1] and virt_line[1][1]:find("in a collapsed hunk", 1, true) then
          entry_count = true
        end
      end
    end
  end
  eq(entry_box, true, "file comment box on the entry line")
  eq(entry_count, true, "collapsed count rides along with the file comment")
  store.delete(file_comment.id)
  store.delete(collapsed_comment.id)

  -- The status buffer resolves to its own source, and the cursor maps back to a
  -- real file line with a scope.
  vim.api.nvim_set_current_buf(fug_buf)
  vim.api.nvim_win_set_cursor(0, { 7, 0 })
  local resolved = require("revoir.sources").resolve()
  eq(resolved and resolved.name, "fugitive", "status buffer resolves to the fugitive source")
  local fug_pos = require("revoir.position").get()
  eq(fug_pos.file, "src/a.lua", "file derived from the status buffer")
  eq(fug_pos.line, 11, "file line derived from the status buffer")
  eq(fug_pos.side, "new", "side derived from the sigil")
  eq(fug_pos.scope, "staged", "scope derived from the section heading")

  vim.api.nvim_set_current_buf(prev_buf)
  vim.api.nvim_buf_delete(fug_buf, { force = true })

  local files = vim.fn.glob(vim.fn.stdpath("data") .. "/revoir/*feature-x.json", false, true)
  eq(#files, 1, "one branch-scoped store file")

  -- Successful send clears the store and the file. The payload is sidekick text
  -- chunks, so flatten them the way sidekick does.
  local sent
  local sent_opts
  local function flatten(text)
    local out = {}
    for _, line in ipairs(text or {}) do
      local parts = {}
      for _, chunk in ipairs(line) do
        parts[#parts + 1] = chunk[1]
      end
      out[#out + 1] = table.concat(parts)
    end
    return table.concat(out, "\n")
  end
  package.loaded["sidekick.cli"] = {
    send = function(opts)
      sent_opts = opts
      sent = flatten(opts.text)
    end,
  }
  send.setup({ tool = "copilot" })
  send.to_sidekick()
  assert(sent and sent:find("line one second line", 1, true), "payload not sent")
  assert(not sent:find("match the quoted line", 1, true), "comments with no readable line add no anchor note")
  assert(
    sent:find("1. `src/a.lua:3`\n   line one second line\n\n", 1, true),
    "reference line then indented text then a blank line"
  )
  assert(not sent:find("\nsecond line", 1, true), "comment text must stay on one line")
  assert(sent:find("`src/a.lua:~7`", 1, true), "old-side location in the payload")
  assert(sent:find("`src/b.lua`", 1, true), "file-level location in the payload")
  assert(sent:find("`src/a.lua:10-14`", 1, true), "range location in the payload")
  eq(sent_opts.name, "copilot", "configured tool is passed to sidekick")
  eq(store.count(), 0, "send clears comments")
  eq(#vim.fn.glob(vim.fn.stdpath("data") .. "/revoir/*feature-x.json", false, true), 0, "send removes store file")
  assert(#store.history() > 0, "sending a review keeps the comment history for reuse")

  -- `:Revoir send` is the send path for buffers with no keymap, such as a file
  -- noted with `:Revoir note`.
  scoped(function()
    local command_sent
    local saved_sidekick = package.loaded["sidekick.cli"]
    package.loaded["sidekick.cli"] = {
      send = function(opts)
        command_sent = flatten(opts.text)
      end,
    }
    store.add("src/a.lua", 3, "sent by command", "new")
    require("revoir")._command({ "send" })
    assert(command_sent and command_sent:find("sent by command", 1, true), ":Revoir send sends the stored comments")
    eq(store.count(), 0, ":Revoir send clears the comments")
    package.loaded["sidekick.cli"] = saved_sidekick
  end)

  -- A comment records the code at its line and the HEAD it was written at, so a
  -- later send can tell when the agent moved that code.
  vim.fn.writefile({ "local one = 1", "local two = 2", "local three = 3" }, repo .. "/anchored.lua")
  git("add", "anchored.lua")
  git("commit", "-qm", "anchor base")
  store.add("anchored.lua", 2, "check this")
  local anchored = store.get_all()[1]
  eq(anchored.excerpt, "local two = 2", "excerpt captures the commented line")
  eq(anchored.head, git("rev-parse", "--short", "HEAD")[1], "comment records its HEAD")
  eq(#send.find_drifted(store.get_all()), 0, "an unchanged line is not drifted")
  local anchored_md = send.generate_markdown()
  assert(anchored_md:find("\n   > local two = 2", 1, true), "payload quotes the commented line under the item")
  assert(
    anchored_md:find("Apply each one to the code; do not review the code.", 1, true),
    "payload tells the agent to apply the comments, not answer with a review"
  )
  assert(
    anchored_md:find("Comments were made against HEAD " .. anchored.head .. " on branch feature-x.", 1, true),
    "payload names the HEAD and branch the line numbers refer to"
  )

  -- Only a new-side line over the working tree or the index can be read back;
  -- an old-side line has no file to compare against.
  local old_anchor = store.add("anchored.lua", 2, "old note", "old")
  eq(old_anchor.excerpt, nil, "old-side comments carry no anchor")
  store.delete(old_anchor.id)

  -- The agent rewrote the line: the comment now points at different code, and
  -- sending asks first.
  vim.fn.writefile({ "local one = 1", "local TWO = 2", "local three = 3" }, repo .. "/anchored.lua")
  eq(#send.find_drifted(store.get_all()), 1, "an edited line is drifted")
  local orig_confirm = vim.fn.confirm
  local asked
  vim.fn.confirm = function(msg)
    asked = msg
    return 2
  end
  send.to_sidekick()
  assert(asked and asked:find("no longer match", 1, true), "a drifted comment asks before sending")
  eq(store.count(), 1, "cancelling the prompt keeps the comments")

  -- Confirming sends anyway; the quoted line still shows what was reviewed.
  vim.fn.confirm = function()
    return 1
  end
  send.to_sidekick()
  vim.fn.confirm = orig_confirm
  assert(sent:find("> local two = 2", 1, true), "the stale payload keeps the reviewed line")
  eq(store.count(), 0, "sending anyway clears the comments")

  -- Comments from two commits name both heads, without claiming the current
  -- branch for the older one.
  vim.fn.writefile({ "v1" }, repo .. "/head-anchor.lua")
  git("add", "head-anchor.lua")
  git("commit", "-qm", "head one")
  store.add("head-anchor.lua", 1, "first")
  vim.fn.writefile({ "v2" }, repo .. "/head-anchor.lua")
  git("add", "head-anchor.lua")
  git("commit", "-qm", "head two")
  store.add("head-anchor.lua", 1, "second")
  local multi_head = send.generate_markdown():match("Comments were made against HEAD [^\n]+")
  assert(multi_head, "two heads are named in the header")
  assert(not multi_head:find("on branch", 1, true), "multiple heads do not name the current branch")
  assert(
    send.generate_markdown():find("match the quoted line", 1, true),
    "several quoted comments name the quote as the anchor"
  )
  store.clear()

  -- Without a quote there is nothing to match, so the anchor note is omitted.
  store.add("head-anchor.lua", 1, "old one", "old")
  store.add("head-anchor.lua", 2, "old two", "old")
  assert(not send.generate_markdown():find("match the quoted line", 1, true), "no quote, no anchor note")
  store.clear()

  -- A staged comment is anchored to the index, so working-tree edits alone are
  -- not drift, but a new `git add` is.
  vim.fn.writefile({ "staged one", "staged two" }, repo .. "/staged-anchor.lua")
  git("add", "staged-anchor.lua")
  store.add("staged-anchor.lua", 2, "staged note", "new", nil, "staged")
  eq(store.get_all()[1].excerpt, "staged two", "staged excerpt comes from the index")
  vim.fn.writefile({ "staged one", "staged TWO" }, repo .. "/staged-anchor.lua")
  eq(#send.find_drifted(store.get_all()), 0, "working-tree edits do not drift a staged comment")
  git("add", "staged-anchor.lua")
  eq(#send.find_drifted(store.get_all()), 1, "a rewritten index line is drifted")

  -- A range is compared at both ends, and the prompt says so instead of
  -- implying the middle lines were re-checked too.
  vim.fn.writefile({ "range one", "range two" }, repo .. "/range-anchor.lua")
  store.add("range-anchor.lua", 1, "range note", "new", 2)
  vim.fn.writefile({ "RANGE one", "range two" }, repo .. "/range-anchor.lua")
  vim.fn.confirm = function(msg)
    asked = msg
    return 2
  end
  send.to_sidekick()
  vim.fn.confirm = orig_confirm
  assert(asked and asked:find("compared at both ends", 1, true), "a drifted range explains which lines are compared")
  store.clear()

  -- A range quotes its whole block, so the agent can match more than its first
  -- line, and drift at either end is noticed.
  vim.fn.writefile({ "block one", "block two", "block three" }, repo .. "/block.lua")
  local block = store.add("block.lua", 1, "block note", "new", 3)
  eq(block.excerpt, "block one", "a range excerpt is its first line")
  eq(block.last_excerpt, "block three", "a range records its last line")
  assert(#block.block == 3, "a range keeps its lines for the quote")
  local block_md = send.generate_markdown()
  assert(
    block_md:find("\n   > block one\n   > block two\n   > block three\n", 1, true),
    "a range quotes every line it covers"
  )
  vim.fn.writefile({ "block one", "block two", "BLOCK three" }, repo .. "/block.lua")
  eq(#send.find_drifted(store.get_all()), 1, "drift at the end of a range is noticed")
  store.clear()

  -- A long range caps the quote and says how much it leaves out.
  local many = {}
  for i = 1, 20 do
    many[i] = "line " .. i
  end
  vim.fn.writefile(many, repo .. "/long.lua")
  local long = store.add("long.lua", 1, "long range", "new", 20)
  eq(#long.block, 12, "the quoted block is capped")
  assert(send.generate_markdown():find("> ... (8 more lines)", 1, true), "a long range says how much it omits")
  store.clear()

  -- The reference names the enclosing symbol, a second anchor that survives
  -- line drift. A line outside any function adds nothing.
  vim.fn.writefile({
    "local M = {}",
    "",
    "function M.handle(req)",
    "  return req",
    "end",
    "",
    "return M",
  }, repo .. "/symbols.lua")
  store.add("symbols.lua", 4, "no error handling")
  assert(
    send.generate_markdown():find("`symbols.lua:4` — `M.handle`", 1, true),
    "the reference names the enclosing function"
  )
  store.add("symbols.lua", 1, "top level note")
  assert(not send.generate_markdown():find("`symbols.lua:1` — `", 1, true), "a line outside a symbol adds no name")

  -- Each file is read and parsed once per send, not once per comment.
  local parse_calls = 0
  local real_parser = vim.treesitter.get_string_parser
  vim.treesitter.get_string_parser = function(...)
    parse_calls = parse_calls + 1
    return real_parser(...)
  end
  store.add("symbols.lua", 4, "first")
  store.add("symbols.lua", 5, "second")
  send.generate_markdown()
  eq(parse_calls, 1, "one parse per file per send")
  vim.treesitter.get_string_parser = real_parser
  store.clear()

  -- The header can be extended for project conventions, by string or function,
  -- and a broken hook falls back to the default instead of failing the send.
  store.add("src/a.lua", 1, "extra")
  send.setup({ extra = "Keep changes under 20 lines." })
  assert(
    send.generate_markdown():find("\nKeep changes under 20 lines.\n", 1, true),
    "a string extra is its own header line"
  )
  send.setup({
    extra = function(default)
      return (default:gsub("Apply each one", "Apply exactly one"))
    end,
  })
  assert(send.generate_markdown():find("Apply exactly one", 1, true), "a function extra owns the whole header")
  send.setup({
    extra = function()
      error("bad config")
    end,
  })
  assert(
    send.generate_markdown():find("Apply each one to the code", 1, true),
    "a broken extra keeps the default header"
  )
  send.setup({})
  store.clear()

  -- Without sidekick's location context, positions fall back to the plain form.
  store.add("src/a.lua", 3, "no context module")
  send.to_sidekick()
  assert(sent:find("`src/a.lua:3`", 1, true), "plain fallback location")
  assert(not sent:find("`~`", 1, true), "chunk header omits the old-side clause without old comments")
  assert(not sent:find("match the quoted line", 1, true), "one comment needs no anchor note")

  -- With it, each comment carries a file reference built from the repo root.
  local calls = {}
  package.loaded["sidekick.cli.context.location"] = {
    get = function(ctx, o)
      calls[#calls + 1] = { ctx = ctx, kind = o and o.kind }
      local ref = { { "@" .. ctx.name } }
      if ctx.range then
        ref[1][1] = ref[1][1] .. " :L" .. ctx.range.from[1]
      end
      return { ref }
    end,
  }
  store.add("src/a.lua", 7, "referenced")
  store.add("src/b.lua", 0, "whole file")
  store.add("src/c.lua", 2, "old side", "old")
  send.to_sidekick()
  assert(
    sent:find("@" .. root .. "/src/a.lua :L7\n   referenced\n\n", 1, true),
    "reference line is followed by the indented comment text and a blank line"
  )
  eq(calls[1].kind, "line", "line-level reference")
  eq(calls[1].ctx.range.from[1], 7, "reference starts at the comment line")
  eq(calls[2].ctx.range, nil, "file comment has no range")
  eq(#calls, 2, "old-side comments are not referenced")
  assert(sent:find("@" .. root .. "/src/b.lua\n   whole file\n\n", 1, true), "file comment references the whole file")
  assert(sent:find("`src/c.lua:~2`", 1, true), "old-side comments keep the plain form")
  assert(sent:find("`~` = old side", 1, true), "chunk header explains old-side comments")

  -- A revision comment keeps the plain form even with location context: only
  -- the plain form names the commit the line lives in.
  local calls_before = #calls
  store.add("src/a.lua", 7, "scoped", "new", nil, "commit:abc1234")
  send.to_sidekick()
  assert(sent:find("`src/a.lua:7 (commit:abc1234)`", 1, true), "revision comment keeps its scope in the payload")
  eq(#calls, calls_before, "a revision comment is not made into a working-tree reference")
  package.loaded["sidekick.cli.context.location"] = nil

  -- Without a configured tool, sidekick picks its own.
  store.add("src/a.lua", 1, "no tool")
  send.setup({})
  send.to_sidekick()
  eq(sent_opts.name, nil, "no tool option leaves the name to sidekick")

  -- The public option lives under `sidekick.tool`.
  require("revoir").setup({ sidekick = { tool = "claude" } })
  store.add("src/a.lua", 1, "nested option")
  send.to_sidekick()
  eq(sent_opts.name, "claude", "setup forwards sidekick.tool")

  -- A custom sink receives the markdown and decides when the send is done:
  -- comments clear once it reports success, and stay while it is pending or
  -- after it fails.
  local sink_text, sink_done
  require("revoir").setup({
    send = {
      sink = function(payload, done)
        sink_text = payload
        sink_done = done
      end,
    },
  })
  store.add("src/a.lua", 4, "sink note")
  send.to_sidekick()
  assert(sink_text and sink_text:find("sink note", 1, true), "the sink receives the markdown payload")
  eq(store.count(), 1, "an unfinished sink keeps the comments")
  sink_done(true)
  eq(store.count(), 0, "the sink's success clears the comments")

  store.add("src/a.lua", 4, "sink retry")
  send.to_sidekick()
  sink_done(false, "no pane")
  eq(store.count(), 1, "a failed sink keeps the comments")
  store.clear()

  -- A comment written while an async sink is still running survives when it
  -- finishes: only the snapshot that was sent is removed.
  store.add("src/a.lua", 1, "in flight")
  send.to_sidekick()
  store.add("src/a.lua", 2, "written meanwhile")
  sink_done(true)
  eq(store.count(), 1, "a comment written during an async send survives")
  eq(store.get_all()[1].text, "written meanwhile", "the sent snapshot is the one removed")
  store.clear()

  -- A sink that returns false without calling done is a failure, not a no-op.
  require("revoir").setup({
    send = {
      sink = function()
        return false
      end,
    },
  })
  store.add("src/a.lua", 4, "sink false")
  send.to_sidekick()
  eq(store.count(), 1, "a sink that returns false keeps the comments")
  store.clear()

  -- A sink that throws is reported as a failed send, not left half-done.
  require("revoir").setup({
    send = {
      sink = function()
        error("boom")
      end,
    },
  })
  store.add("src/a.lua", 4, "sink boom")
  send.to_sidekick()
  eq(store.count(), 1, "a throwing sink keeps the comments")
  store.clear()
  require("revoir").setup({})
  package.loaded["sidekick.cli"] = {
    send = function() end,
  }

  -- Keymap options override defaults, keep unset defaults, and `false`
  -- disables an action. Stub the codediff lifecycle the keymapper reads, as an
  -- inline-layout session: only the modified buffer exists.
  local keymaps = require("revoir.keymaps")
  local km_buf = vim.api.nvim_create_buf(false, true)
  package.preload["codediff.ui.lifecycle"] = function()
    return {
      get_buffers = function()
        return nil, km_buf
      end,
      get_windows = function() end,
    }
  end

  keymaps.setup({ add_comment = "gC", next_comment = false })
  keymaps.setup_keymaps(0)
  local function has_map(lhs, mode)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(km_buf, mode or "n")) do
      if m.lhs == lhs then
        return true
      end
    end
    return false
  end

  eq(has_map("gC"), true, "custom key is buffer-local")
  eq(has_map("gC", "x"), true, "add_comment is also mapped in visual mode")
  eq(has_map("]n", "x"), false, "other keys are not mapped in visual mode")
  eq(has_map("]n"), false, "disabled key is not mapped")
  eq(has_map("[n"), true, "unset key keeps its default")

  keymaps.setup({})
  keymaps.setup_keymaps(0)
  eq(has_map("gC"), false, "reset drops the custom key")
  eq(has_map("]n"), true, "reset restores the default key")
  eq(has_map((vim.g.maplocalleader or "\\") .. "a"), true, "default add_comment uses localleader")
  eq(has_map((vim.g.maplocalleader or "\\") .. "d"), true, "default delete_comment is d")
  eq(has_map((vim.g.maplocalleader or "\\") .. "l"), true, "default list_comments is l")

  keymaps.setup({ edit_comment = "" })
  keymaps.setup_keymaps(0)
  eq(has_map((vim.g.maplocalleader or "\\") .. "e"), false, "empty key is not mapped")

  -- A buffer attached by another source keeps its keys when a codediff session
  -- switches files or closes: only the session's own buffers are torn down.
  local other_buf = vim.api.nvim_create_buf(false, true)
  local function has_map_buf(bufnr, lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
      if m.lhs == lhs then
        return true
      end
    end
    return false
  end
  local add_key = (vim.g.maplocalleader or "\\") .. "a"
  keymaps.attach(other_buf)
  eq(has_map_buf(other_buf, add_key), true, "attach maps a single buffer")
  keymaps.setup_keymaps(0)
  eq(has_map_buf(other_buf, add_key), true, "a session switch keeps another source's keys")
  keymaps.cleanup_session()
  eq(has_map_buf(other_buf, add_key), true, "a session close keeps another source's keys")
  keymaps.cleanup()
  eq(has_map_buf(other_buf, add_key), false, "cleanup drops every attachment")
  vim.api.nvim_buf_delete(other_buf, { force = true })

  keymaps.cleanup()
  package.loaded["codediff.ui.lifecycle"] = nil
  package.preload["codediff.ui.lifecycle"] = nil

  -- Visual range is normalized whichever way the selection was made.
  local comments = require("revoir.comments")

  -- The "already exists" warnings name the configured edit key, and stay quiet
  -- about it when the user disabled that key: never advertise a dead binding.
  local position = require("revoir.position")
  local orig_position_get = position.get
  local existing = store.add("hint.lua", 4, "keep")
  position.get = function()
    return { file = "hint.lua", line = 4, side = "new", scope = nil }
  end
  local warnings = {}
  local prior_notify = vim.notify
  vim.notify = function(msg)
    table.insert(warnings, msg)
  end
  keymaps.setup({ edit_comment = "gE" })
  comments.add_at_cursor()
  eq(#warnings, 1, "adding on an existing comment warns")
  assert(warnings[1]:find("gE", 1, true), "the warning names the configured edit key")
  keymaps.setup({ edit_comment = "" })
  comments.add_at_cursor()
  eq(#warnings, 2, "a disabled edit key still warns")
  assert(not warnings[2]:find("edit it with", 1, true), "a disabled edit key is not advertised")
  vim.notify = prior_notify
  position.get = orig_position_get
  store.delete(existing.id)
  keymaps.setup({})

  vim.fn.setpos("'<", { 0, 12, 1, 0 })
  vim.fn.setpos("'>", { 0, 8, 1, 0 })
  local range_start, range_end = comments._visual_range()
  eq(range_start, 8, "visual range starts at the lower line")
  eq(range_end, 12, "visual range ends at the higher line")

  -- Cursor position: window matching plus the virtual-buffer / inline fallback.
  local cur_win = vim.api.nvim_get_current_win()
  local cur_buf = vim.api.nvim_get_current_buf()
  local buf_lines = {}
  for i = 1, 10 do
    buf_lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(cur_buf, 0, -1, false, buf_lines)
  vim.api.nvim_buf_set_name(cur_buf, "codediff:///repo///HEAD/foo.lua")
  vim.api.nvim_win_set_cursor(cur_win, { 7, 0 })

  local hk = {
    get_session = function()
      return { modified_win = cur_win }
    end,
    get_buffers = function()
      return cur_buf, cur_buf
    end,
    get_paths = function()
      return nil, nil
    end,
    get_windows = function()
      return nil, cur_win
    end,
    get_git_context = function()
      return { git_root = "/repo" }
    end,
  }
  package.loaded["codediff.ui.lifecycle"] = hk
  package.preload["codediff.core.virtual_file"] = function()
    return {
      parse_url = function()
        return "/repo", "HEAD", "foo.lua"
      end,
    }
  end

  -- Inline open: paths are empty, so the path comes from the buffer name.
  hooks.on_file_changed(vim.api.nvim_get_current_tabpage())
  local file, line, side = hooks.get_cursor_position()
  eq(file, "foo.lua", "virtual buffer path resolved from the buffer name")
  eq(line, 7, "cursor position reports the cursor line")
  eq(side, "new", "modified window reports the new side")

  -- Same virtual path, but the cursor sits in the original window.
  hk.get_windows = function()
    return cur_win, nil
  end
  file, line, side = hooks.get_cursor_position()
  eq(file, "foo.lua", "original pane resolves the same path")
  eq(line, 7, "cursor line holds on the original side")
  eq(side, "old", "original window reports the old side")

  -- A real path from get_paths wins over the buffer-name fallback.
  hk.get_windows = function()
    return nil, cur_win
  end
  hk.get_paths = function()
    return nil, { absolute = "/repo/bar.lua" }
  end
  file, line, side = hooks.get_cursor_position()
  eq(file, "bar.lua", "lifecycle path wins when present")
  eq(line, 7, "cursor line holds with a real path")
  eq(side, "new", "real path on the modified side")

  -- Dim targets follow the session's windows: both panes from either pane, and
  -- a window outside the session only itself. The windows, not the lifecycle's
  -- lagging buffer ids, decide.
  local saved_windows = hk.get_windows
  local function scratch_float()
    return vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, {
      relative = "editor",
      width = 4,
      height = 1,
      row = 0,
      col = 0,
      style = "minimal",
    })
  end
  local orig_pane = scratch_float()
  local outside_win = scratch_float()
  hk.get_windows = function()
    return orig_pane, cur_win
  end
  local panes = hooks.panes_for_window(cur_win)
  eq(#panes, 2, "the modified pane reports both panes")
  eq(panes[1], vim.api.nvim_win_get_buf(orig_pane), "the original pane reports its buffer")
  eq(panes[2], cur_buf, "the modified pane reports its buffer")
  eq(#hooks.panes_for_window(orig_pane), 2, "the original pane reports both panes too")
  local alone = hooks.panes_for_window(outside_win)
  eq(#alone, 1, "a window outside the session reports one buffer")
  eq(alone[1], vim.api.nvim_win_get_buf(outside_win), "the lone target is the window's buffer")
  vim.api.nvim_win_close(orig_pane, true)
  vim.api.nvim_win_close(outside_win, true)
  hk.get_windows = saved_windows

  -- `TabClosed` fires for every tab: only the review tab's own close may tear
  -- the session down. Closing an unrelated tab used to drop the add keymaps.
  scoped(function()
    local review_tab = vim.api.nvim_get_current_tabpage()
    hooks.on_file_changed(review_tab)
    keymaps.setup_keymaps(review_tab)
    eq(keymaps.is_attached(cur_buf), true, "the review tab starts with its keys")
    hooks.on_tab_closed()
    eq(keymaps.is_attached(cur_buf), true, "closing an unrelated tab keeps the review keys")
    eq(hooks.get_buffers(), cur_buf, "closing an unrelated tab keeps the session")

    -- Real tabs fire TabEnter, whose deferred _check_session would re-key the
    -- shared store to the mock's fake root later in the suite. Stub it while
    -- the tab dance runs so this test only touches the hooks it is about.
    local revoir = require("revoir")
    local saved_check_session = revoir._check_session
    revoir._check_session = function() end
    vim.cmd("tabnew")
    local closing_tab = vim.api.nvim_get_current_tabpage()
    hooks.on_file_changed(closing_tab)
    keymaps.setup_keymaps(closing_tab)
    vim.cmd("tabclose")
    revoir._check_session = saved_check_session
    eq(hooks.get_buffers(), nil, "closing the review tab tears its session down")
    eq(keymaps.is_attached(cur_buf), false, "the review keys go with the review tab")
    hooks.on_file_changed(review_tab)
    keymaps.setup_keymaps(review_tab)
  end)

  -- The source reports the revision slice of the pane, so a commit review does
  -- not store its comments as working-tree comments.
  hk.get_git_context = function()
    return { git_root = "/repo", original_revision = "abc1234^", modified_revision = "abc1234" }
  end
  eq(codediff_source.position(0).scope, "commit:abc1234", "codediff position carries the pane's scope")
  hk.get_git_context = function()
    return { git_root = "/repo" }
  end
  eq(codediff_source.position(0).scope, nil, "working-tree panes stay unscoped")

  -- Jumping to a comment from another slice: the file can be selected, but a
  -- fixed revision cannot appear there, so the jump says what it cannot show.
  local notes = {}
  local orig_notify = vim.notify
  vim.notify = function(msg)
    table.insert(notes, msg)
  end
  local unshowable = { file = "bar.lua", line = 7, side = "new", scope = "staged", text = "x" }
  codediff_source.jump(unshowable)
  eq(#notes, 1, "a jump to another slice warns")
  assert(notes[1]:find("staged", 1, true), "the warning names the slice")

  -- An explorer re-resolves the file's group on selection, so staged/unstaged
  -- jumps need no warning there; another revision still does.
  notes = {}
  local explorer = { tree = {}, on_file_select = function() end }
  hk.get_explorer = function()
    return explorer
  end
  package.loaded["codediff.ui.explorer.tree"] = {
    get_all_files = function()
      return { { data = { path = "bar.lua" } } }
    end,
  }
  codediff_source.jump(unshowable)
  eq(#notes, 0, "an explorer resolves staged and unstaged without a warning")
  codediff_source.jump({ file = "bar.lua", line = 7, side = "new", scope = "commit:abc1234", text = "x" })
  eq(#notes, 1, "a commit comment in a working-tree review warns")
  assert(notes[1]:find("commit:abc1234", 1, true), "the warning names the commit")
  hk.get_explorer = nil
  package.loaded["codediff.ui.explorer.tree"] = nil
  vim.notify = orig_notify

  -- A history entry diffs a commit against its parent, but the comment is about
  -- the commit: the scope names one revision the agent can `git show`.
  local base_session = hk.get_session
  hk.get_session = function()
    return { panel = { name = "history", data = { parents = { ["abc1234"] = { "def5678" } } } } }
  end
  hk.get_git_context = function()
    return { original_revision = "def5678", modified_revision = "abc1234" }
  end
  eq(hooks.scope_for(0), "commit:abc1234", "a history entry names its commit")
  hk.get_git_context = function()
    return { original_revision = "1111111", modified_revision = "abc1234" }
  end
  eq(hooks.scope_for(0), "rev:1111111..abc1234", "a revision comparison names both sides")
  hk.get_session = base_session
  hk.get_git_context = function()
    return { git_root = "/repo" }
  end

  -- Visual-mode add stores the selection as a range through the popup.
  local popup = require("revoir.popup")
  local popup_open = popup.open
  popup.open = function(_, callback)
    callback("range note")
  end
  vim.fn.setpos("'<", { 0, 2, 1, 0 })
  vim.fn.setpos("'>", { 0, 5, 1, 0 })
  comments.add_range()
  popup.open = popup_open
  local ranged = store.get_at_line("bar.lua", 3, "new")
  assert(ranged, "range comment not stored")
  eq(ranged.line, 2, "range comment starts at the selection start")
  eq(ranged.end_line, 5, "range comment ends at the selection end")
  eq(location.format(ranged), "bar.lua:2-5", "range comment location")
  store.delete(ranged.id)

  -- The popup walks back through the history and returns to the draft. The
  -- draft is filled directly: a headless Neovim stays in normal mode, so typed
  -- characters would be read as normal-mode commands.
  local popup_result = "unset"
  popup.open(nil, function(text)
    popup_result = text or "cancelled"
  end, { "newest", "older" })
  local popup_buf = vim.api.nvim_get_current_buf()
  local function popup_keys(keys)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
  end
  local function popup_text()
    return table.concat(vim.api.nvim_buf_get_lines(popup_buf, 0, -1, false), "\n")
  end
  vim.api.nvim_buf_set_lines(popup_buf, 0, -1, false, { "draft text" })
  popup_keys("<C-p>")
  eq(popup_text(), "newest", "the first history step shows the latest comment")
  popup_keys("<C-p>")
  eq(popup_text(), "older", "the next step shows an older comment")
  popup_keys("<C-n>")
  eq(popup_text(), "newest", "walking forward returns through the history")
  popup_keys("<C-n>")
  eq(popup_text(), "draft text", "walking past the newest restores the draft")
  popup_keys("<Esc>")
  eq(popup_result, "cancelled", "cancelling the popup does not submit the draft")

  -- Editing a comment opens the popup on its text. That text is the draft, not
  -- a past one, so <C-p> must not land on it first and hide the rest of the
  -- history until a second press.
  popup.open("newest", function() end, { "newest", "older" })
  local edit_buf = vim.api.nvim_get_current_buf()
  popup_keys("<C-p>")
  eq(
    table.concat(vim.api.nvim_buf_get_lines(edit_buf, 0, -1, false), "\n"),
    "older",
    "editing the newest comment walks straight to the previous one"
  )
  popup_keys("<C-n>")
  eq(
    table.concat(vim.api.nvim_buf_get_lines(edit_buf, 0, -1, false), "\n"),
    "newest",
    "walking forward offers the edited text again"
  )
  popup_keys("<Esc>")

  -- A draft typed before the first <C-p> is not skipped: the comment text the
  -- popup opened on is still a real history entry.
  popup.open("newest", function() end, { "newest", "older" })
  local redraft_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(redraft_buf, 0, -1, false, { "my edit" })
  popup_keys("<C-p>")
  eq(
    table.concat(vim.api.nvim_buf_get_lines(redraft_buf, 0, -1, false), "\n"),
    "newest",
    "the entry is skipped only while it is still the draft"
  )
  popup_keys("<C-n>")
  eq(
    table.concat(vim.api.nvim_buf_get_lines(redraft_buf, 0, -1, false), "\n"),
    "my edit",
    "the typed draft is restored"
  )
  popup_keys("<Esc>")

  -- The popup history keys come from `keys`, so a user can change or disable
  -- them without touching the review-buffer keys.
  local function popup_has_map(bufnr, lhs)
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "i")) do
      if m.lhs:lower() == lhs:lower() then
        return true
      end
    end
    return false
  end
  popup.setup({ prev_history = "<C-k>", next_history = false })
  popup.open(nil, function() end, { "older" })
  local custom_buf = vim.api.nvim_get_current_buf()
  eq(popup_has_map(custom_buf, "<C-k>"), true, "prev_history honors a custom key")
  eq(popup_has_map(custom_buf, "<C-p>"), false, "a custom key replaces the default")
  eq(popup_has_map(custom_buf, "<C-n>"), false, "next_history = false disables the key")
  popup_keys("<C-k>")
  eq(
    table.concat(vim.api.nvim_buf_get_lines(custom_buf, 0, -1, false), "\n"),
    "older",
    "the custom key walks the history"
  )
  popup_keys("<Esc>")
  popup.setup({})

  -- The popup previews the whole file, opened on the commented rows with a
  -- little context, so the code under the float stays legible.
  local source_buf = vim.api.nvim_create_buf(false, true)
  local source_lines = {}
  for i = 1, 20 do
    source_lines[i] = string.format("line %02d", i)
  end
  vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, source_lines)
  vim.api.nvim_set_current_buf(source_buf)

  vim.bo[source_buf].filetype = "lua"

  local rows_source = require("revoir.sources.buffer")
  local rows_first, rows_last = rows_source.rows({ file = "src/x.lua", line = 10, end_line = 12, side = "new" })
  eq(rows_first, 10, "a range maps to its first buffer row")
  eq(rows_last, 12, "a range maps to its last buffer row")

  local preview_result = "unset"
  local windows_before = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    windows_before[win] = true
  end
  popup.open(nil, function(text)
    preview_result = text or "cancelled"
  end, {}, { label = "src/x.lua:10-11", first = 10, last = 11 })

  local preview_buf
  local preview_win
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    local shown = vim.api.nvim_win_get_buf(win)
    if not windows_before[win] and shown ~= vim.api.nvim_get_current_buf() then
      preview_win, preview_buf = win, shown
    end
  end
  assert(preview_win, "the popup opens a preview window")
  eq(vim.api.nvim_buf_line_count(preview_buf), 20, "the preview holds the whole file")
  eq(vim.api.nvim_win_get_config(preview_win).title[1][1], " src/x.lua:10-11 ", "the preview title names the range")
  eq(vim.bo[preview_buf].modifiable, false, "the preview is read-only")
  eq(vim.bo[preview_buf].filetype, "lua", "the preview takes the file's syntax")
  -- `18` mirrors popup.lua's `height + 8` reserved rows (input, borders, top).
  eq(
    vim.api.nvim_win_get_config(preview_win).height,
    math.max(3, math.min(16, vim.o.lines - 18)),
    "the preview window is a viewport, not the whole file"
  )
  eq(
    vim.api.nvim_win_get_config(preview_win).width,
    math.min(100, math.max(20, vim.o.columns - 4)),
    "the preview shares the wider popup width"
  )
  local view = vim.api.nvim_win_call(preview_win, function()
    return { vim.fn.line("w0"), vim.fn.line("w$") }
  end)
  eq(view[1] <= 10 and view[2] >= 11, true, "the viewport opens on the commented rows")
  local dim_ns = vim.api.nvim_create_namespace("revoir.dim")
  local dim_mark = vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, { details = true })[1]
  assert(dim_mark, "the code behind the popup is dimmed")
  eq(dim_mark[4].hl_group, "RevoirDim", "the dim covers the file with RevoirDim")
  popup_keys("<Esc>")
  eq(#vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {}), 0, "closing the popup undims the code")
  eq(preview_result, "cancelled", "cancelling the popup does not submit")
  eq(vim.api.nvim_win_is_valid(preview_win), false, "the preview closes with the popup")

  -- Every pane the diff reports is dimmed, not just the one the cursor was in.
  local pane_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(pane_buf, 0, -1, false, { "other pane" })
  local real_panes = hooks.panes_for_window
  hooks.panes_for_window = function()
    return { source_buf, pane_buf }
  end
  popup.open(nil, function() end, {}, { label = "src/x.lua:10-11", first = 10, last = 11 })
  assert(vim.api.nvim_buf_get_extmarks(pane_buf, dim_ns, 0, -1, {})[1], "the other pane dims too")
  popup_keys("<Esc>")
  eq(#vim.api.nvim_buf_get_extmarks(pane_buf, dim_ns, 0, -1, {}), 0, "the other pane undims on close")
  hooks.panes_for_window = real_panes
  vim.api.nvim_buf_delete(pane_buf, { force = true })

  -- Closing the input outside the mapped keys (:q, :close, another plugin) must
  -- close the preview and finish the popup, not leave a stale float behind.
  scoped(function()
    local wipe_result = "unset"
    local wipe_before = {}
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      wipe_before[win] = true
    end
    popup.open(nil, function(text)
      wipe_result = text or "cancelled"
    end, {}, { label = "src/x.lua:10", first = 10 })
    local wipe_input = vim.api.nvim_get_current_win()
    local wipe_preview
    for _, win in ipairs(vim.api.nvim_list_wins()) do
      if not wipe_before[win] and win ~= wipe_input then
        wipe_preview = win
      end
    end
    assert(wipe_preview, "the popup opens a preview")
    assert(vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {})[1], "the code is dimmed")
    vim.cmd("close")
    eq(wipe_result, "cancelled", "closing the input finishes the popup")
    eq(vim.api.nvim_win_is_valid(wipe_preview), false, "closing the input closes the preview")
    eq(#vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {}), 0, "closing the input undims the code")

    -- Two open popups on one buffer keep their own dim; closing one must not
    -- restore the code under the other.
    local dim_source_win = vim.api.nvim_get_current_win()
    popup.open(nil, function() end, {}, { label = "src/x.lua:10", first = 10 })
    local outer_input = vim.api.nvim_get_current_win()
    eq(#vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {}), 1, "the first popup dims the code")
    vim.api.nvim_set_current_win(dim_source_win)
    popup.open(nil, function() end, {}, { label = "src/x.lua:10", first = 10 })
    eq(#vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {}), 2, "the second popup dims it too")
    popup_keys("<Esc>")
    eq(#vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {}), 1, "closing one popup keeps the other's dim")
    vim.api.nvim_set_current_win(outer_input)
    popup_keys("<Esc>")
    eq(#vim.api.nvim_buf_get_extmarks(source_buf, dim_ns, 0, -1, {}), 0, "the last close restores the code")

    -- A file switch in codediff while the popup is open dims the pane buffer that
    -- replaced the one dimmed at open.
    local switch_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(switch_buf, 0, -1, false, { "switched" })
    local switch_panes = { source_buf }
    hooks.panes_for_window = function()
      return switch_panes
    end
    popup.open(nil, function() end, {}, { label = "src/x.lua:10", first = 10 })
    local switch_input = vim.api.nvim_get_current_win()
    eq(#vim.api.nvim_buf_get_extmarks(switch_buf, dim_ns, 0, -1, {}), 0, "a pane that arrives later starts undimmed")
    switch_panes = { source_buf, switch_buf }
    vim.api.nvim_exec_autocmds("User", { pattern = "CodeDiffFileSelect", group = "revoir_dim_" .. switch_input })
    assert(vim.api.nvim_buf_get_extmarks(switch_buf, dim_ns, 0, -1, {})[1], "a file switch dims the new pane")
    popup_keys("<Esc>")
    eq(#vim.api.nvim_buf_get_extmarks(switch_buf, dim_ns, 0, -1, {}), 0, "the switched pane undims with the popup")
    hooks.panes_for_window = real_panes
    vim.api.nvim_buf_delete(switch_buf, { force = true })
  end)

  -- The preview takes focus so the whole file can be scrolled, and the toggle
  -- returns to insert mode in the input.
  local scroll_result = "unset"
  local scroll_before = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    scroll_before[win] = true
  end
  popup.open(nil, function(text)
    scroll_result = text or "cancelled"
  end, {}, { label = "src/x.lua:10-11", first = 10, last = 11 })

  local scroll_win
  local input_win = vim.api.nvim_get_current_win()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if not scroll_before[win] and win ~= input_win then
      scroll_win = win
    end
  end
  assert(scroll_win, "the popup opens a preview window")
  popup_keys("<C-w>")
  eq(vim.api.nvim_get_current_win(), scroll_win, "the preview key focuses the preview")
  popup_keys("G")
  eq(vim.api.nvim_win_get_cursor(scroll_win)[1], 20, "the preview scrolls to the last row of the file")
  popup_keys("<C-w>")
  eq(
    vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()),
    vim.api.nvim_win_get_buf(input_win),
    "the preview key returns to the input"
  )
  popup_keys("<C-w>")
  popup_keys("<Esc>")
  eq(scroll_result, "cancelled", "cancelling from the preview cancels the popup")
  eq(vim.api.nvim_win_is_valid(scroll_win), false, "the preview closes from the preview window")

  -- Opening a big file copies only the comment and the rows around it. The
  -- whole file is loaded the first time the preview is browsed, so opening a
  -- comment in a huge file stays cheap.
  local big_buf = vim.api.nvim_create_buf(false, true)
  local big_lines = {}
  for i = 1, 200 do
    big_lines[i] = string.format("big %03d", i)
  end
  vim.api.nvim_buf_set_lines(big_buf, 0, -1, false, big_lines)
  vim.api.nvim_set_current_buf(big_buf)

  local big_before = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    big_before[win] = true
  end
  popup.open(nil, function() end, {}, { label = "src/big.lua:100", first = 100 })
  local big_input = vim.api.nvim_get_current_win()
  local big_win
  local big_preview
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if not big_before[win] and win ~= big_input then
      big_win = win
      big_preview = vim.api.nvim_win_get_buf(win)
    end
  end
  assert(big_win, "the popup opens a preview window")
  eq(vim.api.nvim_buf_line_count(big_preview), 101, "opening copies only the rows around the comment")
  popup_keys("<C-w>")
  eq(vim.api.nvim_buf_line_count(big_preview), 200, "browsing loads the whole file")
  local big_view = vim.api.nvim_win_call(big_win, function()
    return { vim.fn.line("w0"), vim.fn.line("w$") }
  end)
  eq(big_view[1] <= 100 and big_view[2] >= 100, true, "the viewport stays on the comment")
  popup_keys("<Esc>")

  -- The reference key inserts a file path from the configured picker, so a
  -- comment can point at another file without typing the path.
  -- Opening a popup fires the deferred BufEnter attach check; the lifecycle
  -- mock below points at a fake root, so hide it while these popups run and
  -- keep the store keyed to the real test repo.
  local lifecycle_mock = package.loaded["codediff.ui.lifecycle"]
  package.loaded["codediff.ui.lifecycle"] = nil
  local reference = require("revoir.reference")

  reference.setup(function(cb)
    cb("src/x.lua")
  end)
  popup.open(nil, function() end, {})
  local ref_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(ref_buf, 0, -1, false, { "see []" })
  vim.api.nvim_win_set_cursor(0, { 1, 5 })
  popup_keys("<C-f>")
  vim.wait(200, function()
    return table.concat(vim.api.nvim_buf_get_lines(ref_buf, 0, -1, false), "\n") == "see [@src/x.lua ]"
  end, 10)
  eq(
    table.concat(vim.api.nvim_buf_get_lines(ref_buf, 0, -1, false), "\n"),
    "see [@src/x.lua ]",
    "the reference lands at the cursor with a trailing space"
  )
  eq(vim.api.nvim_win_get_cursor(0)[2], 5 + #"@src/x.lua ", "the cursor follows the inserted reference")

  -- The inserted span carries the reference highlight, so it reads as a
  -- reference and not as ordinary text.
  local highlighted
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(ref_buf, -1, 0, -1, { details = true })) do
    if mark[4].hl_group == "RevoirReference" then
      highlighted = mark
    end
  end
  assert(highlighted, "the inserted reference is highlighted")
  eq(highlighted[3], 5, "the highlight starts at the inserted reference")
  eq(highlighted[4].end_col, 5 + #"@src/x.lua", "the highlight covers the inserted reference")
  popup_keys("<Esc>")

  -- A picker that returns something other than a path inserts nothing.
  reference.setup(function(cb)
    cb({ file = "src/x.lua" })
  end)
  popup.open(nil, function() end, {})
  local bad_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(bad_buf, 0, -1, false, { "[]" })
  vim.api.nvim_win_set_cursor(0, { 1, 1 })
  popup_keys("<C-f>")
  vim.wait(100)
  eq(
    table.concat(vim.api.nvim_buf_get_lines(bad_buf, 0, -1, false), "\n"),
    "[]",
    "a non-path reference is not inserted"
  )
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bad_buf, -1, 0, -1, { details = true })) do
    assert(mark[4].hl_group ~= "RevoirReference", "a rejected reference is not highlighted")
  end
  popup_keys("<Esc>")

  -- `reference = false` turns the action off without unbinding the key.
  reference.setup(false)
  popup.open(nil, function() end, {})
  local off_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(off_buf, 0, -1, false, { "[]" })
  vim.api.nvim_win_set_cursor(0, { 1, 1 })
  popup_keys("<C-f>")
  vim.wait(100)
  eq(table.concat(vim.api.nvim_buf_get_lines(off_buf, 0, -1, false), "\n"), "[]", "reference = false inserts nothing")
  popup_keys("<Esc>")

  reference.setup(nil)
  popup.setup({ reference = false })
  popup.open(nil, function() end, {})
  local no_ref_buf = vim.api.nvim_get_current_buf()
  eq(popup_has_map(no_ref_buf, "<C-f>"), false, "reference = false disables the key")
  popup_keys("<Esc>")
  popup.setup({})
  package.loaded["codediff.ui.lifecycle"] = lifecycle_mock

  package.loaded["codediff.core.virtual_file"] = nil
  package.preload["codediff.core.virtual_file"] = nil
  package.loaded["codediff.ui.lifecycle"] = nil

  -- Silence info and warning messages; errors still show so a failed send is
  -- never invisible.
  local reporter = require("revoir.notify")
  local seen = {}
  local prev_notify = vim.notify
  vim.notify = function(msg, level)
    table.insert(seen, { msg = msg, level = level })
  end
  reporter.setup({ silent = true })
  reporter.notify("info", vim.log.levels.INFO)
  reporter.notify("warn", vim.log.levels.WARN)
  reporter.notify("error", vim.log.levels.ERROR)
  eq(#seen, 1, "silent keeps only errors")
  eq(seen[1].level, vim.log.levels.ERROR, "the surviving message is the error")
  reporter.setup({})
  reporter.notify("back", vim.log.levels.INFO)
  eq(#seen, 2, "notifications resume once silent is off")
  vim.notify = prev_notify

  -- A failing send must keep the comments.
  store.add("src/a.lua", 5, "keep me")
  package.loaded["sidekick.cli"] = {
    send = function()
      error("boom")
    end,
  }
  send.to_sidekick()
  eq(store.count(), 1, "failed send keeps comments")

  -- Switching branches in the same repo must not leak comments across branches.
  git("checkout", "-qb", "feature-y")
  store.set_repo(root)
  store.load()
  eq(store.count(), 0, "no leak into another branch")
  store.add("src/a.lua", 1, "branch y note")
  local y_files = vim.fn.glob(vim.fn.stdpath("data") .. "/revoir/*feature-y.json", false, true)
  eq(#y_files, 1, "branch-scoped store file for second branch")

  git("checkout", "-q", "feature-x")
  store.set_repo(root)
  store.load()
  eq(store.count(), 1, "original branch comments survive a branch round-trip")
  eq(store.get_all()[1].text, "keep me", "branch comments are isolated, not merged")

  -- Identity is the repository's first commit, not its path, so a clone
  -- elsewhere opens the same store.
  local clone = vim.fn.tempname()
  vim.fn.system({ "git", "clone", "-q", root, clone })
  assert(vim.v.shell_error == 0, "clone failed")
  vim.fn.system({ "git", "-C", clone, "checkout", "-q", "feature-x" })
  store.set_repo(clone)
  store.load()
  eq(store.count(), 1, "a clone elsewhere shares the store")
  eq(#vim.fn.glob(vim.fn.stdpath("data") .. "/revoir/*feature-x.json", false, true), 1, "the clone adds no store file")
  store.set_repo(root)
  store.load()
  vim.fn.delete(clone, "rf")

  -- Sending: only the index and revisions need the plain `file (scope)` form. A
  -- working-tree scope such as `unstaged` still gets a file reference, and a
  -- file-level commit comment must not short-circuit into one.
  local captured
  package.loaded["sidekick.cli"] = {
    send = function(payload)
      captured = payload.text
    end,
  }
  package.loaded["sidekick.cli.context.location"] = {
    get = function()
      -- A sidekick Text: one line, one chunk. `mention` takes `[1]`.
      return { { { "REF" } } }
    end,
  }
  store.delete(store.get_all()[1].id)
  -- A staged comment can keep a reference while the file has no unstaged edits;
  -- once the working tree moves, the plain form has to name the index.
  vim.fn.writefile({ "one" }, repo .. "/clean.lua")
  git("add", "clean.lua")
  git("commit", "-qm", "clean base")
  vim.fn.writefile({ "one", "two" }, repo .. "/clean.lua")
  git("add", "clean.lua")
  vim.fn.writefile({ "one" }, repo .. "/dirty.lua")
  git("add", "dirty.lua")
  git("commit", "-qm", "dirty base")
  vim.fn.writefile({ "one", "two" }, repo .. "/dirty.lua")
  git("add", "dirty.lua")
  vim.fn.writefile({ "one", "two", "three" }, repo .. "/dirty.lua")

  store.add("src/a.lua", 18, "working tree line")
  store.add("src/a.lua", 19, "unstaged line", "new", nil, "unstaged")
  store.add("src/a.lua", 0, "commit file note", "new", nil, "commit:abc1234")
  store.add("clean.lua", 2, "staged clean note", "new", nil, "staged")
  store.add("dirty.lua", 2, "staged dirty note", "new", nil, "staged")
  send.to_sidekick()
  package.loaded["sidekick.cli.context.location"] = nil

  local chunks = {}
  for _, entry in ipairs(captured) do
    for _, chunk in ipairs(entry) do
      table.insert(chunks, chunk[1])
    end
    table.insert(chunks, "\n")
  end
  local payload = table.concat(chunks)
  local _, refs = payload:gsub("REF", "")
  eq(refs, 3, "unscoped, unstaged, and clean staged comments use a file reference")
  assert(payload:find("dirty.lua:2 (staged)", 1, true), "a staged comment with unstaged edits stays plain")
  assert(not payload:find("clean.lua:2 (staged)", 1, true), "a clean staged comment keeps its reference")
  assert(payload:find("src/a.lua (commit:abc1234)", 1, true), "scoped file comment keeps its scope in the payload")
  assert(payload:find("commit file note", 1, true), "scoped file comment text is sent")
  eq(store.count(), 0, "a successful send clears the comments")

  -- A note outside a diff: any file in the repository is a note surface. The
  -- command records it on the cursor line, a write carries its line along with
  -- the text, and the send payload treats it like any other comment.
  local note_path = repo .. "/note.lua"
  vim.fn.writefile({ "one", "two", "three" }, note_path)
  vim.cmd("edit " .. vim.fn.fnameescape(note_path))
  vim.wait(100)
  vim.api.nvim_win_set_cursor(0, { 2, 0 })

  local buffer_source = require("revoir.sources.buffer")
  eq(buffer_source.matches(0), true, "a normal file in the repo is a note surface")
  local note_position = buffer_source.position(0)
  eq(note_position.file, "note.lua", "note path is repository-relative")
  eq(note_position.line, 2, "note line is the cursor line")
  eq(note_position.scope, nil, "a note is a working-tree comment")

  -- A note uses the cursor of the window it was invoked from, even when the
  -- same file is open in another split.
  scoped(function()
    vim.cmd("split")
    local split_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_cursor(split_win, { 3, 0 })
    vim.cmd("wincmd p")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    eq(buffer_source.position(0).line, 2, "the current split decides the note line")
    vim.api.nvim_win_close(split_win, true)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
  end)

  eq(buffer_source.matches(vim.api.nvim_create_buf(false, true)), false, "a scratch buffer is not a note surface")

  local outside_path = vim.fn.tempname() .. ".lua"
  vim.fn.writefile({ "x" }, outside_path)
  local outside_buf = vim.fn.bufadd(outside_path)
  vim.fn.bufload(outside_buf)
  eq(buffer_source.matches(outside_buf), false, "a file outside the repo is not a note surface")
  vim.api.nvim_buf_delete(outside_buf, { force = true })

  local note_popup = popup.open
  popup.open = function(_, callback)
    callback("this helper is wrong")
  end
  vim.cmd("Revoir note")
  popup.open = note_popup
  vim.wait(100)

  local note = store.get_at_line("note.lua", 2, "new")
  assert(note, "the command adds a note at the cursor line")
  eq(note.text, "this helper is wrong", "note text")
  eq(location.format(note), "note.lua:2", "note location")
  assert(send.generate_markdown():find("note.lua:2", 1, true), "a note is exported in the send payload")

  local note_marked = false
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })) do
    if mark[2] == 1 and mark[4].sign_text then
      note_marked = true
    end
  end
  eq(note_marked, true, "a note draws its mark in a normal buffer")

  -- A line inserted above the note is not a new line number until the write.
  vim.api.nvim_buf_set_lines(0, 0, 0, false, { "-- header" })
  eq(store.get_at_line("note.lua", 2, "new").text, "this helper is wrong", "the stored line holds until the write")
  vim.cmd.write()
  eq(store.get_at_line("note.lua", 3, "new").text, "this helper is wrong", "a write moves the note with its line")
  eq(store.get_at_line("note.lua", 2, "new"), nil, "the old line no longer holds the note")
  assert(send.generate_markdown():find("note.lua:3", 1, true), "the moved note is exported at its new line")

  -- Running the command on an existing note edits it instead of refusing it:
  -- a normal buffer has no add/edit keys.
  popup.open = function(initial_text, callback)
    eq(initial_text, "this helper is wrong", "the command reopens the note under the cursor")
    callback("still wrong")
  end
  vim.cmd("Revoir note")
  popup.open = note_popup
  eq(store.get_at_line("note.lua", 3, "new").text, "still wrong", "the command updates an existing note")

  -- A range keeps its span when its anchor moves.
  local span = store.add("span.lua", 10, "range note", "new", 12)
  store.update_lines({ [span.id] = 14 })
  eq(span.line, 14, "an updated line moves the range start")
  eq(span.end_line, 16, "an updated line keeps the range length")
  store.delete(span.id)

  -- Both ends of a range are anchored, so an insert inside it grows the range
  -- instead of only moving its first line.
  local range_comment = store.add("note.lua", 2, "spans the file", "new", 4)
  buffer_source.refresh(vim.api.nvim_get_current_buf())
  vim.api.nvim_buf_set_lines(0, 2, 2, false, { "inserted" })
  buffer_source.sync(vim.api.nvim_get_current_buf())
  eq(range_comment.line, 2, "a range start follows an insert below it")
  eq(range_comment.end_line, 5, "a range end follows an insert inside it")
  store.delete(range_comment.id)

  -- Opening a file in another repository must not clear a review in flight.
  local other_repo = vim.fn.tempname()
  vim.fn.mkdir(other_repo, "p")
  vim.fn.system({ "git", "-C", other_repo, "init", "-q" })
  assert(vim.v.shell_error == 0, "second repo init")
  vim.fn.writefile({ "other" }, other_repo .. "/other.lua")
  local second_buf = vim.fn.bufadd(other_repo .. "/other.lua")
  vim.fn.bufload(second_buf)
  local review_root = store.root()
  require("revoir")._attach_buffer(second_buf)
  eq(store.root(), review_root, "another repository's file keeps the in-flight review")
  eq(store.count(), 1, "the in-flight review keeps its comments")

  -- `:Revoir note` must not re-key the store away from an in-flight review in
  -- another repository; the note would land in the wrong store.
  scoped(function()
    local note_refused = false
    local saved_note_popup = popup.open
    popup.open = function()
      note_refused = true
    end
    local review_buf = vim.api.nvim_get_current_buf()
    vim.api.nvim_set_current_buf(second_buf)
    vim.cmd("Revoir note")
    vim.api.nvim_set_current_buf(review_buf)
    popup.open = saved_note_popup
    eq(note_refused, false, "a note in another repository is refused while a review is in flight")
    eq(store.root(), review_root, "the refused note keeps the review's repository")
    eq(store.count(), 1, "the refused note keeps the review's comments")
  end)

  vim.api.nvim_buf_delete(second_buf, { force = true })
  vim.fn.delete(other_repo, "rf")

  store.delete(note.id)
  vim.cmd("bwipeout!")

  -- `:'<,'>Revoir note` notes a selection. A normal buffer maps its rows
  -- straight to file lines, so the command range becomes the note's range.
  scoped(function()
    local range_note_path = repo .. "/range-note.lua"
    vim.fn.writefile({ "one", "two", "three", "four" }, range_note_path)
    vim.cmd("edit " .. vim.fn.fnameescape(range_note_path))
    vim.wait(100)
    popup.open = function(_, callback)
      callback("these lines are wrong")
    end
    vim.cmd("2,4Revoir note")
    popup.open = note_popup
    local range_note = store.get_at_line("range-note.lua", 2, "new")
    assert(range_note, "a command range adds a range note")
    eq(range_note.end_line, 4, "the note spans the command range")
    eq(location.format(range_note), "range-note.lua:2-4", "range note location")
    store.delete(range_note.id)
    vim.cmd("bwipeout!")
  end)

  -- A visual-mode mapping that runs `<cmd>Revoir note<cr>` passes no command
  -- range, so the handler must read the live selection instead of the cursor.
  scoped(function()
    local visual_path = repo .. "/visual-note.lua"
    vim.fn.writefile({ "one", "two", "three", "four" }, visual_path)
    vim.cmd("edit " .. vim.fn.fnameescape(visual_path))
    vim.wait(100)
    popup.open = function(_, callback)
      callback("from visual")
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("V2j", true, false, true), "x", false)
    require("revoir")._command({ "note" })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "x", false)
    popup.open = note_popup
    local visual_note = store.get_at_line("visual-note.lua", 1, "new")
    assert(visual_note, "a visual mapping adds a range note")
    eq(visual_note.end_line, 3, "the note spans the visual selection")
    store.delete(visual_note.id)
    vim.cmd("bwipeout!")
  end)

  -- A range that overlaps an existing note edits it and covers the union of
  -- both ranges: a note surface has no delete key, so a selection must never be
  -- refused with no way out.
  scoped(function()
    local overlap_path = repo .. "/overlap-note.lua"
    vim.fn.writefile({ "one", "two", "three", "four", "five" }, overlap_path)
    vim.cmd("edit " .. vim.fn.fnameescape(overlap_path))
    vim.wait(100)
    assert(store.add("overlap-note.lua", 3, "old text", "new", 4), "seeded the overlapping note")
    local initial
    popup.open = function(text, callback)
      initial = text
      callback("new text")
    end
    vim.cmd("2,5Revoir note")
    popup.open = note_popup
    eq(initial, "old text", "the popup shows the note the selection overlaps")
    eq(store.get_at_line("overlap-note.lua", 1, "new"), nil, "the old note is gone")
    local merged = store.get_at_line("overlap-note.lua", 2, "new")
    assert(merged, "the overlapping note is replaced")
    eq(merged.end_line, 5, "the note covers the union of both ranges")
    eq(merged.text, "new text", "the edited text is stored")
    eq(store.count(), 1, "the replaced note is not duplicated")
    store.delete(merged.id)
    vim.cmd("bwipeout!")
  end)

  -- `:Revoir clear` discards this branch's notes without sending and leaves the
  -- buffer open.
  scoped(function()
    local clear_path = repo .. "/clear-note.lua"
    vim.fn.writefile({ "one", "two" }, clear_path)
    vim.cmd("edit " .. vim.fn.fnameescape(clear_path))
    vim.wait(100)
    assert(store.add("clear-note.lua", 2, "discard me"), "seeded a note to clear")
    vim.cmd("Revoir clear")
    eq(store.count(), 0, "clear drops every stored comment")
    eq(store.get_at_line("clear-note.lua", 2, "new"), nil, "clear removes the note")
    vim.cmd("bwipeout!")
  end)

  -- `:Revoir file` adds a file-level comment from a buffer with no review keys,
  -- and reopens it for editing on the next call.
  scoped(function()
    local file_path = repo .. "/file-note.lua"
    vim.fn.writefile({ "one", "two" }, file_path)
    vim.cmd("edit " .. vim.fn.fnameescape(file_path))
    vim.wait(100)
    popup.open = function(_, callback)
      callback("about the whole file")
    end
    vim.cmd("Revoir file")
    local file_note = store.get_file_comment("file-note.lua", nil)
    assert(file_note, "the command adds a file-level note")
    eq(file_note.line, 0, "a file-level note has line 0")
    eq(file_note.text, "about the whole file", "file note text")
    popup.open = function(initial, callback)
      eq(initial, "about the whole file", "the command reopens the file note")
      callback("still about the file")
    end
    vim.cmd("Revoir file")
    popup.open = note_popup
    eq(store.get_file_comment("file-note.lua", nil).text, "still about the file", "the file note is updated")
    store.delete(store.get_file_comment("file-note.lua", nil).id)
    vim.cmd("bwipeout!")
  end)

  -- The commands degrade safely with no review surface: clear drops the loaded
  -- store, and file warns instead of writing.
  scoped(function()
    local scratch = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(scratch)
    assert(store.add("scratch-note.lua", 1, "orphan"), "seeded a note")
    vim.cmd("Revoir clear")
    eq(store.count(), 0, "clear drops the loaded store with no source")

    local file_warnings = {}
    local saved_notify = vim.notify
    vim.notify = function(msg)
      table.insert(file_warnings, msg)
    end
    vim.cmd("Revoir file")
    vim.notify = saved_notify
    eq(#file_warnings, 1, "file warns outside a review surface")
    assert(file_warnings[1]:find("Could not determine file", 1, true), "the warning names the failure")
    eq(store.count(), 0, "file writes nothing outside a review surface")
    vim.api.nvim_buf_delete(scratch, { force = true })
  end)

  -- `:Revoir edit`, `:Revoir delete`, and `:Revoir list` work in an ordinary
  -- file buffer, where no review keymaps are installed.
  scoped(function()
    local command_path = repo .. "/command-note.lua"
    vim.fn.writefile({ "one", "two", "three", "four" }, command_path)
    vim.cmd("edit " .. vim.fn.fnameescape(command_path))
    vim.wait(100)

    popup.open = function(_, callback)
      callback("first draft")
    end
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.cmd("Revoir note")

    popup.open = function(initial, callback)
      eq(initial, "first draft", "edit reopens the note under the cursor")
      callback("second draft")
    end
    vim.cmd("Revoir edit")
    popup.open = note_popup
    eq(store.get_at_line("command-note.lua", 2, "new").text, "second draft", "edit updates the note")

    local saved_select = vim.ui.select
    vim.ui.select = function(_, _, on_choice)
      on_choice("Yes")
    end
    vim.cmd("Revoir delete")
    eq(store.get_at_line("command-note.lua", 2, "new"), nil, "delete removes the note")

    store.add("command-note.lua", 1, "top")
    store.add("command-note.lua", 3, "bottom")
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    vim.ui.select = function(items, _, on_choice)
      local chosen
      for _, item in ipairs(items) do
        if item.comment.line == 1 then
          chosen = item
        end
      end
      on_choice(chosen)
    end
    vim.cmd("Revoir list")
    vim.ui.select = saved_select
    eq(vim.api.nvim_win_get_cursor(0)[1], 1, "list jumps to the chosen comment")

    vim.cmd("Revoir next")
    eq(vim.api.nvim_win_get_cursor(0)[1], 3, "next moves to the following comment")
    vim.cmd("Revoir prev")
    eq(vim.api.nvim_win_get_cursor(0)[1], 1, "prev moves to the preceding comment")

    for _, comment in ipairs(store.get_all()) do
      store.delete(comment.id)
    end
    vim.cmd("bwipeout!")
  end)

  -- Opening an explorer session leaves the cursor in the file list; revoir
  -- only moves into the diff pane when no panel owns the focus.
  local pane = vim.api.nvim_get_current_win()
  vim.cmd("vsplit")
  local other = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(pane)
  local fake_lifecycle = {
    get_panel_view = function()
      return { winid = pane, is_hidden = false }
    end,
    get_session = function()
      return { modified_win = other }
    end,
  }
  hooks._focus_modified_pane(fake_lifecycle, 0)
  eq(vim.api.nvim_get_current_win(), pane, "explorer mode keeps focus in the file list")
  fake_lifecycle.get_panel_view = function()
    return { winid = pane, is_hidden = true }
  end
  hooks._focus_modified_pane(fake_lifecycle, 0)
  eq(vim.api.nvim_get_current_win(), other, "a hidden panel lets the diff pane take focus")
  vim.api.nvim_set_current_win(pane)
  fake_lifecycle.get_panel_view = function()
    return nil
  end
  hooks._focus_modified_pane(fake_lifecycle, 0)
  eq(vim.api.nvim_get_current_win(), other, "without a panel the diff pane takes focus")
  vim.api.nvim_win_close(other, true)

  -- :checkhealth revoir names the plugin internals revoir depends on, so a
  -- codediff API change reports "get_session is missing" instead of failing
  -- later on :CodeDiff. A stub lifecycle with no get_session must surface as an
  -- error naming it.
  local health = require("revoir.health")
  local report = { sections = {}, errors = {} }
  local function record(level)
    return function(msg)
      if level == "start" then
        report.sections[msg] = true
      elseif level == "error" then
        table.insert(report.errors, msg)
      end
    end
  end
  local out = {
    start = record("start"),
    ok = record("ok"),
    warn = record("warn"),
    error = record("error"),
    info = record("info"),
  }

  local key = "codediff.ui.lifecycle"
  local saved_preload, saved_loaded = package.preload[key], package.loaded[key]
  package.preload[key] = function()
    return { get_buffers = function() end }
  end
  package.loaded[key] = nil
  local checked, check_err = pcall(health.check, out)
  package.preload[key], package.loaded[key] = saved_preload, saved_loaded
  assert(checked, ":checkhealth revoir must not raise: " .. tostring(check_err))

  for _, section in ipairs({ "Neovim", "git", "codediff.nvim", "fugitive (vim-fugitive)", "sidekick.nvim (send)" }) do
    assert(report.sections[section], "health check reports the " .. section .. " section")
  end
  local named
  for _, msg in ipairs(report.errors) do
    if msg:find("get_session", 1, true) then
      named = msg
      break
    end
  end
  assert(named, "a missing codediff lifecycle function is reported by name")

  vim.fn.chdir(repo)
  vim.fn.delete(repo, "rf")
  vim.fn.delete(neutral, "rf")
end

local ok, err = xpcall(main, debug.traceback)
if not ok then
  io.stderr:write("revoir tests failed: " .. tostring(err) .. "\n")
  os.exit(1)
end
print("revoir tests: OK")
os.exit(0)
