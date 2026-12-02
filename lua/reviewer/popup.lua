local reference = require("reviewer.reference")

local M = {}

---Extmarks that keep the `ReviewerReference` highlight on inserted references.
local reference_ns = vim.api.nvim_create_namespace("reviewer.reference")

local defaults = {
  prev_history = "<C-p>",
  next_history = "<C-n>",
  reference = "<C-f>",
}

---@type { prev_history: string|false, next_history: string|false, reference: string|false }
local config = vim.deepcopy(defaults)

---Override the popup keys. Omitted keys keep their default; `false` or an empty
---string disables that action.
---@param opts? { prev_history?: string|false, next_history?: string|false, reference?: string|false }
function M.setup(opts)
  config = vim.deepcopy(defaults)
  if opts then
    for key in pairs(defaults) do
      if opts[key] ~= nil then
        config[key] = opts[key]
      end
    end
  end
end

---Open the comment input popup. `<C-s>` submits; `<Esc>` or `q` cancels.
---`prev_history` walks back through `history` and `next_history` forward;
---reaching the end restores the draft that was in the buffer before the first
---step.
---@param initial_text? string
---@param callback fun(text: string|nil)
---@param history? string[] past comment texts, newest first
function M.open(initial_text, callback, history)
  local prev_win = vim.api.nvim_get_current_win()
  history = history or {}

  local width = 60
  local height = 8
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"

  local history_key = config.prev_history
  local title = " Comment (<C-s> to submit) "
  if #history > 0 and history_key and history_key ~= "" then
    title = string.format(" Comment (<C-s> submit, %s history) ", history_key)
  end

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    style = "minimal",
    border = "rounded",
    title = title,
    title_pos = "center",
  })

  if initial_text and initial_text ~= "" then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(initial_text, "\n"))
  end

  -- Set after opening so FileType autocmds (spell, ...) apply to this window.
  vim.bo[buf].filetype = "markdown"
  vim.cmd("startinsert")

  local index = 0 ---@type number 0 = the draft in the buffer; n = history[n]
  local draft ---@type string|nil

  local function set_text(text)
    vim.api.nvim_buf_clear_namespace(buf, reference_ns, 0, -1)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
  end

  ---Return to the popup and insert mode at `cursor`. `startinsert` is applied
  ---on the next main-loop pass, and only then does insert mode accept `col ==
  ---len`; setting the cursor first would clamp an end-of-line position to the
  ---last character, which is exactly the off-by-one this avoids. The popup may
  ---have been closed while a picker was open; then there is nothing to return to.
  ---@param cursor? number[] 1-based row, 0-based col of the insertion point
  local function resume_insert(cursor)
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    vim.api.nvim_set_current_win(win)
    vim.cmd("startinsert")
    if cursor then
      vim.schedule(function()
        if vim.api.nvim_win_is_valid(win) then
          vim.api.nvim_win_set_cursor(win, cursor)
        end
      end)
    end
  end

  ---Insert `text` at `cursor`, staying in insert mode. `hl_len` is the prefix
  ---that gets the reference highlight, so a trailing space stays unhighlighted.
  ---Only single-line references are produced, so the line model is enough.
  ---@param text string
  ---@param cursor number[] 1-based row, 0-based col of the insertion point
  ---@param hl_len? number defaults to the whole text
  local function insert_text(text, cursor, hl_len)
    if not (vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(buf)) then
      return
    end
    local row, col = cursor[1], cursor[2]
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
    vim.api.nvim_buf_set_lines(buf, row - 1, row, false, { line:sub(1, col) .. text .. line:sub(col + 1) })
    vim.api.nvim_buf_set_extmark(buf, reference_ns, row - 1, col, {
      end_col = col + (hl_len or #text),
      hl_group = "ReviewerReference",
    })
    resume_insert({ row, col + #text })
  end

  ---Open the reference picker. `<C-f>` is `i_CTRL-F` in insert mode and a picker
  ---needs the cmdline, so leave insert mode first. The cursor is read before
  ---that: `stopinsert` moves it onto the character before the insertion point,
  ---which would place both the reference and the cursor one column early. The
  ---callback can arrive after the picker closes, hence the schedule.
  local function insert_reference()
    local cursor = vim.api.nvim_win_get_cursor(win)
    vim.cmd("stopinsert")
    vim.schedule(function()
      reference.pick(function(ref)
        vim.schedule(function()
          if ref then
            local token = "@" .. ref
            insert_text(token .. " ", cursor, #token)
          else
            resume_insert(cursor)
          end
        end)
      end)
    end)
  end

  ---One step through the history: +1 is older, -1 moves back toward the draft.
  ---An entry equal to the text already in the buffer is skipped: when the popup
  ---opens on an existing comment, that comment is the draft, and landing on it
  ---first would make the key look broken and hide the rest of the list.
  local function step(delta)
    if #history == 0 then
      return
    end
    local current = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if index == 0 and delta > 0 then
      draft = current
    end
    local target = index
    while true do
      local next_index = math.max(0, math.min(#history, target + delta))
      if next_index == target then
        return -- end of the history
      end
      target = next_index
      local shown = target == 0 and (draft or "") or history[target]
      if shown ~= current then
        break
      end
    end
    index = target
    set_text(target == 0 and (draft or "") or history[target])
    vim.cmd("startinsert!")
  end

  local function restore_focus()
    vim.defer_fn(function()
      if prev_win and vim.api.nvim_win_is_valid(prev_win) then
        vim.api.nvim_set_current_win(prev_win)
      end
      vim.cmd("stopinsert")
    end, 10)
  end

  local function close_window()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    restore_focus()
  end

  local function submit()
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local text = table.concat(lines, "\n"):gsub("%s+$", "")
    close_window()
    if text ~= "" then
      callback(text)
    else
      callback(nil)
    end
  end

  local function cancel()
    close_window()
    callback(nil)
  end

  local function map(key, rhs, desc)
    local lhs = config[key]
    if lhs and lhs ~= "" then
      vim.keymap.set({ "i", "n" }, lhs, rhs, { buffer = buf, noremap = true, desc = desc })
    end
  end

  map("prev_history", function()
    step(1)
  end, "Older comment")
  map("next_history", function()
    step(-1)
  end, "Newer comment")
  map("reference", insert_reference, "Insert a file reference")
  vim.keymap.set({ "i", "n" }, "<C-s>", submit, { buffer = buf, noremap = true })
  vim.keymap.set("n", "<CR>", submit, { buffer = buf, noremap = true })
  vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, noremap = true })
  vim.keymap.set("n", "q", cancel, { buffer = buf, noremap = true })
end

return M
