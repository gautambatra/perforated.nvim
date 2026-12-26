-- M1 daily-driver flows against a real p4d: check-out prompt, sticky CL, add on write, revert,
-- diff, hunks, quickfix lists, statusline, stale detection and toasts.
local H = require('tests.helpers')
local P = require('tests.helpers.p4d')
local T = MiniTest.new_set()

local child, server, root, bob_root

local FILES = {
  ['a.txt'] = 'one\ntwo\nthree\nfour\nfive\n',
  ['b.txt'] = 'bee\n',
  ['src/c.txt'] = 'see\n',
}

local function setup(config)
  server = P.new()
  root = server.dir .. '/ws'
  server:client('alice_ws', root)
  server:submit_files('alice_ws', root, FILES, 'initial')
  server:p4config(root, 'alice_ws')
  bob_root = server.dir .. '/bob'
  server:client('bob_ws', bob_root, 'bob')
  server:p4({ 'sync' }, { client = 'bob_ws', user = 'bob', cwd = bob_root })
  child = H.child({
    env = { P4CONFIG = '.p4config' },
    config = vim.tbl_deep_extend('force', {
      p4 = P.p4,
      checkout = { prompt_grace = 0 },
      startup_check = true,
      poll = { interval = 0 },
    }, config or {}),
  })
end

local function edit(rel)
  child.cmd('edit ' .. root .. '/' .. rel)
end

local function wait(expr, ms)
  H.eq(H.wait(child, expr, ms or 15000), true)
end

local function status()
  return child.lua_get([[(require('perforated.buffer').get() or {}).status]])
end

--- Wait until the child sits in the modal prompt (getchar).
local function wait_prompt()
  local ok = vim.wait(10000, function()
    return child.lua_get([[require('perforated.ui.float').active ~= nil]])
  end, 20)
  H.eq(ok, true)
end

local function opened()
  local out = server:p4({ '-ztag', 'opened' }, { client = 'alice_ws', cwd = root }).stdout
  local files = {}
  for depot, change in out:gmatch('%.%.%. depotFile (%S+).-%.%.%. change (%S+)') do
    files[depot] = change
  end
  return files
end

T['checkout'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      if not P.available() then
        MiniTest.skip('p4/p4d not available (make deps)')
      end
      setup()
    end,
    post_case = function()
      child.stop()
    end,
  },
})

T['checkout']['unopened file is clean and read-only; statusline shows #have'] = function()
  edit('a.txt')
  wait(
    [[require('perforated.buffer').get() and require('perforated.buffer').get().status == 'clean']]
  )
  H.eq(child.bo.readonly, true)
  H.eq(child.lua_get('vim.b.perforated_status'), 'alice_ws #1')
end

T['checkout']['first change prompts; <CR> checks out to default; signs appear'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/a.txt'], 'default')
  H.eq(child.bo.readonly, false)
  H.eq(child.api.nvim_get_current_line(), 'ne')
  wait([[#require('perforated.buffer').get().hunks == 1]])
  local marks = child.lua_get(
    [[vim.api.nvim_buf_get_extmarks(0, require('perforated.signs').ns, 0, -1, { details = true })]]
  )
  H.eq(#marks, 1)
  H.eq(marks[1][4].sign_hl_group, 'PerforatedChange')
  H.eq(marks[1][4].sign_text, '~ ') -- +/~/- by default, not bars
  -- Client, action@CL, the modified marker and the revision; line counts only via {diff}.
  wait([[vim.b.perforated_status:match('^alice_ws .*edit@default ' .. vim.pesc(
    require('perforated.ui.icons').glyph('modified')) .. ' #1$') ~= nil]])
  child.lua([[require('perforated.config').set({ statusline = { format = '{action} {diff}' } })
    require('perforated.status').update(vim.api.nvim_get_current_buf())]])
  wait([[vim.b.perforated_status:match('edit@default ~1$') ~= nil]])
end

T['checkout']['n creates a changelist which becomes sticky for the next file'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('n')
  H.eq(H.wait(child, [[vim.bo.filetype == 'perforated-description']]), true)
  child.type_keys('Fix the parser', '<C-s>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  local cl = opened()['//depot/a.txt']
  H.neq(cl, 'default')
  H.eq(child.lua_get([[require('perforated').workspace().sticky_cl]]), cl)

  edit('b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/b.txt'], cl)
end

T['checkout']['s skips: buffer stays modified, read-only, not opened'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('s')
  H.eq(child.lua_get([[require('perforated.ui.float').active]]), vim.NIL)
  H.eq(child.bo.readonly, true)
  H.eq(child.bo.modified, true)
  H.eq(opened()['//depot/a.txt'], nil)
end

T['checkout']['c offers "+ new changelist…" at the end of the list'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua([[
    vim.ui.select = function(items, opts, cb)
      _G.labels = vim.tbl_map(opts.format_item, items)
      cb(items[#items])
    end
  ]])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('c')
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('Created from the picker', '<C-s>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  local labels = child.lua_get('_G.labels')
  H.eq(labels[1], 'default')
  H.eq(labels[#labels], '+ new changelist…')
  local cl = opened()['//depot/a.txt']
  H.neq(cl, 'default')
  H.eq(child.lua_get([[require('perforated').workspace().sticky_cl]]), cl)
end

T['checkout']['cancelling the picker is "not now": :e! and a new edit prompt again'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua([[vim.ui.select = function(_, _, cb) cb(nil) end]])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('c')
  -- The picker opens after an async `p4 changes`; wait for the cancellation to land.
  wait([[vim.bo.readonly == true]])
  H.eq(opened()['//depot/a.txt'], nil)
  child.cmd('edit!')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/a.txt'], 'default')
end

T['checkout']['<Esc> dismisses without skipping the buffer'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<Esc>')
  H.eq(child.bo.readonly, true)
  H.eq(child.lua_get([[require('perforated.checkout')._state(0).skip]]), vim.NIL)
end

T['checkout']['keys typed during the grace period are replayed as text'] = function()
  child.stop()
  setup({ checkout = { prompt_grace = 400 } })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('I', 'X')
  wait_prompt()
  child.type_keys('YZ') -- within the grace period: text, not choices
  vim.uv.sleep(500)
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.type_keys('<Esc>')
  H.eq(child.api.nvim_get_current_line(), 'XYZone')
end

T['checkout']['write right after choosing waits for the in-flight edit'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  child.cmd('write')
  H.eq(child.bo.modified, false)
  H.eq(table.concat(vim.fn.readfile(root .. '/a.txt'), '\n'):sub(1, 3), 'ne\n')
  H.eq(opened()['//depot/a.txt'], 'default')
end

--- Wrap p4 so some commands are slow: `slow` maps a command (`edit`, `fstat`, `change`) to
--- seconds. A number alone slows `p4 edit`.
---@param slow number|table<string, number>
local function slow_p4(slow)
  if type(slow) == 'number' then
    slow = { edit = slow }
  end
  local cases = {}
  for cmd, secs in pairs(slow) do
    cases[#cases + 1] = ('  *" %s "*|*" %s") sleep %s;;\n'):format(cmd, cmd, secs)
  end
  local wrapper = server.dir .. '/slow-p4'
  H.write(
    wrapper,
    ('#!/bin/sh\ncase "$*" in\n%sesac\nexec %s "$@"\n'):format(table.concat(cases), P.p4)
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    'vim.g.perforated = vim.tbl_extend("force", vim.g.perforated, { p4 = ... })',
    { wrapper }
  )
  child.lua([[require('perforated.config').reload()]])
end

local function on_disk(rel)
  return table.concat(vim.fn.readfile(root .. '/' .. rel), '\n')
end

T['checkout']['a write that outlasts the wait is refused, not raced; :wq stays'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  slow_p4(2)
  child.lua([[require('perforated.checkout').WRITE_WAIT_MS = 400]])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  child.cmd('silent! wq')
  H.eq(child.lua_get('vim.v.errmsg'):find('E505', 1, true) ~= nil, true)
  H.eq(child.bo.modified, true)
  H.eq(on_disk('a.txt'):sub(1, 3), 'one')
  H.eq(H.wait_message(child, 'p4 edit of a.txt is still running'), true)
  -- Once p4 has opened it, the file is writable again and :w goes through.
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(vim.fn.filewritable(root .. '/a.txt'), 1)
  child.cmd('write')
  H.eq(child.bo.modified, false)
  H.eq(on_disk('a.txt'):sub(1, 3), 'ne\n')
  H.eq(opened()['//depot/a.txt'], 'default')
end

T['checkout']['Ctrl-C stops the wait; the file is left as it was'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  slow_p4(3)
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  -- What the wait echoes (headless nightly's screen doesn't show it, a real TUI does).
  child.lua([[_G.echoed = {}
    local echo = vim.api.nvim_echo
    vim.api.nvim_echo = function(chunks, ...)
      table.insert(_G.echoed, chunks[1] and chunks[1][1] or '')
      return echo(chunks, ...)
    end]])
  child.type_keys(':w<CR>')
  vim.uv.sleep(300)
  H.eq(
    child.lua_get('_G.echoed')[1],
    'Waiting for p4 edit of a.txt before writing… (Ctrl-C to stop)'
  )
  -- The refused write is Neovim's E505 (raised here by type_keys).
  local ok, err = pcall(child.type_keys, '<C-c>')
  H.eq(ok, false)
  H.neq(tostring(err):find('E505', 1, true), nil)
  H.eq(H.wait_message(child, 'p4 edit of a.txt is still running'), true)
  H.eq(child.bo.modified, true)
  H.eq(on_disk('a.txt'):sub(1, 3), 'one')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(vim.fn.filewritable(root .. '/a.txt'), 1)
end

--- Record each plugin message with what the buffer showed when it came (B12: the message
--- comes last).
local function record_messages()
  child.lua([[_G.said = {}
    local toast = require('perforated.ui.toast')
    local notify = toast.notify
    toast.notify = function(msg, ...)
      local st = require('perforated.buffer').get(0) or {}
      table.insert(_G.said, { msg = msg, status = st.status, base = st.base ~= nil,
        ro = vim.bo.readonly, busy = #vim.tbl_filter(function(t) return t.busy end,
          toast.visible()) })
      return notify(msg, ...)
    end]])
end

---@param pat string
---@return table?
local function said(pat)
  for _, m in ipairs(child.lua_get('_G.said')) do
    if m.msg:find(pat, 1, true) then
      return m
    end
  end
end

--- The menu doesn't come up within `ms`.
local function no_prompt(ms)
  H.eq(
    child.lua_get(
      ('vim.wait(%d, function() return require("perforated.ui.float").active ~= nil end, 10)'):format(
        ms
      )
    ),
    false
  )
end

-- B12: `i` brings the menu up before anything is typed (the buffer is still unmodified), so the
-- first character after it is the buffer's first change. Typed once `p4 edit` has answered but
-- before the buffer shows the file opened, it used to bring the menu back; Esc on that one made
-- the file read-only for good and said the check-out was cancelled.
T['checkout']['typing while a check-out finishes never brings the menu back'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  slow_p4({ edit = 0.5, fstat = 1 })
  record_messages()
  child.type_keys('i')
  wait_prompt()
  child.type_keys('<CR>')
  -- p4 edit has answered; the follow-up fstat hasn't.
  wait([[require('perforated.checkout')._state(0).pending == false]])
  H.eq(child.lua_get([[require('perforated.buffer').get().status]]), 'clean')
  H.eq(said('edit: 1 file'), nil) -- not before the buffer shows it
  child.type_keys('a')
  no_prompt(300)
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(H.wait_message(child, 'edit: 1 file'), true)
  child.type_keys('<Esc>')
  H.eq(child.bo.readonly, false)
  H.eq(child.api.nvim_get_current_line(), 'aone')
  H.eq(opened()['//depot/a.txt'], 'default')
  H.eq(said('cancelled'), nil)
  -- The message came last: the file shown opened, its base loaded, the busy pop-up gone.
  local m = said('edit: 1 file')
  H.eq({ m.status, m.base, m.ro, m.busy }, { 'opened', true, false, 0 })
  H.eq(child.lua_get([[require('perforated.checkout')._state(0).checking]]), vim.NIL)
end

T['checkout']['typing while c lists the changelists never brings the menu back'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  slow_p4({ changes = 1 })
  child.lua([[vim.ui.select = function(items, _, cb) cb(items[1]) end]]) -- default
  child.type_keys('i')
  wait_prompt()
  child.type_keys('c', 'a') -- `p4 changes` still running: the buffer has the keys
  no_prompt(300)
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.type_keys('<Esc>')
  H.eq(opened()['//depot/a.txt'], 'default')
  H.eq(child.bo.readonly, false)
  H.eq(child.api.nvim_get_current_line(), 'aone')
end

T['checkout']['writing again while an add finishes never brings the menu back'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  slow_p4({ fstat = 1 })
  record_messages()
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.cmd('write')
  wait_prompt()
  child.type_keys('<CR>')
  -- p4 add has answered; the follow-up fstat hasn't.
  wait([[vim.iter(require('perforated.core.log').entries()):any(function(e)
    return vim.tbl_contains(e.argv, 'add') end)]])
  H.eq(child.lua_get([[require('perforated.buffer').get().status]]), 'new')
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresher' })
  child.cmd('write')
  no_prompt(300)
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/new.txt'], 'default')
  local m = said('add: 1 file')
  H.eq(m and m.status, 'opened')
end

--- Has the child Neovim exited? (Its RPC channel is gone.)
local function exited(ms)
  return vim.wait(ms or 5000, function()
    return not pcall(child.lua_get, '1')
  end, 50)
end

--- The text of the floats on screen (the open menu's among them).
local MENU_TEXT = [[(function()
  local out = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= '' then
      vim.list_extend(out, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false))
    end
  end
  return table.concat(out, '\n')
end)()]]

-- B16: `:x` on a new file scheduled the add question, then quit; Neovim ran the question while
-- shutting down, where the menu is never drawn (border and title only), and hung there until a
-- key. Now the quit waits for the answer, with the whole menu.
T['checkout'][':x on a new file asks before quitting; adding it then quits'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.type_keys(':x<CR>')
  wait_prompt()
  H.eq(child.lua_get('vim.v.exiting'), vim.NIL) -- asked before the exit, not during it
  local text = child.lua_get(MENU_TEXT)
  for _, item in ipairs({ 'Add to', 'choose changelist…', 'new changelist…' }) do
    H.neq(text:find(item, 1, true), nil)
  end
  child.type_keys('<CR>')
  H.eq(exited(), true)
  H.eq(opened()['//depot/new.txt'], 'default')
end

T['checkout'][':x on a new file: not now quits without adding'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.type_keys(':x<CR>')
  wait_prompt()
  pcall(child.type_keys, '<Esc>') -- (it quits at once: type_keys may find the channel closed)
  H.eq(exited(), true)
  H.eq(opened()['//depot/new.txt'], nil)
  H.eq(vim.fn.readfile(root .. '/new.txt'), { 'fresh' }) -- written all the same
end

T['checkout'][':x on a new file: a failed add keeps Neovim open and says so'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  -- p4 add for a client that doesn't exist: refused
  local wrapper = server.dir .. '/fail-add-p4'
  H.write(
    wrapper,
    ('#!/bin/sh\ncase " $* " in *" add "*) exec %s -c nosuch_client "$@";; esac\nexec %s "$@"\n'):format(
      P.p4,
      P.p4
    )
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    'vim.g.perforated = vim.tbl_extend("force", vim.g.perforated, { p4 = ... })',
    { wrapper }
  )
  child.lua([[require('perforated.config').reload()]])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.type_keys(':x<CR>')
  wait_prompt()
  child.type_keys('<CR>')
  H.eq(H.wait_message(child, 'Neovim stayed open: adding new.txt failed'), true)
  H.eq(exited(300), false)
end

T['checkout'][':x with another window open closes that window and asks there'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.cmd('vsplit ' .. root .. '/a.txt')
  child.cmd('wincmd p') -- back to new.txt
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.type_keys(':x<CR>')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get(vim.fn.bufnr('new.txt')) or {}).status == 'opened']])
  H.eq(exited(300), false)
  H.eq(#child.api.nvim_list_wins() >= 1, true)
  H.eq(vim.fs.basename(child.api.nvim_buf_get_name(0)), 'a.txt')
end

T['checkout']['an answer after the file was opened elsewhere changes nothing'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  record_messages()
  child.type_keys('x')
  wait_prompt()
  -- Opened from outside (P4V, a terminal) while the menu is up; the plugin hears of it.
  server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  child.lua([[require('perforated.buffer').refresh(vim.api.nvim_get_current_buf())]])
  wait([[require('perforated.buffer').get().status == 'opened']])
  child.type_keys('<Esc>')
  H.eq(child.bo.readonly, false)
  H.eq(said('cancelled'), nil)
end

-- B12b: the follow-up `fstat` and the base `print` used to come after `p4 edit`, one after the
-- other. The record now comes from p4 edit's own answer, the base is printed while the menu is up.
T['checkout']['after p4 edit, a check-out asks p4 nothing more'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.wait_idle(child)
  record_messages()
  child.type_keys('x')
  wait_prompt()
  -- The menu is up: the base is on its way already.
  wait([[vim.iter(require('perforated.core.log').entries()):any(function(e)
    return vim.tbl_contains(e.argv, 'print') end)]])
  child.lua([[require('perforated.core.log').clear()]])
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(H.wait_message(child, 'edit: 1 file'), true)
  H.wait_idle(child)
  H.eq(H.p4_subcommands(child), { 'edit' })
  local m = said('edit: 1 file')
  H.eq({ m.status, m.base }, { 'opened', true })
  wait([[#require('perforated.buffer').get().hunks == 1]])
  -- The record is what fstat says.
  local rec = child.lua_get([[require('perforated.buffer').get().rec]])
  local out = server:p4({ '-ztag', 'fstat', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  for _, f in ipairs({ 'depotFile', 'haveRev', 'headRev', 'action', 'change', 'type' }) do
    H.eq(rec[f], out.stdout:match('%.%.%. ' .. f .. ' (%S+)'))
  end
  H.eq(child.lua_get([[require('perforated').workspace().opened['//depot/a.txt'].action]]), 'edit')
end

T['checkout']['a later change without its record makes the follow-up ask p4'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.wait_idle(child)
  local function follow_up(second)
    child.lua(
      [[local co, st = require('perforated.checkout'), require('perforated.buffer').get()
      require('perforated.core.log').clear()
      local rec = vim.tbl_extend('force', {}, st.rec, { action = 'edit', change = 'default' })
      co.changed(st.ws, { files = { st.path }, records = { [st.key] = rec } })
      if ... then co.changed(st.ws, { files = { st.path } }) end]],
      { second }
    )
    H.wait_idle(child)
    return H.p4_subcommands(child)
  end
  H.eq(vim.tbl_contains(follow_up(false), 'fstat'), false) -- the record it was given answers
  H.eq(child.lua_get([[require('perforated.buffer').get().status]]), 'opened')
  H.eq(vim.tbl_contains(follow_up(true), 'fstat'), true) -- the newer event didn't say: ask
  H.eq(child.lua_get([[require('perforated.buffer').get().status]]), 'clean') -- p4: not opened
end

T['checkout']['a stale file is asked about after p4 edit'] = function()
  server:p4({ 'edit', bob_root .. '/a.txt' }, { client = 'bob_ws', user = 'bob', cwd = bob_root })
  H.write(bob_root .. '/a.txt', 'bob was here\n')
  server:p4({ 'submit', '-d', 'bob change' }, { client = 'bob_ws', user = 'bob', cwd = bob_root })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.wait_idle(child)
  child.type_keys('x')
  wait_prompt()
  H.wait_idle(child)
  child.lua([[require('perforated.core.log').clear()]])
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.wait_idle(child)
  -- #1 of #2: the type opened is #1's, which only fstat knows.
  H.eq(vim.tbl_contains(H.p4_subcommands(child), 'fstat'), true)
  local rec = child.lua_get([[require('perforated.buffer').get().rec]])
  H.eq({ rec.haveRev, rec.headRev, rec.action }, { '1', '2', 'edit' })
end

T['checkout']['p4 edit flipping the mode bit does not trigger a file-changed prompt'] = function()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  -- What the plugin answers Neovim (over RPC a dialog doesn't block, so ask the answer).
  child.lua([[_G.fcs = {}
    vim.api.nvim_create_autocmd('FileChangedShell', { callback = function()
      table.insert(_G.fcs, vim.v.fcs_reason .. '/' .. vim.v.fcs_choice)
    end })]])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(child.bo.modified, true)
  -- Unsaved edits + only the permissions changed: Neovim says "conflict" (W12); not asked.
  child.cmd('checktime')
  H.eq(child.lua_get('_G.fcs'), { 'conflict/' })
  H.eq(child.cmd_capture('messages'):find('W1[26]', 1), nil)
  -- A real change (newer modification time) still asks.
  child.lua('_G.fcs = {}')
  local t = os.time() + 5
  vim.uv.fs_utime(root .. '/a.txt', t, t)
  child.cmd('checktime')
  H.eq(child.lua_get('_G.fcs'), { 'conflict/ask' })
end

T['checkout']['new file: add prompt on write'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.cmd('write')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/new.txt'], 'default')
  wait(
    [[vim.b.perforated_status == ' add@default +1' or vim.b.perforated_status:find('add@default')]]
  )
end

T['checkout']['add prompt: s = do not ask again for this file, even after reopening'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.cmd('write')
  wait_prompt()
  child.type_keys('s')
  H.eq(child.lua_get([[require('perforated.ui.float').active]]), vim.NIL)
  -- Wiped and opened again (a new buffer): still not asked.
  child.cmd('bwipeout!')
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh', 'er' })
  child.cmd('write')
  vim.uv.sleep(500)
  H.eq(child.lua_get([[require('perforated.ui.float').active]]), vim.NIL)
  H.eq(opened()['//depot/new.txt'], nil)
  -- Another new file is still asked about.
  edit('other.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'x' })
  child.cmd('write')
  wait_prompt()
  child.type_keys('<Esc>')
end

T['checkout']['add prompt: s holds when the server turns out case-insensitive afterwards'] = function()
  -- (macOS: `p4 info` can answer after the prompt; keys are case-folded from then on.)
  edit('New.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.cmd('write')
  wait_prompt()
  child.type_keys('s')
  child.lua([[
    local ws = require('perforated').workspace()
    ws.icase = true
    require('perforated.buffer').rekey(ws)
  ]])
  child.cmd('bwipeout!')
  edit('New.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh', 'er' })
  child.cmd('write')
  vim.uv.sleep(500)
  H.eq(child.lua_get([[require('perforated.ui.float').active]]), vim.NIL)
end

T['checkout'][':w <new name> offers to add the new file, not the buffer'] = function()
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'fresh' })
  child.cmd('write ' .. root .. '/copy.txt')
  wait_prompt()
  child.type_keys('<CR>')
  H.eq(H.wait(child, 'false', 1500), false)
  local o = opened()
  H.eq(o['//depot/copy.txt'], 'default')
  H.eq(o['//depot/new.txt'], nil)
  H.eq(child.api.nvim_buf_get_name(0), root .. '/new.txt') -- the buffer is still new.txt

  -- From a depot file too (it isn't 'new' itself): the written copy is offered.
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.cmd('write ' .. root .. '/copy2.txt')
  wait_prompt()
  child.type_keys('<CR>')
  H.eq(H.wait(child, 'false', 1500), false)
  H.eq(opened()['//depot/copy2.txt'], 'default')
  H.eq(opened()['//depot/a.txt'], nil)
end

T['checkout']['check-out and add show a centred busy pop-up while p4 works'] = function()
  child.lua([[
    local toast = require('perforated.ui.toast')
    local busy = toast.busy
    _G.busy = {}
    toast.busy = function(msg)
      local close = busy(msg)
      local entry = { msg = msg, open = true }
      table.insert(_G.busy, entry)
      return function() entry.open = false; close() end
    end
  ]])
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  edit('new.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.cmd('write')
  wait_prompt()
  child.type_keys('<CR>')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  -- (the state can arrive in the same moment p4 answers, just before the pop-up closes)
  wait('#_G.busy == 2 and not _G.busy[2].open')
  H.eq(child.lua_get('_G.busy'), {
    { msg = 'Checking out a.txt…', open = false },
    { msg = 'Opening new.txt for add…', open = false },
  })
end

T['ops'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      if not P.available() then
        MiniTest.skip('p4/p4d not available (make deps)')
      end
      setup()
      server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
      H.write(root .. '/a.txt', 'one\nTWO\nthree\nfour\nfive\nsix\n')
      edit('a.txt')
      wait([[#((require('perforated.buffer').get() or {}).hunks or {}) == 2]])
    end,
    post_case = function()
      child.stop()
    end,
  },
})

T['ops']['hunk navigation, preview and reset'] = function()
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.lua([[require('perforated.signs').nav(true)]])
  H.eq(child.api.nvim_win_get_cursor(0)[1], 2)
  child.lua([[require('perforated.signs').nav(true)]])
  H.eq(child.api.nvim_win_get_cursor(0)[1], 6)
  child.lua([[require('perforated.signs').nav(true)]]) -- wraps
  H.eq(child.api.nvim_win_get_cursor(0)[1], 2)
  local win = child.lua([[return require('perforated.signs').preview()]])
  H.eq(
    child.api.nvim_buf_get_lines(child.api.nvim_win_get_buf(win), 0, -1, false),
    { '-two', '+TWO' }
  )
  child.lua([[require('perforated.signs').reset()]])
  H.eq(child.api.nvim_buf_get_lines(0, 1, 2, false), { 'two' })
  wait([[#require('perforated.buffer').get().hunks == 1]])
  child.cmd('undo')
  wait([[#require('perforated.buffer').get().hunks == 2]])
end

T['ops']['the hunk preview closes on <Esc>, and the buffer gets its own <Esc> back'] = function()
  child.lua([[vim.keymap.set('n', '<Esc>', function() _G.mine = true end, { buffer = 0 })]])
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  local win = child.lua([[return require('perforated.signs').preview()]])
  H.eq(child.api.nvim_win_is_valid(win), true)
  child.type_keys('<Esc>')
  H.eq(child.api.nvim_win_is_valid(win), false)
  H.eq(child.lua_get('_G.mine'), vim.NIL) -- that <Esc> closed the preview, nothing else
  child.type_keys('<Esc>')
  H.eq(child.lua_get('_G.mine'), true) -- the user's mapping is back
end

local function floats()
  return child.lua_get([[#vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= '' end, vim.api.nvim_list_wins())]])
end

T['ops']['previewing the same hunk again moves into the open preview; q goes back'] = function()
  child.lua([[vim.keymap.set('n', '<Esc>', function() _G.mine = true end, { buffer = 0 })]])
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  local file_win = child.api.nvim_get_current_win()
  local win = child.lua([[return require('perforated.signs').preview()]])
  H.eq(child.lua([[return require('perforated.signs').preview()]]), win)
  H.eq(floats(), 1)
  H.eq(child.api.nvim_get_current_win(), win) -- in the preview, which stays open
  child.type_keys('j')
  H.eq(child.api.nvim_win_is_valid(win), true)
  child.type_keys('q')
  H.eq(child.api.nvim_win_is_valid(win), false)
  H.eq(child.api.nvim_get_current_win(), file_win)
  H.eq(floats(), 0)
  child.type_keys('<Esc>')
  H.eq(child.lua_get('_G.mine'), true) -- the user's own <Esc>, not a preview's
end

T['ops']['leaving the entered preview closes it'] = function()
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  local win = child.lua([[return require('perforated.signs').preview()]])
  child.lua([[require('perforated.signs').preview()]])
  child.cmd('wincmd p')
  H.eq(child.api.nvim_win_is_valid(win), false)
  H.eq(floats(), 0)
end

T['ops']['a preview of another hunk replaces the open one'] = function()
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  local first = child.lua([[return require('perforated.signs').preview()]])
  -- Counted in the same call: the cursor move's CursorMoved (which closes previews) comes after.
  local n, lines = unpack(child.lua([[vim.api.nvim_win_set_cursor(0, { 6, 0 })
    local win = require('perforated.signs').preview()
    local n = #vim.tbl_filter(function(w)
      return vim.api.nvim_win_get_config(w).relative ~= '' end, vim.api.nvim_list_wins())
    return { n, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false) }]]))
  H.eq(n, 1)
  H.eq(lines, { '+six' })
  H.eq(child.api.nvim_win_is_valid(first), false)
end

T['ops']['hunk preview: changed words get DiffText, syntax follows diff.syntax'] = function()
  child.bo.filetype = 'lua'
  child.api.nvim_buf_set_lines(0, 3, 4, false, { 'four and a half' })
  wait([[#require('perforated.buffer').get().hunks == 3]])
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  -- TWO and two have no word in common: line colours only
  local function words(win)
    local pbuf = child.api.nvim_win_get_buf(win)
    local out = {}
    for _, m in ipairs(child.api.nvim_buf_get_extmarks(pbuf, -1, 0, -1, { details = true })) do
      if m[4].hl_group == 'PerforatedPreviewText' then
        local line = child.api.nvim_buf_get_lines(pbuf, m[2], m[2] + 1, false)[1]
        out[#out + 1] = line:sub(m[3] + 1, m[4].end_col)
      end
    end
    return out, child.api.nvim_get_option_value('filetype', { buf = pbuf })
  end
  local win = child.lua([[return require('perforated.signs').preview()]])
  H.eq({ words(win) }, { {}, '' }) -- default diff.syntax = false: plain text, like diff mode
  child.type_keys('<Esc>')
  child.lua([[require('perforated.config').set({ diff = { syntax = true } })]])
  child.api.nvim_win_set_cursor(0, { 4, 0 })
  win = child.lua([[return require('perforated.signs').preview()]])
  H.eq(
    child.api.nvim_buf_get_lines(child.api.nvim_win_get_buf(win), 0, -1, false),
    { '-four', '+four and a half' }
  )
  H.eq({ words(win) }, { { ' and a half' }, 'lua' })
  -- and on screen, over the line's DiffAdd (`line_hl_group` would hide them)
  local shot, found = child.get_screenshot(), false
  for r, line in ipairs(shot.text) do
    local s = table.concat(line)
    local c = s:find('+four and', 1, true)
    if c then
      found = true
      local at = vim.fn.charidx(s, c - 1) + 1 -- screenshot cells are characters
      -- identifiers only (`and` is a Lua keyword): 'f' of four vs 'a', and 'a' vs 'h' of half
      H.neq(shot.attr[r][at + 1], shot.attr[r][at + 10])
      H.eq(shot.attr[r][at + 10], shot.attr[r][at + 12])
    end
  end
  H.eq(found, true)
end

T['ops']['word diff of a line pair'] = function()
  local wd = function(a, b)
    return child.lua('return { require("perforated.signs")._word_diff(...) }', { a, b })
  end
  H.eq(
    wd('local x = foo(1)', 'local x = bar(1, 2)'),
    { { { 10, 13 } }, { { 10, 13 }, { 15, 18 } } }
  )
  H.eq(wd('naïve café', 'naïve cafés'), { { { 7, 12 } }, { { 7, 13 } } }) -- whole characters
  H.eq(wd('two', 'TWO'), {}) -- no word in common
  H.eq(wd('  a b', 'x y'), {}) -- only whitespace in common
  H.eq(wd('', 'x'), {})
end

T['ops'][':P4 diff opens a tab with the depot revision in diff mode; q closes it'] = function()
  child.cmd('P4 diff')
  wait('#vim.api.nvim_list_tabpages() == 2')
  local wins = child.api.nvim_tabpage_list_wins(0)
  H.eq(#wins, 2)
  local left = child.api.nvim_win_get_buf(wins[1])
  H.eq(child.api.nvim_buf_get_name(left), 'perforated:////depot/a.txt#1')
  wait(('vim.b[%d].perforated_loaded == true'):format(left))
  H.eq(child.api.nvim_buf_get_lines(left, 0, -1, false), { 'one', 'two', 'three', 'four', 'five' })
  H.eq(child.cmd_capture('messages'):find('W10', 1, true), nil) -- no "Changing a readonly file"
  H.eq(child.api.nvim_get_option_value('readonly', { buf = left }), true)
  H.eq(child.api.nvim_get_option_value('diff', { win = wins[1] }), true)
  H.eq(child.api.nvim_get_option_value('diff', { win = wins[2] }), true)
  -- both sides get the diff look (default: the colorscheme without syntax colouring)
  local code = child.lua_get([[require('perforated.diff.look').ns_code]])
  for _, w in ipairs(wins) do
    H.eq(child.lua_get(('vim.api.nvim_get_hl_ns({ winid = %d })'):format(w)), code)
  end
  child.api.nvim_set_current_win(wins[1])
  child.type_keys('q')
  H.eq(#child.api.nvim_list_tabpages(), 1)
  H.eq(child.wo.diff, false)
end

T['ops'][':P4 diff: "Opening diff view…" from the command until the revision has arrived'] = function()
  H.record_timeline(child)
  -- When it closes: is the revision side filled?
  child.lua([[
    local toast = require('perforated.ui.toast')
    local busy = toast.busy
    toast.busy = function(msg)
      local close = busy(msg)
      return function()
        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          local b = vim.api.nvim_win_get_buf(w)
          if vim.api.nvim_buf_get_name(b):find('^perforated://') then
            table.insert(_G.events, 'loaded: ' .. tostring(vim.b[b].perforated_loaded))
          end
        end
        close()
      end
    end
  ]])
  -- Up before anything is asked of p4.
  H.eq(
    child.lua_get([[(function() vim.cmd('P4 diff'); return _G.events end)()]]),
    { 'show Opening diff view…' }
  )
  wait('#_G.events == 3')
  H.eq(child.lua_get('_G.events'), { 'show Opening diff view…', 'loaded: true', 'hide' })
  H.eq(#child.api.nvim_list_tabpages(), 2)
  -- Identical files: closed, and said so.
  child.cmd('tabclose') -- the diff tab
  edit('b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua('_G.events = {}')
  child.cmd('P4 diff')
  wait('#_G.events == 2')
  H.eq(child.lua_get('_G.events'), { 'show Opening diff view…', 'hide' })
  H.eq(#child.api.nvim_list_tabpages(), 1)
  H.eq(
    child.lua_get(
      [[(function() local h = require('perforated.ui.toast').history(); return h[#h].title end)()]]
    ),
    'Perforce: identical, nothing to diff'
  )
end

T['ops'][':P4 diff: headers name each side; q in the user file closes, only in the tab'] = function()
  local file_buf = child.api.nvim_get_current_buf()
  child.cmd('P4 diff')
  wait('#vim.api.nvim_list_tabpages() == 2')
  local wins = child.api.nvim_tabpage_list_wins(0)
  local bar = function(w)
    return child.api.nvim_get_option_value('winbar', { win = w })
  end
  H.neq(bar(wins[1]):find('//depot/a.txt', 1, true), nil)
  H.neq(bar(wins[1]):find('#1 (have)', 1, true), nil)
  H.neq(bar(wins[2]):find('a.txt', 1, true), nil)
  H.neq(bar(wins[2]):find('(workspace)', 1, true), nil)
  -- In the original tab the same buffer's q still records a macro.
  child.cmd('tabprevious')
  H.eq(child.api.nvim_get_current_buf(), file_buf)
  child.type_keys('q', 'a')
  H.eq(child.fn.reg_recording(), 'a')
  child.type_keys('q')
  H.eq(child.fn.reg_recording(), '')
  H.eq(#child.api.nvim_list_tabpages(), 2)
  -- In the diff tab, q in the user's file closes the diff.
  child.cmd('tabnext')
  child.api.nvim_set_current_win(wins[2])
  H.eq(child.api.nvim_get_current_buf(), file_buf)
  child.type_keys('q')
  wait('#vim.api.nvim_list_tabpages() == 1')
  H.eq(child.wo.diff, false)
  -- Nothing stays behind in the user's file: no mapping, no header (even in a new window).
  vim.uv.sleep(50)
  H.neq(child.fn.maparg('q', 'n', false, true).buffer, 1)
  H.eq(child.wo.winbar, '')
  child.cmd('split | enew | buffer ' .. file_buf)
  H.eq(child.wo.winbar, '')
end

T['ops'][':P4 diff fires User PerforatedDiffOpen / PerforatedDiffClose (once)'] = function()
  child.lua([[
    _G.events = {}
    for _, name in ipairs({ 'PerforatedDiffOpen', 'PerforatedDiffClose' }) do
      vim.api.nvim_create_autocmd('User', {
        pattern = name,
        callback = function(ev) table.insert(_G.events, { name = name, data = ev.data }) end,
      })
    end
  ]])
  local file_buf = child.api.nvim_get_current_buf()
  child.cmd('P4 diff')
  wait('#_G.events == 1')
  local ev = child.lua_get('_G.events')
  H.eq(#ev, 1)
  H.eq(ev[1].name, 'PerforatedDiffOpen')
  local d = ev[1].data
  H.eq(d.tab, child.api.nvim_get_current_tabpage())
  H.eq(d.bufs.right, file_buf)
  H.eq(child.api.nvim_buf_get_name(d.bufs.left), 'perforated:////depot/a.txt#1')
  H.eq(d.spec, '//depot/a.txt#1')
  H.eq(child.api.nvim_win_get_buf(d.wins.left), d.bufs.left)
  -- Closing via :tabclose (not q) must still fire the close event exactly once.
  child.cmd('tabclose')
  H.eq(H.wait(child, '#_G.events == 2'), true)
  vim.uv.sleep(200)
  ev = child.lua_get('_G.events')
  H.eq(#ev, 2)
  H.eq(ev[2].name, 'PerforatedDiffClose')
  H.eq(ev[2].data.bufs.right, file_buf)
  H.eq(child.wo.diff, false)
end

T['ops'][':P4 diff survives a user OptionSet autocmd that throws'] = function()
  child.lua([[
    vim.api.nvim_create_autocmd('OptionSet', {
      pattern = 'diff',
      callback = function() vim.cmd('synthax off') end,
    })
  ]])
  child.cmd('P4 diff')
  wait('#vim.api.nvim_list_tabpages() == 2')
  local wins = child.api.nvim_tabpage_list_wins(0)
  H.eq(child.api.nvim_get_option_value('diff', { win = wins[1] }), true)
  H.eq(child.api.nvim_get_option_value('diff', { win = wins[2] }), true)
  H.eq(H.wait_message(child, 'E492'), true)
end

T['ops']['lualine component renders the statusline'] = function()
  child.lua([[
    -- Minimal stand-in for lualine's component base class.
    package.preload['lualine.component'] = function()
      local C = {}
      C.__index = C
      function C:extend()
        local cls = setmetatable({}, { __index = self })
        cls.__index = cls
        return cls
      end
      return C
    end
  ]])
  local text = child.lua_get([[require('lualine.components.perforated'):update_status()]])
  H.eq(text, child.lua_get([[require('perforated').statusline()]]))
  H.expect.no_equality(text:find('edit@default', 1, true), nil)
end

T['ops'][':P4 revert! restores depot content and state'] = function()
  H.record_busy(child)
  child.cmd('P4 revert!')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.eq(child.lua_get('_G.busy'), { { msg = 'Reverting a.txt…', open = false } })
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'one', 'two', 'three', 'four', 'five' })
  H.eq(opened()['//depot/a.txt'], nil)
end

T['ops'][':P4 opened and :P4 hunks fill the quickfix list'] = function()
  child.cmd('P4 opened')
  wait([[#vim.fn.getqflist() == 2]])
  local items = child.fn.getqflist()
  H.eq(items[1].valid, 0) -- default changelist header
  H.eq(child.api.nvim_buf_get_name(items[2].bufnr), root .. '/a.txt') -- bufname() may be relative (nightly)
  H.eq(child.fn.getqflist({ context = 1 }).context.kind, 'opened')

  child.cmd('P4 hunks')
  wait([[vim.fn.getqflist({ title = 1 }).title:find('hunks') ~= nil and #vim.fn.getqflist() == 2]])
  local lnums = vim.tbl_map(function(i)
    return i.lnum
  end, child.fn.getqflist())
  H.eq(lnums, { 2, 6 })

  child.cmd('wincmd p')
  child.cmd('P4 hunks %')
  H.eq(#child.fn.getloclist(0), 2)
end

-- Code only a user action runs loads on first use, not with every workspace (the memory
-- bench's active-workspace budget).
T['ops']['preview, check-out operations and the message history load on first use'] = function()
  local function loaded()
    return child.lua_get(
      [[vim.tbl_map(function(m) return package.loaded[m] ~= nil end,
      { 'perforated.signs_preview', 'perforated.checkout_ops', 'perforated.ui.toast_history' })]]
    )
  end
  H.eq(loaded(), { false, false, false })
  child.lua([[require('perforated.signs').preview()]])
  H.eq(loaded(), { true, false, false })
  child.cmd('P4 revert!')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.eq(loaded(), { true, true, false })
  child.cmd('P4 messages')
  H.eq(loaded(), { true, true, true })
end

T['ops']['perforated:// URIs load depot revisions'] = function()
  child.cmd('edit ' .. vim.fn.fnameescape('perforated:////depot/b.txt#1'))
  wait('vim.b.perforated_loaded == true')
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'bee' })
  H.eq(child.bo.modifiable, false)
end

--- The "Loading …" notes on screen: { win = the window it is over, text, row, col, width }.
local NOTES = [[(function()
  local out = {}
  for _, f in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(f)
    local l = c.relative ~= '' and vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(f), 0, 1, false)[1] or ''
    if l:find('Loading ', 1, true) then
      out[#out + 1] = { win = c.win, text = l, row = c.row, col = c.col, width = c.width }
    end
  end
  return out
end)()]]

-- A revision loading showed "loading //depot/… …" as its first line: at the top, easy to miss,
-- and in a diff it was diffed as a changed line. Now a note floats in the middle of the window.
T['ops']['a loading revision says so in the middle of its window, not in its text'] = function()
  slow_p4({ print = 1.5 })
  child.cmd('vsplit')
  child.cmd('set winbar=header') -- (as a diff side has: the note centres below it)
  child.cmd('edit ' .. vim.fn.fnameescape('perforated:////depot/b.txt#1'))
  local win = child.api.nvim_get_current_win()
  wait(NOTES .. '[1] ~= nil')
  local n = child.lua_get(NOTES)
  H.eq(#n, 1)
  H.eq(n[1].win, win)
  H.eq(vim.trim(n[1].text), 'Loading //depot/b.txt#1 …')
  local h, w = child.api.nvim_win_get_height(win), child.api.nvim_win_get_width(win)
  H.eq(n[1].row, 1 + math.floor((h - 1) / 2))
  H.eq(n[1].col, math.floor((w - n[1].width) / 2))
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { '' }) -- nothing of it to diff
  -- follows the window's size
  child.cmd('vertical resize 30')
  wait(NOTES .. ('[1].col == math.floor((30 - %d) / 2)'):format(n[1].width))
  -- gone when the content arrives
  wait('vim.b.perforated_loaded == true')
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'bee' })
  wait('#' .. NOTES .. ' == 0')
  -- gone with its window, and after a failed read (which says why in the buffer)
  child.cmd('split')
  child.cmd('edit ' .. vim.fn.fnameescape('perforated:////depot/b.txt#head'))
  wait(NOTES .. '[1] ~= nil')
  child.cmd('close')
  wait('#' .. NOTES .. ' == 0')
  child.cmd('edit ' .. vim.fn.fnameescape('perforated:////depot/nope.txt#1'))
  wait(NOTES .. '[1] ~= nil')
  wait('vim.b.perforated_loaded == true')
  H.neq(child.api.nvim_buf_get_lines(0, 0, 1, false)[1]:find('could not load', 1, true), nil)
  wait('#' .. NOTES .. ' == 0')
end

-- The note is a float of its own: it didn't share the diff window's namespace, so with the
-- plugin's light palette it took the global colours (a dark box in a light window).
T['ops']['the loading note takes the diff colours: light palette, also when applied later'] = function()
  slow_p4({ print = 1.5 })
  child.lua([[require('perforated.config').set({ diff = { colors = 'perforated' } })]])
  local NOTE_NS = [[(function()
    for _, f in ipairs(vim.api.nvim_list_wins()) do
      local c = vim.api.nvim_win_get_config(f)
      if c.relative ~= '' and (vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(f), 0, 1, false)[1] or ''):find('Loading ', 1, true) then
        return { ns = vim.api.nvim_get_hl_ns({ winid = f }), winhl = vim.wo[f].winhighlight,
          under = vim.api.nvim_get_hl_ns({ winid = c.win }) }
      end
    end
    return false
  end)()]]
  local look = [[require('perforated.diff.look')]]
  child.cmd('P4 diff #head') -- (#head: not the base the signs already fetched)
  -- (read in the same step: the note moves while the diff tab sets up its windows)
  wait(
    ('(function() _G.n = %s; return _G.n and _G.n.under == %s.ns_code end)()'):format(NOTE_NS, look)
  )
  local n = child.lua_get('_G.n') -- over a light diff side
  H.eq(n.ns, child.lua_get(look .. '.ns_note'))
  H.eq(n.winhl, '')
  H.eq(
    child.lua_get(('vim.api.nvim_get_hl(%s.ns_note, { name = "NormalFloat" })'):format(look)),
    { fg = 0x383a42, bg = 0xe6e6e6 }
  )
  wait('#' .. NOTES .. ' == 0')
  -- a note open before its window gets the look follows when it does
  child.cmd('tabnew')
  child.cmd('edit ' .. vim.fn.fnameescape('perforated:////depot/b.txt#1'))
  wait(NOTE_NS .. ' ~= false')
  n = child.lua_get(NOTE_NS)
  H.eq(n.ns ~= child.lua_get(look .. '.ns_note'), true) -- (winhighlight's own namespace)
  H.eq(n.winhl, 'Normal:PerforatedLoading')
  child.lua(look .. '.apply({ [vim.api.nvim_get_current_win()] = "code" })')
  H.eq(child.lua_get(NOTE_NS).ns, child.lua_get(look .. '.ns_note'))
  -- with the colorscheme's colours, the note keeps PerforatedLoading
  wait('#' .. NOTES .. ' == 0')
  child.lua([[require('perforated.config').set({ diff = { colors = 'colorscheme' } })]])
  child.cmd('tabnew')
  child.cmd('edit ' .. vim.fn.fnameescape('perforated:////depot/b.txt#head'))
  wait(NOTE_NS .. ' ~= false')
  child.lua(look .. '.apply({ [vim.api.nvim_get_current_win()] = "code" })')
  n = child.lua_get(NOTE_NS)
  H.eq({ n.ns ~= child.lua_get(look .. '.ns_note'), n.winhl }, { true, 'Normal:PerforatedLoading' })
end

-- The re-alignment of a filled-in diff waits for the next loop: a window closed by then (<Tab> to
-- the next file) was written to all the same ("Invalid window id").
T['ops']['a diff closed just as its revision arrives raises no error'] = function()
  slow_p4({ print = 0.5 })
  child.lua([[
    local dv = require('perforated.diff.view')
    local align = dv.align
    dv.align = function(ref, other, ...)
      align(ref, other, ...)
      if not _G.closing and vim.b[vim.api.nvim_win_get_buf(other)].perforated_loaded then
        _G.closing = ref
        vim.schedule(function() vim.api.nvim_win_close(ref, true) end) -- before the re-alignment
      end
    end
  ]])
  child.cmd('P4 diff')
  wait('_G.closing ~= nil and not vim.api.nvim_win_is_valid(_G.closing)')
  child.lua('vim.wait(50)') -- (the re-alignment has run)
  H.eq(child.cmd_capture('messages'):find('Invalid window', 1, true), nil)
  H.eq(child.lua_get('vim.v.errmsg'), '')
end

T['ops']['large files are diffed off the main thread'] = function()
  child.lua([[
    require('perforated.config').set({ signs = { max_lines = 3 } })
    local engine = require('perforated.diff.engine')
    local orig = engine.hunks_async
    _G.async_calls = 0
    engine.hunks_async = function(...) _G.async_calls = _G.async_calls + 1; return orig(...) end
  ]])
  child.api.nvim_buf_set_lines(0, 2, 3, false, { 'THREE' })
  wait(
    [[#require('perforated.buffer').get().hunks == 2 and require('perforated.buffer').get().hunks[1].b_count == 2]]
  )
  H.eq(child.lua_get('_G.async_calls') >= 1, true)
end

T['ops']['one worker diff at a time; a change made meanwhile is diffed once it is back'] = function()
  child.lua([[
    require('perforated.config').set({ signs = { max_lines = 3 } })
    local engine = require('perforated.diff.engine')
    local orig = engine.hunks_async
    _G.held = {}
    engine.hunks_async = function(a, b, cb)
      table.insert(_G.held, function() orig(a, b, cb) end)
    end
  ]])
  -- three changes, each after the pause: the first diff is still out, so no second one starts
  for i = 1, 3 do
    child.api.nvim_buf_set_lines(0, 0, 1, false, { 'edit ' .. i })
    vim.uv.sleep(250)
  end
  H.eq(child.lua_get('#_G.held'), 1)
  -- back: one more diff, of the latest text
  child.lua('_G.held[1]()')
  wait('#_G.held == 2')
  child.lua('_G.held[2]()')
  wait([[(function()
    local st = require('perforated.buffer').get()
    local want = require('perforated.diff.engine').hunks(st.base, vim.api.nvim_buf_get_lines(0, 0, -1, false))
    return vim.deep_equal(st.hunks, want)
  end)()]])
  vim.uv.sleep(300)
  H.eq(child.lua_get('#_G.held'), 2) -- and nothing after it
end

T['ops']['the re-diff pause grows with the file: 100 ms to 50k lines, 500 ms at 500k'] = function()
  H.eq(
    child.lua_get(
      [[vim.tbl_map(require('perforated.buffer').debounce_ms, { 10, 50000, 275000, 500000, 900000 })]]
    ),
    { 100, 100, 300, 500, 500 }
  )
end

--- Mark the workspace's connection down: 'offline' (unreachable) or 'offline_auth' (logged out).
local function go_offline(state, why)
  child.lua([[local ws = require('perforated').workspace(); ws.conn:_set(...)]], { state, why })
end

local function qf_count()
  return child.lua_get('#vim.fn.getqflist()')
end

T['ops']['offline: submit says why instead of "nothing to submit"'] = function()
  go_offline('offline', 'gone')
  child.lua([[require('perforated.ops').submit(require('perforated').workspace(), 'default')]])
  H.eq(H.wait_message(child, "can't submit: Perforce server unreachable"), true)
  H.eq(H.messages(child):find('nothing to submit', 1, true), nil)
end

T['ops']['an empty default changelist still says "nothing to submit"'] = function()
  server:p4({ 'revert', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  child.lua([[require('perforated.ops').submit(require('perforated').workspace(), 'default')]])
  H.eq(H.wait_message(child, 'nothing to submit in the default changelist'), true)
end

T['ops']['offline: :P4 opened and gr keep the list and say why'] = function()
  child.cmd('P4 opened')
  wait('#vim.fn.getqflist() > 0')
  -- Its queries done (else the next one could share a running query that still answers).
  H.wait_idle(child)
  local n = qf_count()
  go_offline('offline', 'gone')
  child.cmd('P4 opened')
  H.eq(H.wait_message(child, 'P4 opened · alice_ws: Perforce server unreachable'), true)
  H.eq(H.messages(child):find('nothing to show', 1, true), nil)
  H.eq(qf_count(), n)
  -- `<F5>` in the list window (and the old `gr`): the same.
  child.cmd('copen')
  child.type_keys('<F5>')
  vim.uv.sleep(300)
  H.eq(qf_count(), n)
  H.eq(child.lua_get([[vim.fn.maparg('<F5>', 'n', false, true).desc]]), 'perforated: refresh list')
  child.type_keys('gr')
  vim.uv.sleep(300)
  H.eq(qf_count(), n)
end

T['ops']['logged out: :P4 status and :P4 hunks say so'] = function()
  go_offline('offline_auth', 'login cancelled')
  child.cmd('P4 status')
  H.eq(
    H.wait_message(child, 'P4 status · alice_ws: Not logged in to Perforce; run :P4 login'),
    true
  )
  child.cmd('P4 hunks')
  H.eq(
    H.wait_message(child, 'P4 hunks · alice_ws: Not logged in to Perforce; run :P4 login'),
    true
  )
  H.eq(H.messages(child):find('nothing to show', 1, true), nil)
end

T['ops']['offline: the opened-files diff tab and picker say why, nothing opens'] = function()
  local tabs = #child.api.nvim_list_tabpages()
  go_offline('offline', 'gone')
  child.lua([[require('perforated.diff.tab').open_opened(require('perforated').workspace())]])
  H.eq(H.wait_message(child, 'opened files · alice_ws: Perforce server unreachable'), true)
  child.lua([[require('perforated.picker.sources').opened(require('perforated').workspace())]])
  H.eq(H.wait_message(child, 'opened files: Perforce server unreachable'), true)
  H.eq(#child.api.nvim_list_tabpages(), tabs)
  H.eq(child.lua_get([[vim.bo.filetype]]) ~= 'TelescopePrompt', true)
end

-- A directory argument means everything under it only after asking (`<dir>/...` is added
-- by the plugin); a wildcard the user typed runs as given.
T['dirs'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      if not P.available() then
        MiniTest.skip('p4/p4d not available (make deps)')
      end
      setup()
      server:submit_files('alice_ws', root, { ['src/d.txt'] = 'dee\n' }, 'more')
      edit('src/c.txt')
      wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
    end,
    post_case = function()
      child.stop()
    end,
  },
})

--- Answer every confirmation with `choice`, recording `{ msg, choices }` in `_G.asked`.
local function answer(choice)
  child.lua(([[_G.asked = {}
    require('perforated.ui.prompt').confirm = function(msg, choices)
      table.insert(_G.asked, { msg, choices }); return %d end]]):format(choice))
end

local function asked()
  return child.lua_get('_G.asked')
end

T['dirs'][':P4 edit <dir> asks, then checks out everything under it'] = function()
  answer(1)
  H.record_busy(child)
  child.cmd('P4 edit ' .. root .. '/src')
  local deadline = vim.wait(10000, function()
    local o = opened()
    return o['//depot/src/c.txt'] ~= nil and o['//depot/src/d.txt'] ~= nil
  end, 50)
  H.eq(deadline, true)
  H.eq(opened()['//depot/a.txt'], nil)
  local q = asked()
  H.eq(#q, 1)
  H.eq(q[1][1]:find('/src/ is a directory', 1, true) ~= nil, true)
  H.eq(q[1][1]:find('/src/...)?', 1, true) ~= nil, true)
  H.eq(q[1][2], '&All under it\n&Directory as given\n&Cancel')
  H.eq(child.lua_get('_G.busy[1].msg'), 'Checking out src/...…')
  -- The open buffer under it follows: checked out, writable.
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(child.bo.readonly, false)
end

T['dirs']['cancel runs nothing on the server; "directory as given" passes it through'] = function()
  for _, choice in ipairs({ 3, 0 }) do
    answer(choice)
    child.lua([[require('perforated.core.log').clear()]])
    child.cmd('P4 edit ' .. root .. '/src')
    H.wait_idle(child)
    H.eq(#asked(), 1)
    H.eq(vim.tbl_contains(H.p4_subcommands(child), 'edit'), false)
  end
  answer(2)
  child.lua([[require('perforated.core.log').clear()]])
  child.cmd('P4 edit ' .. root .. '/src')
  H.wait_idle(child)
  H.eq(vim.tbl_contains(H.p4_subcommands(child), 'edit'), true)
  -- p4 got the bare directory: it isn't a file, so nothing is opened.
  H.eq(H.wait_message(child, '/src - file(s) not on client'), true)
  H.eq(opened(), {})
end

T['dirs']['a typed wildcard runs as given, without asking'] = function()
  answer(1)
  child.cmd('P4 edit ' .. root .. '/src/...')
  H.eq(
    vim.wait(10000, function()
      return opened()['//depot/src/d.txt'] ~= nil
    end, 50),
    true
  )
  H.eq(asked(), {})
end

T['dirs'][':P4 revert! <dir> still asks about the directory'] = function()
  server:p4({ 'edit', root .. '/src/...' }, { client = 'alice_ws', cwd = root })
  answer(1)
  child.cmd('P4 revert! ' .. root .. '/src')
  H.eq(
    vim.wait(10000, function()
      return next(opened()) == nil
    end, 50),
    true
  )
  local q = asked()
  H.eq(#q, 1)
  H.eq(q[1][1]:find('Revert everything opened under it') ~= nil, true)
end

T['dirs'][':P4 add <dir> opens only the new files under it'] = function()
  H.write(root .. '/src/new.txt', 'new\n')
  answer(1)
  child.cmd('P4 add ' .. root .. '/src')
  H.eq(
    vim.wait(10000, function()
      return opened()['//depot/src/new.txt'] ~= nil
    end, 50),
    true
  )
  H.eq(opened(), { ['//depot/src/new.txt'] = 'default' })
  H.eq(asked()[1][1]:find('Add every new file under it') ~= nil, true)
end

T['dirs']['a file argument is not asked about'] = function()
  answer(3)
  child.cmd('P4 edit ' .. root .. '/b.txt')
  H.eq(
    vim.wait(10000, function()
      return opened()['//depot/b.txt'] ~= nil
    end, 50),
    true
  )
  H.eq(asked(), {})
end

T['modes'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      if not P.available() then
        MiniTest.skip('p4/p4d not available (make deps)')
      end
    end,
    post_case = function()
      child.stop()
    end,
  },
})

T['modes']['on_write: no prompt, checked out when written'] = function()
  setup({ checkout = { prompt = false, on_write = true } })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  H.eq(child.lua_get([[require('perforated.ui.float').active]]), vim.NIL)
  H.eq(opened()['//depot/a.txt'], nil)
  child.cmd('write')
  H.eq(opened()['//depot/a.txt'], 'default')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
end

T['modes']['checkout.dirs limits automatic behaviour'] = function()
  setup()
  child.lua(
    ([[require('perforated.config').set({ checkout = { dirs = { %q } } })]]):format(root .. '/src')
  )
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  vim.uv.sleep(300)
  H.eq(child.lua_get([[require('perforated.ui.float').active]]), vim.NIL)
  edit('src/c.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  wait_prompt()
  child.type_keys('s')
end

T['modes']["external diff runs p4 diff with the user's own P4DIFF"] = function()
  server = P.new()
  local tool_log = server.dir .. '/tool.log'
  local tool = server.dir .. '/mydiff'
  H.write(tool, '#!/bin/sh\necho "$@" > ' .. tool_log .. '\n')
  vim.uv.fs_chmod(tool, tonumber('755', 8))
  root = server.dir .. '/ws'
  server:client('alice_ws', root)
  server:submit_files('alice_ws', root, FILES, 'initial')
  server:p4config(root, 'alice_ws')
  server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  child = H.child({
    env = { P4CONFIG = '.p4config', P4DIFF = tool },
    config = { p4 = P.p4, poll = { interval = 0 }, diff = { external_terminal = false } },
  })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  -- unchanged: no diff (tool not launched), just a pop-up
  child.cmd('P4 diff!')
  wait(
    [[vim.tbl_contains(vim.tbl_map(function(t) return (t.title .. ' ' .. table.concat(t.lines, ' ')):find('identical', 1, true) ~= nil end, require('perforated.ui.toast').history()), true)]]
  )
  H.eq(vim.uv.fs_stat(tool_log), nil)
  H.eq(#child.api.nvim_list_tabpages(), 1)
  child.lua(
    [[vim.bo.readonly = false; vim.api.nvim_buf_set_lines(0, 0, 1, false, { 'changed' }); vim.cmd('write')]]
  )
  child.cmd('P4 diff!')
  H.eq(
    vim.wait(10000, function()
      return vim.uv.fs_stat(tool_log) ~= nil
    end, 50),
    true
  )
  local args = vim.fn.readfile(tool_log)[1]
  -- `$P4DIFF <depot copy> <workspace file>` — even though the file is unchanged.
  local old, new = args:match('^(%S+) (%S+)$')
  H.eq(new, root .. '/a.txt')
  H.eq(vim.fs.basename(old), 'a.txt_1')

  -- Exit 1 is "files differ" — unless the tool said it failed (tkdiff without a display).
  local function failures()
    return child.lua_get(
      [[vim.tbl_filter(function(t) return t:find('external diff failed', 1, true) ~= nil end,
      vim.tbl_map(function(t) return t.title .. ' ' .. table.concat(t.lines, ' ') end,
        require('perforated.ui.toast').history()))]]
    )
  end
  H.write(tool, '#!/bin/sh\necho "$@" > ' .. tool_log .. '\nexit 1\n')
  vim.fn.delete(tool_log)
  child.cmd('P4 diff!')
  vim.wait(10000, function()
    return vim.uv.fs_stat(tool_log) ~= nil
  end, 50)
  vim.uv.sleep(300)
  H.eq(failures(), {})
  H.write(
    tool,
    '#!/bin/sh\necho "Error in startup script: couldn\'t connect to display \\":9\\"" >&2\n'
      .. 'echo "    while executing" >&2\nexit 1\n'
  )
  child.cmd('P4 diff!')
  H.eq(
    vim.wait(10000, function()
      return #failures() > 0
    end, 50),
    true
  )
  H.neq(failures()[1]:find([[couldn't connect to display]], 1, true), nil)
end

T['modes']['revert -a reverts only unchanged files'] = function()
  setup()
  server:p4({ 'edit', root .. '/a.txt', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/b.txt', 'changed\n')
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.cmd('P4 revert -a ' .. root .. '/a.txt ' .. root .. '/b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.eq(opened(), { ['//depot/b.txt'] = 'default' })
end

T['modes']['on_write: a file made writable but never written goes back to read-only'] = function()
  setup({ checkout = { prompt = false, on_write = true } })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.type_keys('x')
  H.eq(child.fn.filewritable(root .. '/a.txt'), 1)
  child.cmd('edit!')
  H.eq(child.fn.filewritable(root .. '/a.txt'), 0)
  H.eq(opened()['//depot/a.txt'], nil)
end

T['modes']['revert -a keeps a file whose buffer has unsaved edits'] = function()
  setup()
  server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'unsaved' })
  child.cmd('P4 revert -a ' .. root .. '/a.txt')
  vim.wait(300)
  H.eq(opened(), { ['//depot/a.txt'] = 'default' })
  H.eq(child.api.nvim_buf_get_lines(0, 0, 1, false), { 'unsaved' })
end

T['modes']['file-changed warnings still work for buffers outside Perforce'] = function()
  setup()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.cmd('edit ' .. server.dir .. '/outside.txt')
  child.lua([[
    vim.v.fcs_choice = ''
    vim.api.nvim_exec_autocmds('FileChangedShell', { buffer = 0 })
  ]])
  H.eq(child.lua_get('vim.v.fcs_choice'), 'ask')
end

T['modes']['buffer.find matches whole names only'] = function()
  setup()
  child.cmd('badd ' .. root .. '/a.txt.orig')
  H.eq(child.lua_get([[require('perforated.buffer').find(...)]], { root .. '/a.txt' }), vim.NIL)
  edit('a.txt')
  H.eq(
    child.lua_get([[require('perforated.buffer').find(...)]], { root .. '/a.txt' }),
    child.api.nvim_get_current_buf()
  )
end

T['modes']['renaming a buffer re-attaches it for the new path'] = function()
  setup()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.cmd('saveas ' .. root .. '/copy.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  H.eq(child.lua_get([[require('perforated.buffer').get().path]]), root .. '/copy.txt')
end

T['modes']['statusline tells an expired login from an unreachable server'] = function()
  setup()
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua(
    [[vim.g.perforated_status = vim.tbl_extend('force', vim.g.perforated_status, { conn = 'offline' })]]
  )
  H.eq(child.lua_get([[require('perforated').statusline()]]), 'alice_ws #1  ⊘')
  child.lua(
    [[vim.g.perforated_status = vim.tbl_extend('force', vim.g.perforated_status, { conn = 'offline_auth' })]]
  )
  H.eq(child.lua_get([[require('perforated').statusline()]]), 'alice_ws #1  ⊘login')
end

T['modes']['keymap preset is buffer-local to Perforce buffers'] = function()
  setup({ keymaps = 'default' })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.eq(child.fn.maparg(']h', 'n', false, true).buffer, 1)
  H.eq(child.fn.maparg('<leader>pd', 'n', false, true).rhs, '<Plug>(perforated-diff)')
  local other = H.tmp() .. '/x.txt'
  H.write(other, 'x')
  child.cmd('edit ' .. other)
  H.eq(child.fn.maparg(']h', 'n'), '')
end

T['modes']['<leader>pp opens the client view from a Perforce buffer'] = function()
  setup({ keymaps = 'default' })
  edit('a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.eq(child.fn.maparg('<leader>pp', 'n', false, true).rhs, '<Plug>(perforated-view)')
  child.type_keys('\\', 'pp') -- <leader> is the default backslash
  wait(
    [[vim.bo.filetype == 'perforated' and vim.api.nvim_buf_get_name(0):find('perforated://client/', 1, true) ~= nil]]
  )
end

T['modes']['a file explorer (oil) in a workspace gets the workspace keys: <leader>pp works'] = function()
  setup({ keymaps = 'default' })
  child.cmd('cd ' .. H.tmp()) -- cwd outside the workspace
  local function explorer(dir)
    child.lua(([[local b = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(b, 'oil://%s/')
      vim.bo[b].buftype = 'acwrite'
      vim.api.nvim_set_current_buf(b)
      vim.bo[b].filetype = 'oil']]):format(dir))
  end
  explorer(H.tmp()) -- outside any workspace: nothing
  vim.uv.sleep(100)
  H.eq(child.fn.maparg('<leader>pp', 'n'), '')
  explorer(root)
  wait([[vim.fn.maparg('<leader>pp', 'n', false, true).buffer == 1]])
  H.eq(child.fn.maparg('<leader>po', 'n', false, true).rhs, '<Plug>(perforated-opened)')
  H.eq(child.fn.maparg('<leader>pd', 'n'), '') -- file keys: no current file here
  H.eq(child.fn.maparg(']h', 'n'), '')
  child.type_keys('\\', 'pp')
  wait(
    [[vim.bo.filetype == 'perforated' and vim.api.nvim_buf_get_name(0):find('perforated://client/', 1, true) ~= nil]]
  )
end

T['modes']['the client view alone (no Perforce file open) still catches changes made elsewhere'] = function()
  setup()
  -- A shelf of b.txt, made from another terminal and reverted there: nothing is opened.
  local out = server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = 'Change: new\nDescription:\n\tshelf\n' }
  ).stdout
  local cl = out:match('Change (%d+) created')
  server:p4({ 'edit', '-c', cl, root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'shelve', '-c', cl }, { client = 'alice_ws', cwd = root })
  server:p4({ 'revert', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  child.cmd('cd ' .. root)
  child.cmd('P4')
  local view =
    [[require('perforated.views.client')._get(require('perforated.core.workspace').list()[1].key)]]
  wait(('(%s or {}).data ~= nil and not (%s).loading'):format(view, view))
  local text = ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n")'):format(
    view
  )
  wait([[require('perforated.core.workspace').list()[1].opened ~= nil]]) -- the baseline
  child.cmd('doautocmd FocusLost')
  server:p4({ 'unshelve', '-s', cl }, { client = 'alice_ws', cwd = root })
  child.cmd('doautocmd FocusGained')
  wait(text .. ':find("b.txt", 1, true) ~= nil')
end

T['modes'][':P4 pick pending as the first command (no Perforce file open) knows the client'] = function()
  setup()
  child.cmd('cd ' .. root)
  child.lua([[
    _G.errors = {}
    local notify = require('perforated.ui.toast').notify
    require('perforated.ui.toast').notify = function(msg, level, ...)
      if level == vim.log.levels.ERROR then table.insert(_G.errors, msg) end
      return notify(msg, level, ...)
    end
    vim.ui.select = function(items, opts, cb) _G.labels = vim.tbl_map(opts.format_item, items); cb(nil) end
    require('perforated.config').set({ picker = 'select' })
  ]])
  child.cmd('P4 pick pending')
  wait([[_G.labels ~= nil or #_G.errors > 0]])
  H.eq(child.lua_get('_G.errors'), {})
  H.eq(child.lua_get('_G.labels')[1], 'default  (0 files)')
end

T['stale'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      if not P.available() then
        MiniTest.skip('p4/p4d not available (make deps)')
      end
      setup({ toast = { timeout = 300 } })
      server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
      edit('a.txt')
      -- Activation check done and probe baseline established.
      wait([[require('perforated').workspace().last_max ~= nil]])
    end,
    post_case = function()
      child.stop()
    end,
  },
})

local function bob_submits()
  server:p4({ 'edit', bob_root .. '/a.txt' }, { client = 'bob_ws', user = 'bob', cwd = bob_root })
  H.write(bob_root .. '/a.txt', 'bob was here\n')
  server:p4({ 'submit', '-d', 'bob change' }, { client = 'bob_ws', user = 'bob', cwd = bob_root })
end

T['stale']['a submit elsewhere raises one toast and statusline markers'] = function()
  H.eq(child.lua_get([[#require('perforated.ui.toast').visible()]]), 0)
  bob_submits()
  child.lua([[require('perforated.poll').probe(require('perforated').workspace())]])
  wait([[#require('perforated.ui.toast').visible() == 1]])
  local t = child.lua_get([[require('perforated.ui.toast').visible()[1].title]])
  H.eq(t, 'Perforce: 1 opened file(s) now stale')
  local line = child.lua_get([[require('perforated.ui.toast').visible()[1].lines[1] ]])
  H.expect.no_equality(line:find('#1→#2 · CL 2 · bob', 1, true), nil)
  wait([[vim.g.perforated_status.stale == 1]])
  wait([[require('perforated').statusline():find('#1 ↓#2', 1, true) ~= nil]])
  H.expect.no_equality(
    child.lua_get([[require('perforated').statusline()]]):find('↓1', 1, true),
    nil
  )

  -- Same head revision: no second toast.
  child.lua([[require('perforated.ui.toast').dismiss()]])
  child.lua([[require('perforated.poll').refresh(require('perforated').workspace())]])
  vim.uv.sleep(500)
  H.eq(child.lua_get([[#require('perforated.ui.toast').visible()]]), 0)
end

T['stale']['a visible client view refreshes when the background check finds news'] = function()
  child.cmd('P4')
  local view =
    [[require('perforated.views.client')._get(require('perforated.core.workspace').list()[1].key)]]
  wait(('(%s or {}).data ~= nil and not (%s).loading'):format(view, view))
  local text = ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n")'):format(
    view
  )
  H.eq(child.lua_get(text .. ':find(" stale", 1, true)'), vim.NIL)
  bob_submits()
  child.lua([[require('perforated.poll').probe(require('perforated.core.workspace').list()[1])]])
  wait(text .. ':find(" stale", 1, true) ~= nil')
end

T['stale']['files opened elsewhere (no submit) show up after the background check'] = function()
  child.cmd('P4')
  local view =
    [[require('perforated.views.client')._get(require('perforated.core.workspace').list()[1].key)]]
  wait(('(%s or {}).data ~= nil and not (%s).loading'):format(view, view))
  local text = ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n")'):format(
    view
  )
  H.eq(child.lua_get(text .. ':find("b.txt", 1, true)'), vim.NIL)
  -- Another terminal opens b.txt (an unshelve, edit or move would do the same): no submit.
  server:p4({ 'edit', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  child.lua([[require('perforated.poll').probe(require('perforated.core.workspace').list()[1])]])
  wait(text .. ':find("b.txt", 1, true) ~= nil')
end

T['stale']['an unshelve elsewhere shows up on return, even soon after the last return'] = function()
  -- A shelf of b.txt, made from another terminal and reverted there.
  local out = server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = 'Change: new\nDescription:\n\tshelf\n' }
  ).stdout
  local cl = out:match('Change (%d+) created')
  server:p4({ 'edit', '-c', cl, root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'shelve', '-c', cl }, { client = 'alice_ws', cwd = root })
  server:p4({ 'revert', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  child.cmd('P4')
  local view =
    [[require('perforated.views.client')._get(require('perforated.core.workspace').list()[1].key)]]
  wait(('(%s or {}).data ~= nil and not (%s).loading'):format(view, view))
  local text = ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n")'):format(
    view
  )
  -- Away and back (a focus check runs), then away again for a few seconds.
  child.cmd('doautocmd FocusLost')
  child.cmd('doautocmd FocusGained')
  vim.uv.sleep(2100) -- past the 2 s throttle, well inside the old 30 s one
  child.cmd('doautocmd FocusLost')
  server:p4({ 'unshelve', '-s', cl }, { client = 'alice_ws', cwd = root })
  child.cmd('doautocmd FocusGained')
  wait(text .. ':find("b.txt", 1, true) ~= nil')
end

T['stale']['changelists created or described elsewhere show up after the background check'] = function()
  local probe = [[require('perforated.poll').probe(require('perforated.core.workspace').list()[1])]]
  child.lua(probe) -- baseline of the pending changelists
  vim.uv.sleep(500)
  child.cmd('P4')
  local view =
    [[require('perforated.views.client')._get(require('perforated.core.workspace').list()[1].key)]]
  wait(('(%s or {}).data ~= nil and not (%s).loading'):format(view, view))
  local text = ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n")'):format(
    view
  )
  -- Another terminal creates an empty changelist: no opened file changes.
  local out = server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = 'Change: new\nDescription:\n\tmade elsewhere\n' }
  ).stdout
  local cl = out:match('Change (%d+) created')
  child.lua(probe)
  wait(text .. ':find("made elsewhere", 1, true) ~= nil')
  -- … and changes its description.
  local spec = server:p4({ 'change', '-o', cl }, { client = 'alice_ws', cwd = root }).stdout
  server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = (spec:gsub('made elsewhere', 'renamed elsewhere')) }
  )
  child.lua(probe)
  wait(text .. ':find("renamed elsewhere", 1, true) ~= nil')
end

T['stale']['no polling while unfocused, even before any toast was shown'] = function()
  H.eq(child.lua_get([[package.loaded['perforated.ui.toast'] == nil]]), true)
  bob_submits()
  child.cmd('doautocmd FocusLost')
  child.lua([[require('perforated.poll').probe(require('perforated').workspace())]])
  vim.uv.sleep(800)
  H.eq(child.lua_get([[vim.g.perforated_status.stale or 0]]), 0) -- not polled
  child.cmd('doautocmd FocusGained') -- catches up on return
  wait([[vim.g.perforated_status.stale == 1]])
end

T['stale']['toast countdown starts only with user activity; unfocused toasts wait'] = function()
  child.lua([[require('perforated.ui.toast').show('t', { 'x' })]])
  vim.uv.sleep(600)
  H.eq(child.lua_get([[#require('perforated.ui.toast').visible()]]), 1)
  child.type_keys('l')
  wait([[#require('perforated.ui.toast').visible() == 0]], 3000)

  child.cmd('doautocmd FocusLost')
  child.lua([[require('perforated.ui.toast').show('later', { 'y' })]])
  H.eq(child.lua_get([[#require('perforated.ui.toast').visible()]]), 0)
  child.cmd('doautocmd FocusGained')
  H.eq(child.lua_get([[#require('perforated.ui.toast').visible()]]), 1)
  H.eq(#child.lua_get([[require('perforated.ui.toast').history()]]), 2)
end

return T
