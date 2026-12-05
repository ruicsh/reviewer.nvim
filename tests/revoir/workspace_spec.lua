-- Notifications, failed sends, branch identity, and reference forms.
return function(t)
  local store = require("revoir.store")
  local send = require("revoir.send")
  local eq = t.eq
  local repo = t.repo
  local git = t.git
  local root = t.root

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
end
