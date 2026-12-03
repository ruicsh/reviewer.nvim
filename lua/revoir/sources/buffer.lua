local M = { name = "buffer", note_surface = true }

local marks = require("revoir.marks")
local store = require("revoir.store")

---Extmarks that follow a note through edits. A normal buffer is not a rendered
---view like a diff or a status buffer, so its line numbers are not derivable
---from the text: they are anchored to the line the note was written on and
---read back on every refresh, then written to the store.
local anchor_ns = vim.api.nvim_create_namespace("revoir.anchor")

---@type table<number, boolean>
local attached = {}

---@type table<number, table<string, { first: number, last?: number }>> comment id -> anchors
local tracked = {}

local augroup = vim.api.nvim_create_augroup("revoir_buffer_source", { clear = true })

---Resolved repository roots, keyed by buffer. A normal buffer enters very
---often, and `git rev-parse` is a subprocess: resolve it once per buffer and
---forget it when the buffer is renamed, unloaded, or wiped.
---@type table<number, string|false>
local roots = {}

---@param bufnr? number
---@return number
local function target(bufnr)
  if bufnr == nil or bufnr == 0 then
    return vim.api.nvim_get_current_buf()
  end
  return bufnr
end

vim.api.nvim_create_autocmd({ "BufFilePost", "BufUnload", "BufWipeout" }, {
  group = augroup,
  callback = function(ev)
    roots[ev.buf] = nil
  end,
})

---@param bufnr number
---@return string|nil
local function name_of(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  return name
end

---Path relative to `root`, with forward slashes. Nil when the file is outside
---the repository.
---@param name string absolute path
---@param root string
---@return string|nil
local function relative(name, root)
  local abs = vim.fn.fnamemodify(name, ":p"):gsub("\\", "/")
  local base = root:gsub("\\", "/"):gsub("/+$", "")
  if abs:sub(1, #base + 1) ~= base .. "/" then
    return nil
  end
  return abs:sub(#base + 2):gsub("/+$", "")
end

---Repository root of a normal buffer, resolved from its directory so the
---store keys off the reviewed repo even when Neovim's cwd is elsewhere.
---@param bufnr? number
---@return string|nil
function M.repo_root(bufnr)
  bufnr = target(bufnr)
  local cached = roots[bufnr]
  if cached ~= nil then
    return cached or nil
  end
  local name = name_of(bufnr)
  if not name then
    roots[bufnr] = false
    return nil
  end
  local dir = vim.fn.fnamemodify(name, ":p:h")
  local out = vim.fn.systemlist({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if vim.v.shell_error ~= 0 or not out[1] or out[1] == "" then
    roots[bufnr] = false
    return nil
  end
  roots[bufnr] = out[1]
  return out[1]
end

---Repository-relative path of the buffer, or nil when it is not a file in the
---repository.
---@param bufnr number
---@param root? string
---@return string|nil
function M.file(bufnr, root)
  local name = name_of(bufnr)
  if not name then
    return nil
  end
  root = root or M.repo_root(bufnr)
  if not root then
    return nil
  end
  return relative(name, root)
end

---A normal file buffer inside the reviewed repository. Scratch buffers, help,
---quickfix, terminal, fugitive views, codediff virtual buffers, and anything
---under `.git` are not note surfaces.
---@param bufnr number
---@return boolean
function M.matches(bufnr)
  bufnr = target(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end
  if vim.bo[bufnr].buftype ~= "" then
    return false
  end
  local name = name_of(bufnr)
  if not name or name:match("^%a[%w+.-]*://") then
    return false
  end
  local ft = vim.bo[bufnr].filetype
  if ft == "fugitive" or ft == "git" then
    return false
  end
  local root = M.repo_root(bufnr)
  local file = root and M.file(bufnr, root)
  if not file or file == ".git" or file:match("^%.git/") then
    return false
  end
  return true
end

---Position at the cursor of a normal file buffer: a working-tree line.
---@param bufnr? number
---@return RevoirPosition|nil
function M.position(bufnr)
  bufnr = target(bufnr)
  local file = M.file(bufnr)
  if not file then
    return nil
  end
  local win = vim.fn.bufwinid(bufnr)
  -- bufwinid is the first window showing the buffer, which may be another
  -- split. A note belongs to the cursor of the window it was invoked from.
  if win == -1 or vim.api.nvim_win_get_buf(vim.api.nvim_get_current_win()) == bufnr then
    win = vim.api.nvim_get_current_win()
  end
  return {
    file = file,
    line = vim.api.nvim_win_get_cursor(win)[1],
    side = "new",
  }
end

---Anchor a line to the buffer so edits above it move the anchor.
---@param bufnr number
---@param line number 1-based file line
---@return number|nil extmark id
local function anchor(bufnr, line)
  if line <= 0 then
    return nil
  end
  local row = line - 1
  if row >= vim.api.nvim_buf_line_count(bufnr) then
    return nil
  end
  return vim.api.nvim_buf_set_extmark(bufnr, anchor_ns, row, 0, { right_gravity = true })
end

---@param bufnr number
---@param mark_id? number
---@return number|nil row 0-based row the mark followed to
local function mark_row(bufnr, mark_id)
  if not mark_id then
    return nil
  end
  local mark = vim.api.nvim_buf_get_extmark_by_id(bufnr, anchor_ns, mark_id, {})
  return mark[1]
end

---@param bufnr number
---@param anchors { first: number, last?: number }
local function drop_marks(bufnr, anchors)
  pcall(vim.api.nvim_buf_del_extmark, bufnr, anchor_ns, anchors.first)
  if anchors.last then
    pcall(vim.api.nvim_buf_del_extmark, bufnr, anchor_ns, anchors.last)
  end
end

---Keep anchors per visible working-tree comment, reusing anchors that already
---followed an edit and dropping anchors of deleted comments. A range gets an
---anchor on both ends, so an insert inside it grows the range instead of only
---moving its first line.
---@param bufnr number
---@param file string
local function track(bufnr, file)
  local map = tracked[bufnr] or {}
  tracked[bufnr] = map

  local wanted = {}
  for _, comment in ipairs(store.get_for_file(file, "new", nil)) do
    if comment.line > 0 then
      wanted[comment.id] = comment
    end
  end

  for id, anchors in pairs(map) do
    local comment = wanted[id]
    if not comment or mark_row(bufnr, anchors.first) == nil then
      drop_marks(bufnr, anchors)
      map[id] = nil
    elseif comment.end_line and comment.end_line > comment.line then
      if not anchors.last or mark_row(bufnr, anchors.last) == nil then
        anchors.last = anchor(bufnr, comment.end_line)
      end
    elseif anchors.last then
      pcall(vim.api.nvim_buf_del_extmark, bufnr, anchor_ns, anchors.last)
      anchors.last = nil
    end
  end

  for id, comment in pairs(wanted) do
    if not map[id] then
      local first = anchor(bufnr, comment.line)
      if first then
        local last
        if comment.end_line and comment.end_line > comment.line then
          last = anchor(bufnr, comment.end_line)
        end
        map[id] = { first = first, last = last }
      end
    end
  end
end

---Move stored line numbers to where their anchors followed the text. This is
---what a write persists: edit above a note, save, and the note now names the
---line it sits on, not the line it was written on.
---@param bufnr number
---@return boolean changed
function M.sync(bufnr)
  local map = tracked[bufnr]
  if not map then
    return false
  end
  local file = M.file(bufnr)
  if not file then
    return false
  end

  local positions = {}
  for _, comment in ipairs(store.get_for_file(file, "new", nil)) do
    local anchors = map[comment.id]
    local row = anchors and mark_row(bufnr, anchors.first)
    if row ~= nil then
      local last_row = anchors.last and mark_row(bufnr, anchors.last)
      positions[comment.id] = {
        line = row + 1,
        end_line = last_row and last_row + 1 or nil,
      }
    end
  end
  return store.update_lines(positions)
end

---Draw the notes of this file and anchor them. A refresh is not a write: the
---anchors may have moved through unsaved edits, so the stored lines only move
---in `sync`, on write.
---@param bufnr number
function M.refresh(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local file = M.file(bufnr)
  if not file then
    return
  end
  marks.render_for_buffer(bufnr, "new", file, nil)
  track(bufnr, file)
end

---Attach note tracking to a file buffer. Idempotent: re-entering a window must
---not stack write callbacks, and a reloaded buffer only needs its anchors
---rebuilt. A modified buffer is not redrawn on entry: its anchors are ahead of
---the stored lines, and re-rendering would put the boxes back until the write.
---@param bufnr number
function M.attach(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if attached[bufnr] then
    if not vim.bo[bufnr].modified then
      M.refresh(bufnr)
    end
    return
  end

  attached[bufnr] = true
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = augroup,
    buffer = bufnr,
    callback = function()
      M.sync(bufnr)
      M.refresh(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = augroup,
    buffer = bufnr,
    callback = function()
      attached[bufnr] = nil
      tracked[bufnr] = nil
    end,
  })
  M.refresh(bufnr)
end

---Buffer row (1-based) of a note.
---@param comment RevoirComment
---@return number|nil
function M.row(comment)
  return comment.line == 0 and 1 or comment.line
end

---First and last buffer rows of a note. A normal buffer holds the file content,
---so a file line is a buffer row and a range maps row for row.
---@param comment RevoirComment
---@return number|nil
---@return number|nil
function M.rows(comment)
  local first = M.row(comment)
  if not first then
    return nil
  end
  if comment.end_line and comment.end_line > comment.line then
    return first, first + (comment.end_line - comment.line)
  end
  return first, first
end

---Open the note's file and put the cursor on it. Only a working-tree comment
---belongs in a normal buffer: a staged or revision comment has to be shown by
---the source that owns that slice.
---@param comment RevoirComment
---@return boolean
function M.jump(comment)
  if comment.scope and comment.scope ~= "" then
    return false
  end
  if not M.matches(0) then
    return false
  end
  local root = store.root()
  if not root then
    return false
  end
  local path = vim.fs.joinpath(root, comment.file)
  if vim.fn.filereadable(path) == 0 then
    return false
  end
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local line = math.min(comment.line == 0 and 1 or comment.line, vim.api.nvim_buf_line_count(0))
  pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  return true
end

return M
