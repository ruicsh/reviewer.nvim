-- Shared fixtures for the revoir test suite. The specs run in one Neovim
-- process, so the repository, the store keying, and the assertion helpers live
-- here and are passed to each spec as `t`.
local M = {}

local store = require("revoir.store")

---@param actual any
---@param expected any
---@param msg string
function M.eq(actual, expected, msg)
  assert(actual == expected, string.format("%s: expected %s, got %s", msg, tostring(expected), tostring(actual)))
end

---Run a test block in its own scope.
---@param fn function
function M.scoped(fn)
  fn()
end

---Create the throwaway repository the suite reviews. The store is keyed to it
---before the first spec runs; store_spec also checks the legacy migration.
function M.new()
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

  return {
    repo = repo,
    git = git,
    root = root,
    neutral = neutral,
    eq = M.eq,
    scoped = M.scoped,
  }
end

---@param t table
function M.teardown(t)
  pcall(vim.fn.chdir, vim.fn.expand("~"))
  vim.fn.delete(t.repo, "rf")
  vim.fn.delete(t.neutral, "rf")
end

return M
