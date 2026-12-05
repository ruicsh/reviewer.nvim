-- Send payload, anchors, sidekick references, and sinks.
return function(t)
  local store = require("revoir.store")
  local send = require("revoir.send")
  local eq = t.eq
  local scoped = t.scoped
  local repo = t.repo
  local git = t.git
  local root = t.root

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
end
