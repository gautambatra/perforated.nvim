-- M4: shelve / unshelve, submit, sync (+ monitoring and cancel), resolve, delete, move,
-- integrate. Real p4d unless noted.
local H = require('tests.helpers')
local P = require('tests.helpers.p4d')
local T = MiniTest.new_set()

local child, server, root, bob

local function wait(expr, ms)
  H.eq(H.wait(child, expr, ms or 15000), true)
end

local function p4(args, opts)
  opts = vim.tbl_extend('force', { client = 'alice_ws', cwd = root }, opts or {})
  return server:p4(args, opts).stdout
end

--- Bob changes a file and submits it.
local function bob_submits(rel, content, desc)
  server:p4({ 'sync' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  server:p4({ 'edit', bob .. '/' .. rel }, { client = 'bob_ws', user = 'bob', cwd = bob })
  H.write(bob .. '/' .. rel, content)
  server:p4({ 'submit', '-d', desc or 'bob' }, { client = 'bob_ws', user = 'bob', cwd = bob })
end

local function setup(extra_config)
  server = P.new()
  root = server.dir .. '/ws'
  server:client('alice_ws', root)
  server:submit_files('alice_ws', root, {
    ['main/a.txt'] = 'l1\nl2\nl3\nl4\nl5\n',
    ['main/b.txt'] = 'b1\n',
  }, 'initial import')
  bob = server.dir .. '/bob'
  server:client('bob_ws', bob, 'bob')
  server:p4config(root, 'alice_ws')
  child = H.child({
    env = { P4CONFIG = '.p4config' },
    config = vim.tbl_deep_extend('force', {
      p4 = P.p4,
      poll = { interval = 0 },
      startup_check = false,
      checkout = { prompt = false },
      diff = { external_terminal = false },
      merge = { tool = H.root .. '/tests/bin/fake-merge' },
    }, extra_config or {}),
  })
  child.o.lines, child.o.columns = 40, 160
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  child.cmd('edit ' .. root .. '/main/a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
end

local function new_change(desc)
  local out = p4({ 'change', '-i' }, { stdin = 'Change: new\nDescription:\n\t' .. desc .. '\n' })
  return out:match('Change (%d+) created')
end

local function opened()
  local out = p4({ '-ztag', 'opened' })
  local files = {}
  for depot, action, change in
    out:gmatch('%.%.%. depotFile (%S+).-%.%.%. action (%S+).-%.%.%. change (%S+)')
  do
    files[depot] = { action = action, change = change }
  end
  return files
end

local function status()
  return child.lua_get([[(require('perforated.buffer').get() or {}).status]])
end

--- Capture the confirm questions (answered with `_G.ANSWER`, default yes).
local function capture_confirm()
  child.lua([[
    _G.ASKED, _G.ANSWER = {}, 1
    require('perforated.ui.prompt').confirm = function(msg)
      table.insert(_G.ASKED, msg)
      return _G.ANSWER
    end
  ]])
end

T['m4'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      if not P.available() then
        MiniTest.skip('p4/p4d not available (make deps)')
      end
    end,
    post_case = function()
      if child then
        child.stop()
      end
    end,
  },
})

T['m4']['shelve (replace after confirm), delete shelved, unshelve into the same CL'] = function()
  setup()
  H.record_busy(child)
  local cl = new_change('shelf work')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  H.write(root .. '/main/b.txt', 'b2\n')
  child.lua(
    ([[require('perforated.ops').shelve(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.neq(p4({ 'describe', '-S', '-s', cl }):find('//depot/main/b.txt#1', 1, true), nil)
  -- again: the shelf exists → confirmation (stubbed yes) → -f replaces it
  H.write(root .. '/main/b.txt', 'b3\n')
  child.lua([[_G.r = nil]])
  child.lua(
    ([[require('perforated.ops').shelve(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.eq(p4({ 'print', '-q', '//depot/main/b.txt@=' .. cl }), 'b3\n')
  -- revert the workspace copy, unshelve it back (our own pending CL is the target)
  p4({ 'revert', root .. '/main/b.txt' })
  child.lua([[_G.r = nil]])
  child.lua(
    ([[require('perforated.ops').unshelve(require('perforated').workspace(), %q, nil, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.eq(opened()['//depot/main/b.txt'], { action = 'edit', change = cl })
  H.eq(table.concat(vim.fn.readfile(root .. '/main/b.txt'), '\n'), 'b3')
  child.lua([[_G.r = nil]])
  child.lua(
    ([[require('perforated.ops').delete_shelved(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.eq(p4({ 'describe', '-S', '-s', cl }):find('//depot/main/b.txt#', 1, true), nil)
  -- Each step showed a busy pop-up, closed when p4 was done.
  H.eq(child.lua_get('_G.busy'), {
    { msg = ('Shelving CL %s…'):format(cl), open = false },
    -- the shelf exists: hidden for the question, shown again
    { msg = ('Shelving CL %s…'):format(cl), open = false },
    { msg = ('Shelving CL %s…'):format(cl), open = false },
    { msg = ('Unshelving CL %s…'):format(cl), open = false },
    { msg = ('Deleting shelved files of CL %s…'):format(cl), open = false },
  })
end

T['m4']['shelf vs workspace after a re-shelve shows the new shelved content'] = function()
  setup()
  local cl = new_change('reshelve')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  H.write(root .. '/main/b.txt', 'b2\n')
  p4({ 'shelve', '-c', cl })
  H.write(root .. '/main/b.txt', 'b2 local\n')
  local spec = '//depot/main/b.txt@=' .. cl
  local function shelved_side()
    child.lua(
      ([[require('perforated.diff.tab').open_shelf_vs_workspace(require('perforated').workspace(), %q)]]):format(
        cl
      )
    )
    wait(
      ('vim.fn.bufnr(%q) > 0 and vim.b[vim.fn.bufnr(%q)].perforated_loaded == true'):format(
        'perforated://' .. spec,
        'perforated://' .. spec
      )
    )
  end
  local lines = ('vim.api.nvim_buf_get_lines(vim.fn.bufnr(%q), 0, -1, false)'):format(
    'perforated://' .. spec
  )
  shelved_side()
  H.eq(child.lua_get(lines), { 'b2' })
  -- The shelf on the left, the workspace file on the right, each named in its header.
  local wins = child.api.nvim_tabpage_list_wins(0)
  H.eq(child.lua_get([[require('perforated.views.base').normal_wins(0)]]), 3) -- panel + pair (+ footer)
  local bar = function(w)
    return child.api.nvim_get_option_value('winbar', { win = w })
  end
  H.eq(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(wins[2])), 'perforated://' .. spec)
  H.neq(bar(wins[2]):find('@=' .. cl .. ' (shelved)', 1, true), nil)
  H.eq(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(wins[3])), root .. '/main/b.txt')
  H.neq(bar(wins[3]):find(' main/b.txt ', 1, true), nil)
  H.neq(bar(wins[3]):find('(workspace)', 1, true), nil)
  child.cmd('tabclose')

  -- Re-shelve, replacing the shelf (what the shelve action's "replace" does).
  H.write(root .. '/main/b.txt', 'b3\n')
  p4({ 'shelve', '-f', '-c', cl })
  H.write(root .. '/main/b.txt', 'b3 local\n')
  shelved_side()
  wait(('vim.deep_equal(%s, { "b3" })'):format(lines))
end

local function changes_pending()
  return p4({ 'changes', '-s', 'pending' })
end

T['m4']['shelve / unshelve: busy pop-up from the command on, hidden while a question is up'] = function()
  setup()
  local cl = new_change('busy shelf')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  H.write(root .. '/main/b.txt', 'b2\n')
  p4({ 'shelve', '-c', cl })
  H.record_timeline(child)
  -- Shelve over the existing shelf: the pop-up is up before p4 is asked anything.
  H.eq(
    child.lua_get(([[(function()
        require('perforated.ops').shelve(require('perforated').workspace(), %q, nil,
          function(ok) _G.r = ok end)
        return _G.events
      end)()]]):format(cl)),
    { ('show Shelving CL %s…'):format(cl) }
  )
  wait('_G.r == true')
  local shelving = ('show Shelving CL %s…'):format(cl)
  H.eq(child.lua_get('_G.events'), { shelving, 'hide', 'confirm, 0 open', shelving, 'hide' })
  -- Unshelve a shelf that isn't one of our pending CLs: the target (default) is picked.
  p4({ 'revert', root .. '/main/b.txt' })
  child.lua(
    [[_G.r = nil; _G.events = {}
    require('perforated.p4').pending_changes = function(_, cb) vim.schedule(function() cb({}) end) end]]
  )
  child.lua(([[require('perforated.ops').unshelve(require('perforated').workspace(), %q, nil, nil,
      function(ok) _G.r = ok end)]]):format(cl))
  wait('_G.r ~= nil')
  local unshelving = ('show Unshelving CL %s…'):format(cl)
  H.eq(child.lua_get('_G.events'), { unshelving, 'hide', 'pick, 0 open', unshelving, 'hide' })
end

T['m4']['shelve over a shelf with files no longer opened: replace all (shelve -r)'] = function()
  setup()
  local cl = new_change('shelf r')
  p4({ 'edit', '-c', cl, root .. '/main/a.txt', root .. '/main/b.txt' })
  p4({ 'shelve', '-c', cl })
  p4({ 'reopen', '-c', 'default', root .. '/main/b.txt' }) -- b stays shelved, no longer in the CL
  local shelved = function()
    return p4({ '-ztag', 'describe', '-S', '-s', cl }):gsub('%.%.%. depotFile%d+ (%S+)', '%1')
  end
  child.lua(
    [[_G.asked = nil
    require('perforated.ui.prompt').confirm = function(msg, choices) _G.asked = { msg, choices }; return 1 end]]
  )
  -- "Replace" (1): -f, b stays in the shelf
  child.lua(
    ([[_G.r = nil; require('perforated.ops').shelve(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  local asked = child.lua_get('_G.asked')
  H.eq(asked[2], '&Replace\nReplace &all\n&Cancel')
  H.neq(asked[1]:find('//depot/main/b.txt', 1, true), nil) -- names what "all" would remove
  H.neq(shelved():find('//depot/main/b.txt', 1, true), nil)
  -- "Replace all" (2): -r, the shelf becomes exactly the opened files
  child.lua(
    [[require('perforated.ui.prompt').confirm = function(msg, choices) _G.asked = { msg, choices }; return 2 end]]
  )
  child.lua(
    ([[_G.r = nil; require('perforated.ops').shelve(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.eq(shelved():find('//depot/main/b.txt', 1, true), nil)
  H.neq(shelved():find('//depot/main/a.txt', 1, true), nil)
  -- nothing extra in the shelf now: the usual two choices (1 = Replace)
  child.lua(
    [[require('perforated.ui.prompt').confirm = function(msg, choices) _G.asked = { msg, choices }; return 1 end]]
  )
  child.lua(
    ([[_G.r = nil; require('perforated.ops').shelve(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.eq(child.lua_get('_G.asked[2]'), '&Replace\n&Cancel')
end

T['m4']['delete changelist: files move to default, shelf deleted, CL gone'] = function()
  setup()
  local cl = new_change('doomed')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  H.write(root .. '/main/b.txt', 'b2\n')
  p4({ 'shelve', '-c', cl })
  child.lua(
    [[_G.confirm_msg = nil; require('perforated.ui.prompt').confirm = function(msg) _G.confirm_msg = msg; return 1 end]]
  )
  H.record_busy(child)
  child.cmd('P4 change -d ' .. cl)
  wait('_G.confirm_msg ~= nil')
  H.neq(child.lua_get('_G.confirm_msg'):find('1 opened file', 1, true), nil)
  H.neq(child.lua_get('_G.confirm_msg'):find('1 shelved file', 1, true), nil)
  H.eq(
    vim.wait(10000, function()
      return not changes_pending():find('doomed', 1, true)
    end, 100),
    true
  )
  -- "Deleting CL N…" from the command on, hidden for the confirmation, back until it's done.
  wait(
    ('vim.deep_equal(_G.busy, { { msg = "Deleting CL %s…", open = false }, { msg = "Deleting CL %s…", open = false } })'):format(
      cl,
      cl
    )
  )
  H.eq(changes_pending():find('doomed', 1, true), nil)
  H.eq(opened()['//depot/main/b.txt'], { action = 'edit', change = 'default' })
  H.eq(table.concat(vim.fn.readfile(root .. '/main/b.txt'), '\n'), 'b2') -- edits kept
  -- The plugin's opened files follow (the change names the moved files).
  wait([[(require('perforated').workspace().opened or {})['//depot/main/b.txt'] ~= nil
    and require('perforated').workspace().opened['//depot/main/b.txt'].change == 'default']])
end

T['m4']['dd in the client view deletes a changelist with files: cancel, or move them'] = function()
  setup()
  local cl = new_change('has files')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  capture_confirm()
  child.cmd('P4')
  wait(
    [[(require('perforated.views.client')._get(require('perforated').workspace().key) or {}).data ~= nil]]
  )
  local function on_cl()
    for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find('has files', 1, true) then
        child.api.nvim_win_set_cursor(0, { i, 0 })
        return true
      end
    end
  end
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('has files', 1, true) ~= nil]]
  )
  -- Cancel: the changelist and its file stay
  child.lua('_G.ANSWER = 3')
  on_cl()
  child.type_keys('dd')
  wait('#_G.ASKED == 1')
  H.neq(child.lua_get('_G.ASKED[1]'):find('1 opened file', 1, true), nil)
  vim.uv.sleep(300)
  H.eq(opened()['//depot/main/b.txt'].change, cl)
  -- Move: the file goes to default, the changelist is gone
  child.lua('_G.ANSWER = 1')
  on_cl()
  child.type_keys('dd')
  wait('#_G.ASKED == 2')
  H.eq(
    vim.wait(10000, function()
      return not changes_pending():find('has files', 1, true)
    end, 100),
    true
  )
  H.eq(opened()['//depot/main/b.txt'], { action = 'edit', change = 'default' })
end

T['m4']['delete changelist: revert choice, empty CL, default refused'] = function()
  setup()
  local cl = new_change('revert me')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  H.write(root .. '/main/b.txt', 'b2\n')
  child.lua([[require('perforated.ui.prompt').confirm = function() return 2 end]]) -- "Revert them"
  child.lua(
    ([[require('perforated.ops').delete_change(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  H.eq(opened()['//depot/main/b.txt'], nil)
  H.eq(table.concat(vim.fn.readfile(root .. '/main/b.txt'), '\n'), 'b1')
  local empty = new_change('empty one')
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end; _G.r = nil]])
  child.lua(
    ([[require('perforated.ops').delete_change(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      empty
    )
  )
  wait('_G.r == true')
  H.eq(changes_pending():find('empty one', 1, true), nil)
  child.lua(
    [[_G.r = nil; require('perforated.ops').delete_change(require('perforated').workspace(), 'default', function(ok) _G.r = ok end)]]
  )
  wait('_G.r == false')
end

T['m4']['submit: confirmation float, s submits; buffer state follows'] = function()
  setup()
  local cl = new_change('ship it')
  child.cmd('P4 edit -c ' .. cl)
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua([[vim.bo.readonly = false]])
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'changed' })
  child.cmd('write')
  child.lua_notify(
    ('require("perforated.ops").submit(require("perforated").workspace(), %q)'):format(cl)
  )
  vim.uv.sleep(1500) -- the float waits for a key (the child can't answer RPC meanwhile)
  child.type_keys('s')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.neq(p4({ 'changes', '-s', 'submitted' }):find('ship it', 1, true), nil)
  H.eq(child.lua_get([[require('perforated').workspace().sticky_cl]]), vim.NIL)
end

local function wait_editor()
  wait([[vim.bo.filetype == 'perforated-description']])
end

T['m4']['shelve the default changelist: asks, then a new CL takes its files and is shelved'] = function()
  setup()
  p4({ 'edit', root .. '/main/a.txt', root .. '/main/b.txt' })
  capture_confirm()
  child.lua([[require('perforated.ops').shelve(require('perforated').workspace(), 'default', nil)]])
  wait_editor()
  H.eq(child.lua_get('_G.ASKED'), {
    "Files in the default changelist can't be shelved. Move its 2 file(s) to a new changelist and shelve that?",
  })
  child.type_keys('my shelf', '<C-s>')
  wait([[require('perforated.ui.toast') ~= nil and vim.bo.filetype ~= 'perforated-description']])
  local cl
  for _ = 1, 150 do
    local o = opened()
    local a = o['//depot/main/a.txt']
    if a and a.change ~= 'default' then
      cl = a.change
      break
    end
    vim.uv.sleep(100)
  end
  H.neq(cl, nil)
  H.eq(opened()['//depot/main/b.txt'].change, cl)
  for _ = 1, 150 do
    if p4({ 'describe', '-S', '-s', cl }):find('//depot/main/b.txt', 1, true) then
      break
    end
    vim.uv.sleep(100)
  end
  local d = p4({ 'describe', '-S', '-s', cl })
  H.neq(d:find('my shelf', 1, true), nil)
  H.neq(d:find('Shelved files', 1, true), nil)
  H.neq(d:find('//depot/main/a.txt', 1, true), nil)
end

T['m4'][':P4 shelve on a default file moves only it; quitting the editor moves nothing'] = function()
  setup()
  p4({ 'edit', root .. '/main/b.txt' })
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  capture_confirm()
  -- Cancelled in the editor: nothing moves
  child.cmd('P4 shelve %')
  wait_editor()
  H.eq(child.lua_get('_G.ASKED'), {
    "Files in the default changelist can't be shelved. Move 1 of its 2 file(s) to a new changelist and shelve that?",
  })
  child.type_keys('<Esc>', 'q') -- leave insert mode, then cancel (unmodified: no question)
  wait([[vim.bo.filetype ~= 'perforated-description']])
  vim.uv.sleep(300)
  H.eq(opened()['//depot/main/a.txt'].change, 'default')
  -- No to the question: no editor
  child.lua('_G.ANSWER = 2')
  child.cmd('P4 shelve %')
  wait([[#_G.ASKED == 2]])
  vim.uv.sleep(300)
  H.neq(child.bo.filetype, 'perforated-description')
  -- Yes: only a.txt moves
  child.lua('_G.ANSWER = 1')
  child.cmd('P4 shelve %')
  wait_editor()
  child.type_keys('just a', '<C-s>')
  local cl
  for _ = 1, 150 do
    local a = opened()['//depot/main/a.txt']
    if a and a.change ~= 'default' then
      cl = a.change
      break
    end
    vim.uv.sleep(100)
  end
  H.neq(cl, nil)
  H.eq(opened()['//depot/main/b.txt'].change, 'default')
  for _ = 1, 150 do
    if p4({ 'describe', '-S', '-s', cl }):find('Shelved files', 1, true) then
      break
    end
    vim.uv.sleep(100)
  end
  H.neq(p4({ 'describe', '-S', '-s', cl }):find('Shelved files', 1, true), nil)
end

T['m4']['submit the default changelist: the description editor, every line kept'] = function()
  setup()
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua_notify(
    [[require('perforated.ops').submit(require('perforated').workspace(), 'default')]]
  )
  vim.uv.sleep(1500) -- the float waits for a key (the child can't answer RPC meanwhile)
  child.type_keys('s')
  wait_editor()
  child.type_keys('line one', '<CR>', '<CR>', 'line three', '<C-s>')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  local d = p4({ 'describe', '-s', '2' })
  H.neq(d:find('line one\n\t\n\tline three', 1, true), nil)
end

T['m4']['submit / delete changelist: busy pop-up from the command on, hidden while asking'] = function()
  setup()
  H.record_timeline(child)
  -- Submit: up while the files are checked, hidden for the confirmation, back for the submit.
  local cl = new_change('busy submit')
  p4({ 'edit', '-c', cl, root .. '/main/b.txt' })
  H.write(root .. '/main/b.txt', 'b2\n')
  local submitting = ('show Submitting CL %s…'):format(cl)
  H.eq(
    child.lua_get(([[(function()
        require('perforated.ops').submit(require('perforated').workspace(), %q,
          function(ok) _G.r = ok end)
        return _G.events
      end)()]]):format(cl)),
    { submitting }
  )
  wait('_G.r == true')
  H.eq(child.lua_get('_G.events'), { submitting, 'hide', 'menu, 0 open', submitting, 'hide' })
  -- the result is still reported (the job has no pop-ups of its own now)
  H.neq(
    vim
      .iter(child.lua_get([[vim.tbl_map(function(t) return table.concat(t.lines, ' ') end,
      require('perforated.ui.toast').history())]]))
      :find(function(l)
        return l:find('submitted CL ' .. cl .. ' as CL', 1, true) ~= nil
      end),
    nil
  )
  -- Delete: up while the changelist is looked at, hidden for the confirmation, back for p4.
  cl = new_change('busy delete')
  p4({ 'edit', '-c', cl, root .. '/main/a.txt' })
  child.lua([[_G.r = nil; _G.events = {}]])
  local deleting = ('show Deleting CL %s…'):format(cl)
  H.eq(
    child.lua_get(([[(function()
        require('perforated.ops').delete_change(require('perforated').workspace(), %q,
          function(ok) _G.r = ok end)
        return _G.events
      end)()]]):format(cl)),
    { deleting }
  )
  wait('_G.r == true')
  H.eq(child.lua_get('_G.events'), { deleting, 'hide', 'confirm, 0 open', deleting, 'hide' })
  -- Cancelled at the question: stays closed.
  cl = new_change('kept')
  child.lua([[_G.r = nil; _G.events = {}; _G.answer = 2]])
  child.lua(([[require('perforated.ops').delete_change(require('perforated').workspace(), %q,
      function(ok) _G.r = ok end)]]):format(cl))
  wait('_G.r == false')
  H.eq(
    child.lua_get('_G.events'),
    { ('show Deleting CL %s…'):format(cl), 'hide', 'confirm, 0 open' }
  )
end

T['m4']['submit of an out-of-date file fails into quickfix'] = function()
  setup()
  local cl = new_change('late')
  child.cmd('P4 edit -c ' .. cl)
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  bob_submits('main/a.txt', 'l1\nbob\nl3\nl4\nl5\n')
  child.lua(
    ([[require('perforated.ops').run_submit(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == false')
  local qf = child.fn.getqflist()
  H.eq(#qf >= 1, true)
  H.neq(qf[1].text:find('resolve', 1, true) or qf[1].text:find('sync', 1, true), nil)
end

T['m4']['sync reloads the buffer without prompting; state follows'] = function()
  setup()
  -- every sync is confirmed: "Cancel" runs nothing
  child.lua(
    [[require('perforated.ui.prompt').confirm = function(msg) _G.asked = msg; return 3 end]]
  ) -- Sync/Preview/Cancel
  child.lua([[require('perforated.core.log').clear(); _G.r = nil]])
  child.cmd('P4 sync')
  H.eq(child.lua_get('_G.asked'), 'Sync the whole workspace?')
  child.cmd('P4 sync @1')
  H.eq(child.lua_get('_G.asked'), 'Sync the whole workspace to @1?')
  H.eq(H.wait(child, 'false', 500), false)
  H.eq(
    #child.lua_get(
      [[vim.tbl_filter(function(e) return vim.tbl_contains(e.argv, 'sync') end, require('perforated.core.log').entries())]]
    ),
    0
  )
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  bob_submits('main/a.txt', 'l1\nfrom bob\nl3\nl4\nl5\n')
  child.lua([[
    local jobs = require('perforated.jobs')
    local finish = jobs.finish
    jobs.finish = function(job, ...)
      _G.sizes = { job.files, job.total_files, job.bytes, job.total_bytes }
      return finish(job, ...)
    end
  ]])
  child.lua(
    [[require('perforated.ops').sync(require('perforated').workspace(), {}, function(ok) _G.r = ok end)]]
  )
  wait('_G.r == true')
  -- p4 sync's first record carries the totals the progress counts towards.
  H.eq(child.lua_get('_G.sizes'), { 1, 1, 21, 21 })
  wait([[vim.api.nvim_buf_get_lines(0, 1, 2, false)[1] == 'from bob']])
  wait([[(require('perforated.buffer').get() or {}).rec.haveRev == '2']])
  H.eq(child.bo.modified, false)
  H.eq(child.lua_get([[#require('perforated.jobs').list()]]), 0)

  -- Preview on request: `sync -n`, then the question again with the counts (cancelled here)
  child.lua([[
    _G.asks = {}
    require('perforated.ui.prompt').confirm = function(msg) table.insert(_G.asks, msg); return 2 end -- Preview, then Cancel
    _G.r = nil
  ]])
  child.cmd('P4 sync @1')
  wait('#_G.asks == 2')
  H.neq(child.lua_get('_G.asks[2]'):find('Preview: 1 updated', 1, true), nil)
  H.eq(child.api.nvim_buf_get_lines(0, 1, 2, false)[1], 'from bob') -- nothing synced

  -- g@ on a submitted changelist in the client view: the workspace goes back to CL 1
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  child.cmd('P4')
  -- Sections draw as their queries answer: wait for the Sync CL and Recent submitted.
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('Sync CL: 2', 1, true) ~= nil
      and table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('\n +▶ CL 1 ') ~= nil]]
  )
  local row
  for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if l:find('CL 1', 1, true) and not l:find('Sync CL', 1, true) then
      row = i
    end
  end
  child.api.nvim_win_set_cursor(0, { row, 0 })
  child.type_keys('g@')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('Sync CL: 1', 1, true) ~= nil]]
  )
  H.eq(table.concat(vim.fn.readfile(root .. '/main/a.txt'), '\n'), 'l1\nl2\nl3\nl4\nl5')

  -- :P4 sync @ with no number: pick a changelist
  child.lua(
    [[vim.ui.select = function(items, _, cb) for _, c in ipairs(items) do if c.change == '2' then return cb(c) end end end]]
  )
  child.cmd('P4 sync @')
  H.eq(
    vim.wait(10000, function()
      return table.concat(vim.fn.readfile(root .. '/main/a.txt'), '\n'):find('from bob', 1, true)
        ~= nil
    end, 100),
    true
  )
end

T['m4']['problem lists keep paths with spaces and " - ", and leave p4\'s sentences out'] = function()
  setup()
  local paths = child.lua([[
    local ws = require('perforated').workspace()
    local items = require('perforated.ops')._file_items(ws, {
      '//depot/plain.txt - must resolve //depot/plain.txt@=5 before submitting',
      '//depot/my dir/a b.txt - must resolve //depot/my dir/a b.txt@=5 before submitting',
      '//depot/my - dir/c - d.txt - must resolve //depot/my - dir/c - d.txt@=5 before submitting',
      '//depot/rev - dir/e f.txt#3 - must resolve #4',
      '//depot/rev dir/g.txt#3 - is opened - and more',
      '//depot/other.txt - can only be opened - by one user',
    }, 'must resolve', 'unresolved')
    local all = require('perforated.ops')._file_items(ws, {
      'Submit aborted - fix the problems, then try again',
      '//depot/rev dir/g.txt#3 - is opened - and more',
    }, nil, 'submit_error')
    return {
      vim.tbl_map(function(i) return i.user_data.depotFile end, items),
      vim.tbl_map(function(i) return { i.user_data.depotFile, i.text } end, all),
    }
  ]])
  H.eq(paths[1], {
    '//depot/plain.txt',
    '//depot/my dir/a b.txt',
    '//depot/my - dir/c - d.txt',
    '//depot/rev - dir/e f.txt',
  })
  H.eq(#paths[2], 1)
  H.eq(paths[2][1][1], '//depot/rev dir/g.txt')
  H.neq(paths[2][1][2]:find('is opened - and more', 1, true), nil)
end

--- A shelf of a.txt and b.txt, both reverted, b.txt then made writable with local text.
local function shelf_with_writable_file()
  local cl = new_change('two files')
  p4({ 'edit', '-c', cl, root .. '/main/a.txt', root .. '/main/b.txt' })
  H.write(root .. '/main/a.txt', 'a shelved\n')
  H.write(root .. '/main/b.txt', 'b shelved\n')
  p4({ 'shelve', '-c', cl })
  p4({ 'revert', root .. '/main/...' })
  vim.uv.fs_chmod(root .. '/main/b.txt', tonumber('644', 8))
  H.write(root .. '/main/b.txt', 'b local\n')
  return cl
end

--- Unshelve `cl` into itself; returns the result message and the unshelve commands run.
local function unshelve_into_itself(cl)
  child.lua([[_G.r = nil]])
  child.lua(
    ([[require('perforated.ops').unshelve(require('perforated').workspace(), %q, nil, %q, function(ok) _G.r = ok end)]]):format(
      cl,
      cl
    )
  )
  wait('_G.r ~= nil')
  local msg = child.lua_get([[(function()
    for _, t in ipairs(require('perforated.ui.toast').history()) do
      local s = t.title .. ' ' .. table.concat(t.lines, ' ')
      if s:find('unshelved', 1, true) then return s end
    end
  end)()]])
  local cmds = child.lua_get([[vim.tbl_map(function(e) return table.concat(e.argv, ' ') end,
    vim.tbl_filter(function(e) return vim.tbl_contains(e.argv or {}, 'unshelve') end,
      require('perforated.core.log').entries()))]])
  return msg, cmds
end

T['m4']['unshelve: overwriting writable files unshelves only those again'] = function()
  setup()
  local cl = shelf_with_writable_file()
  local msg, cmds = unshelve_into_itself(cl)
  H.eq(#cmds, 2)
  H.eq(cmds[2]:find(' -f ', 1, true) ~= nil, true, cmds[2])
  H.eq(
    cmds[2]:find('b.txt', 1, true) ~= nil and cmds[2]:find('a.txt', 1, true) == nil,
    true,
    cmds[2]
  )
  H.neq(msg:find('unshelved 2 file(s)', 1, true), nil, msg)
  H.eq(table.concat(vim.fn.readfile(root .. '/main/b.txt'), '\n'), 'b shelved')
  H.eq(opened()['//depot/main/a.txt'], { action = 'edit', change = cl })
  H.eq(opened()['//depot/main/b.txt'], { action = 'edit', change = cl })
end

T['m4']['unshelve: not overwriting a writable file counts only the others'] = function()
  setup()
  child.lua([[require('perforated.ui.prompt').confirm = function() return 2 end]])
  local cl = shelf_with_writable_file()
  local msg, cmds = unshelve_into_itself(cl)
  H.eq(#cmds, 1)
  H.neq(msg:find('unshelved 1 file(s)', 1, true), nil, msg)
  H.eq(table.concat(vim.fn.readfile(root .. '/main/b.txt'), '\n'), 'b local')
  H.eq(opened()['//depot/main/b.txt'], nil)
end

T['m4']['unshelve: a file with spaces that must be resolved reaches quickfix'] = function()
  setup()
  local file = root .. '/main/my dir/a - b.txt'
  H.write(file, 'one\n')
  p4({ 'add', file })
  p4({ 'submit', '-d', 'spaced' })
  local cl = new_change('spaced shelf')
  p4({ 'edit', '-c', cl, file })
  H.write(file, 'shelved\n')
  p4({ 'shelve', '-c', cl })
  p4({ 'revert', file })
  p4({ 'edit', file }) -- opened again: unshelving it needs a resolve
  child.lua(([[
      local qf = require('perforated.ui.qf')
      local set = qf.set
      qf.set = function(spec)
        _G.listed = vim.tbl_map(function(i) return i.filename end, spec.items)
        return set(spec)
      end
      require('perforated.ops').unshelve(
        require('perforated').workspace(), %q, nil, 'default', function(ok) _G.r = ok end
      )
    ]]):format(cl))
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.listed'), { '//depot/main/my dir/a - b.txt' })
end

T['m4']['sync: every unresolved file in quickfix, then the resolve prompt'] = function()
  setup()
  -- b.txt: already unresolved before this sync (synced outside the plugin)
  p4({ 'edit', root .. '/main/b.txt' })
  bob_submits('main/b.txt', 'bob b\n')
  p4({ 'sync', root .. '/main/b.txt' })
  -- a.txt: opened here, bob changes another line → this sync reports "must resolve"
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  bob_submits('main/a.txt', 'l1\nl2\nl3\nl4\nbob5\n')
  child.lua_notify(
    [[require('perforated.ops').sync(require('perforated').workspace(), {}, function(ok) _G.r = ok end)]]
  )
  vim.uv.sleep(3000) -- the "Resolve now?" menu waits for a key (no RPC meanwhile)
  child.type_keys('l') -- later
  wait('_G.r == true')
  local qf = child.lua_get(
    [[vim.tbl_map(function(e) return vim.api.nvim_buf_get_name(e.bufnr) end, vim.fn.getqflist())]]
  )
  table.sort(qf)
  H.eq(qf, { root .. '/main/a.txt', root .. '/main/b.txt' })
  -- Each entry says R resolves it.
  child.cmd('copen')
  H.eq(
    vim.tbl_map(function(l)
      return vim.endswith(l, ' · R resolves')
    end, child.api.nvim_buf_get_lines(0, 0, -1, false)),
    { true, true }
  )
  -- R on an entry resolves it (clean merge for a.txt) and the entry leaves the list.
  H.stub_menu(child) -- the result pop-up
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.type_keys('R')
  H.eq(
    vim.wait(10000, function()
      return p4({ '-ztag', 'fstat', '-Ru', root .. '/main/a.txt' }) == ''
    end, 100),
    true
  )
  wait([[#vim.fn.getqflist() == 1]])
  -- Resolved elsewhere (here: outside the plugin, then any change event): the list follows.
  p4({ 'resolve', '-ay', root .. '/main/b.txt' })
  child.lua([[require('perforated.core.events').emit('Changed', {})]])
  wait([[#vim.fn.getqflist() == 0]])
  H.neq(child.lua_get([[vim.fn.getqflist({ title = 1 }).title]]):find('all resolved$'), nil)
  -- Empty now: its window closes (it would keep the focus and the space).
  wait([[vim.fn.getqflist({ winid = 0 }).winid == 0]])
end

T['m4']['the resolve list re-checks only the files a change names'] = function()
  setup()
  -- b.txt unresolved (synced outside the plugin), in a list of files to resolve
  p4({ 'edit', root .. '/main/b.txt' })
  bob_submits('main/b.txt', 'bob b\n')
  p4({ 'sync', root .. '/main/b.txt' })
  child.lua(([[local qf = require('perforated.ui.qf')
    qf.set({ title = 'P4 · must resolve', kind = 'unresolved', items = {
      qf.item(%q, 'must resolve', { kind = 'unresolved' }) } })]]):format(root .. '/main/b.txt'))
  -- Resolved outside the plugin; then a change naming another file: b.txt isn't asked about.
  p4({ 'resolve', '-ay', root .. '/main/b.txt' })
  local function changed(rel)
    child.lua(
      ([[local ws = require('perforated').workspace(vim.fn.bufnr(%q))
        require('perforated.checkout').changed(ws, { files = { %q } })]]):format(
        root .. '/main/a.txt',
        root .. '/' .. rel
      )
    )
  end
  changed('main/a.txt')
  vim.uv.sleep(1000)
  H.wait_idle(child)
  H.eq(child.lua_get('#vim.fn.getqflist()'), 1)
  -- The background check's news names its files the same way.
  child.lua(
    ([[local ws = require('perforated').workspace(vim.fn.bufnr(%q))
      require('perforated.core.events').emit('Changed', { ws = ws.key, source = 'poll', files = { %q } })]]):format(
      root .. '/main/a.txt',
      root .. '/main/a.txt'
    )
  )
  vim.uv.sleep(1000)
  H.wait_idle(child)
  H.eq(child.lua_get('#vim.fn.getqflist()'), 1)
  -- A change naming it: the list follows.
  changed('main/b.txt')
  wait([[#vim.fn.getqflist() == 0]])
end

T['m4']['reconcile scans only the configured paths; p changes them'] = function()
  setup({ client_view = { reconcile = { paths = { 'team' } } } })
  H.write(root .. '/team/new.txt', 'x\n')
  H.write(root .. '/other/noise.txt', 'y\n')
  child.cmd('P4')
  wait(
    [[(require('perforated.views.client')._get(require('perforated').workspace().key) or {}).data ~= nil]]
  )
  local function goto_line(text)
    for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find(text, 1, true) then
        child.api.nvim_win_set_cursor(0, { i, 0 })
        return l
      end
    end
  end
  H.neq(goto_line('Workspace reconcile'):find('team', 1, true), nil)
  child.type_keys('l')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('new.txt', 1, true) ~= nil]]
  )
  H.eq(
    table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('noise.txt', 1, true),
    nil
  )
  -- r scans again (a finished scan isn't repeated by expanding)
  H.write(root .. '/team/newer.txt', 'z\n')
  goto_line('Workspace reconcile')
  child.type_keys('r')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('newer.txt', 1, true) ~= nil]]
  )
  -- p with an empty answer: the whole client
  child.lua([[require('perforated.ui.prompt').input = function(_, cb) cb('') end]])
  goto_line('Workspace reconcile')
  child.type_keys('p')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('noise.txt', 1, true) ~= nil]]
  )
end

--- The client view open on a reconcile scan of an edit (main/a.txt), a delete (main/b.txt) and an
--- add (main/new.txt).
local function reconcile_scanned()
  setup()
  local a = root .. '/main/a.txt'
  vim.uv.fs_chmod(a, tonumber('644', 8))
  H.write(a, 'l1\nl2 changed\nl3\nl4\nl5\n')
  local later = os.time() + 60
  vim.uv.fs_utime(a, later, later) -- `status -m` looks at files whose mtime moved
  os.remove(root .. '/main/b.txt')
  H.write(root .. '/main/new.txt', 'n1\n')
  child.cmd('P4')
  wait(
    [[(require('perforated.views.client')._get(require('perforated').workspace().key) or {}).data ~= nil]]
  )
  local function goto_line(text)
    for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find(text, 1, true) then
        child.api.nvim_win_set_cursor(0, { i, 0 })
        return l
      end
    end
  end
  goto_line('Workspace reconcile')
  child.type_keys('l')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('(3 ·', 1, true) ~= nil]]
  )
  return goto_line
end

--- The two sides of the current diff tab: their buffer names.
local function diff_sides()
  return child.lua([[
    local names = {}
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.wo[w].diff then
        names[#names + 1] = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w))
      end
    end
    return names
  ]])
end

T['m4']['reconcile: d diffs a found edit, add or delete; o opens one, not a delete'] = function()
  local goto_line = reconcile_scanned()
  local view_tab = child.api.nvim_get_current_tabpage()
  local tabs = #child.api.nvim_list_tabpages() + 1 -- the diff opens a tab of its own
  local function back()
    child.cmd('tabclose')
    child.api.nvim_set_current_tabpage(view_tab)
  end
  -- edit: the have revision against the file
  goto_line('main/a.txt')
  child.type_keys('d')
  wait(('#vim.api.nvim_list_tabpages() == %d and vim.wo.diff'):format(tabs))
  local sides = diff_sides()
  H.eq(#sides, 2)
  H.neq(sides[1]:find('//depot/main/a.txt#1', 1, true), nil)
  H.eq(sides[2], root .. '/main/a.txt')
  back()
  -- add: nothing against the file
  goto_line('main/new.txt')
  child.type_keys('d')
  wait(('#vim.api.nvim_list_tabpages() == %d and vim.wo.diff'):format(tabs))
  sides = diff_sides()
  H.neq(sides[1]:find('not in depot', 1, true), nil)
  H.eq(sides[2], root .. '/main/new.txt')
  back()
  -- delete: the have revision against nothing
  goto_line('main/b.txt')
  child.type_keys('d')
  wait(('#vim.api.nvim_list_tabpages() == %d and vim.wo.diff'):format(tabs))
  sides = diff_sides()
  H.neq(sides[1]:find('//depot/main/b.txt#1', 1, true), nil)
  H.neq(sides[2]:find('deleted locally', 1, true), nil)
  back()
  -- o: a deleted file has nothing to open
  goto_line('main/b.txt')
  local before = child.api.nvim_get_current_buf()
  child.type_keys('o')
  H.eq(child.api.nvim_get_current_buf(), before)
  goto_line('main/new.txt')
  child.type_keys('o')
  wait(('vim.api.nvim_buf_get_name(0) == %q'):format(root .. '/main/new.txt'))
end

T['m4']['reconcile: a on the section header asks with counts, then opens every found file'] = function()
  local goto_line = reconcile_scanned()
  child.lua([[
    _G.ASKED = {}
    require('perforated.ui.prompt').confirm = function(msg)
      table.insert(_G.ASKED, msg)
      return _G.ANSWER
    end
  ]])
  -- Cancel: nothing opened, the files stay
  child.lua('_G.ANSWER = 2')
  goto_line('Workspace reconcile')
  child.type_keys('a')
  H.eq(
    child.lua_get('_G.ASKED'),
    { 'Open 3 file(s) found by the reconcile scan? (1 edit, 1 add, 1 delete)' }
  )
  H.eq(opened(), {})
  H.neq(goto_line('main/new.txt'), nil)
  -- Open: all three, and they leave the section
  child.lua('_G.ANSWER = 1')
  goto_line('Workspace reconcile')
  child.type_keys('a')
  wait([[#_G.ASKED == 2]])
  local want = {
    ['//depot/main/a.txt'] = 'edit',
    ['//depot/main/b.txt'] = 'delete',
    ['//depot/main/new.txt'] = 'add',
  }
  for _ = 1, 150 do
    local o = opened()
    if vim.tbl_count(o) == 3 then
      break
    end
    vim.uv.sleep(100)
  end
  local got = {}
  for depot, f in pairs(opened()) do
    got[depot] = f.action
  end
  H.eq(got, want)
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('(0 ·', 1, true) ~= nil]]
  )
end

T['m4']['reconcile: p keeps paths with spaces, escaped or quoted'] = function()
  setup()
  H.write(root .. '/my dir/new.txt', 'x\n')
  H.write(root .. '/an other/new2.txt', 'y\n')
  H.write(root .. '/noise/n.txt', 'z\n')
  child.cmd('P4')
  wait(
    [[(require('perforated.views.client')._get(require('perforated').workspace().key) or {}).data ~= nil]]
  )
  local function goto_line(text)
    for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find(text, 1, true) then
        child.api.nvim_win_set_cursor(0, { i, 0 })
        return l
      end
    end
  end
  child.lua([[
    require('perforated.ui.prompt').input = function(opts, cb)
      _G.DEFAULT = opts.default
      cb(_G.TYPED)
    end
  ]])
  child.lua([=[_G.TYPED = [[my\ dir "an other"]]]=])
  goto_line('Workspace reconcile')
  child.type_keys('p')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('new2.txt', 1, true) ~= nil]]
  )
  local all = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  H.neq(all:find('my dir/new.txt', 1, true), nil)
  H.eq(all:find('noise/n.txt', 1, true), nil)
  H.neq(goto_line('Workspace reconcile'):find('"my dir" "an other"', 1, true), nil)
  -- The prompt shows the paths escaped, so <CR> keeps them
  child.lua([[_G.TYPED = nil]])
  child.type_keys('p')
  H.eq(child.lua_get('_G.DEFAULT'), [[my\ dir an\ other]])
  H.eq(
    child.lua_get(
      [[require('perforated.views.client').split_scope(...)]],
      { [[a\ b 'c d' e "f\"g" ]] }
    ),
    { 'a b', 'c d', 'e', 'f"g' }
  )
end

T['m4']['resolve: -am takes clean merges; conflicts go to the merge tool'] = function()
  setup()
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua([[vim.bo.readonly = false]])
  -- local edit of line 5; bob edits line 2 (clean) → -am resolves
  child.api.nvim_buf_set_lines(0, 4, 5, false, { 'mine5' })
  child.cmd('write')
  bob_submits('main/a.txt', 'l1\nbob2\nl3\nl4\nl5\n')
  p4({ 'sync' })
  H.stub_menu(child)
  H.record_busy(child)
  child.lua(
    [[require('perforated.resolve').run(require('perforated').workspace(), nil, function(n, left) _G.r = { n, left } end)]]
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), { 1, 0 })
  -- a centred busy pop-up while p4 worked, then the result, centred, waiting for a key
  H.eq(
    child.lua_get('_G.busy'),
    { { msg = 'Resolving every file that needs it…', open = false } }
  )
  H.eq(child.lua_get('_G.menus[1].title'), 'Resolve')
  H.eq(child.lua_get('_G.menus[1].header'), { '1 file(s) merged automatically:', '  main/a.txt' })
  H.eq(child.lua_get('_G.menus[1].keys'), { '<CR>' })
  H.eq(p4({ '-ztag', 'fstat', '-Ru', root .. '/main/a.txt' }), '')
  -- conflict on line 1: the tool writes the result and exits 0
  wait([[vim.api.nvim_buf_get_lines(0, 1, 2, false)[1] == 'bob2']]) -- reloaded after -am
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'mine1' })
  child.cmd('write')
  bob_submits('main/a.txt', 'bob1\nbob2\nl3\nl4\nl5\n')
  p4({ 'sync' })
  local result, log = server.dir .. '/result.txt', server.dir .. '/merge.log'
  H.write(result, 'merged1\nbob2\nl3\nl4\nmine5\n')
  child.lua(
    ([[require('perforated.config').set({ merge = { tool = 'FAKE_MERGE_RESULT=%s FAKE_MERGE_LOG=%s %s' } })]]):format(
      result,
      log,
      H.root .. '/tests/bin/fake-merge'
    )
  )
  child.lua(
    [[_G.r = nil; require('perforated.resolve').run(require('perforated').workspace(), nil, function(n, left) _G.r = { n, left } end)]]
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), { 1, 0 })
  H.eq(
    child.lua_get('_G.menus[#_G.menus].header'),
    { '1 file(s) merged with your merge tool:', '  main/a.txt' }
  )
  local args = vim.fn.readfile(log)
  H.eq(#args, 4)
  -- base, theirs, yours, merged; the depot revisions in folders saying what they are
  H.eq(args[1]:match('/base #2/depot/main/a%.txt$') ~= nil, true)
  H.eq(args[2]:match('/theirs #3/depot/main/a%.txt$') ~= nil, true)
  H.eq(args[3], root .. '/main/a.txt')
  H.eq(args[4]:match('/merged/a%.txt$') ~= nil, true)
  H.eq(child.api.nvim_buf_get_lines(0, 0, 1, false)[1], 'merged1')
  H.eq(p4({ '-ztag', 'fstat', '-Ru', root .. '/main/a.txt' }), '')
end

T['m4']['resolve: a cancelled merge leaves the file unresolved in quickfix'] = function()
  setup({ merge = { tool = 'FAKE_MERGE_EXIT=1 ' .. H.root .. '/tests/bin/fake-merge' } })
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua([[vim.bo.readonly = false]])
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'mine1' })
  child.cmd('write')
  bob_submits('main/a.txt', 'bob1\nl2\nl3\nl4\nl5\n')
  p4({ 'sync' })
  H.stub_menu(child)
  child.lua(
    [[require('perforated.resolve').run(require('perforated').workspace(), nil, function(n, left) _G.r = { n, left } end)]]
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), { 0, 1 })
  local qf = child.fn.getqflist()
  H.eq(#qf, 1)
  H.neq(qf[1].text:find('exited with 1', 1, true), nil)
  H.neq(p4({ '-ztag', 'fstat', '-Ru', root .. '/main/a.txt' }), '')
  -- Never silent: the centred result names the file and why, and offers the quickfix list.
  local menu = child.lua_get('_G.menus[#_G.menus]')
  H.eq(menu.title, 'Resolve')
  H.eq(menu.header[1], '1 file(s) left unresolved:')
  H.eq(menu.header[2], '  main/a.txt  (merge tool exited with 1)')
  H.eq(menu.keys, { '<CR>', 'c' })
end

--- Alice edits line 1 of each file (opened, not submitted), bob submits another line 1, and
--- alice syncs: each file then needs a resolve that conflicts.
local function conflicts(rels)
  for _, rel in ipairs(rels) do
    p4({ 'edit', root .. '/' .. rel })
    H.write(root .. '/' .. rel, 'mine1\n')
    bob_submits(rel, 'bob1\n')
  end
  p4({ 'sync' })
end

local function run_resolve()
  child.lua([[_G.r = nil
    require('perforated.resolve').run(require('perforated').workspace(), nil,
      function(n, left) _G.r = { n, left } end)]])
  wait('_G.r ~= nil')
  return child.lua_get('_G.r')
end

T['m4']['resolve: the pop-up lists the files, six per section, then how many more'] = function()
  setup()
  -- eight clean merges (h..a, so the list is sorted, not in p4's order) and one conflict
  local names = { 'h', 'g', 'f', 'e', 'd', 'c', 'b', 'a' }
  local files = { ['m/z.txt'] = 'z1\n' }
  for _, n in ipairs(names) do
    files['m/' .. n .. '.txt'] = 'l1\nl2\nl3\n'
  end
  server:submit_files('alice_ws', root, files, 'nine files')
  p4({ 'edit', root .. '/m/...' })
  for _, n in ipairs(names) do
    H.write(root .. '/m/' .. n .. '.txt', 'l1\nl2\nmine3\n')
  end
  H.write(root .. '/m/z.txt', 'mine-z\n')
  local bp4 = function(args)
    server:p4(args, { client = 'bob_ws', user = 'bob', cwd = bob })
  end
  bp4({ 'sync' })
  bp4({ 'edit', bob .. '/m/...' })
  for _, n in ipairs(names) do
    H.write(bob .. '/m/' .. n .. '.txt', 'bob1\nl2\nl3\n')
  end
  H.write(bob .. '/m/z.txt', 'bob-z\n')
  bp4({ 'submit', '-d', 'bob edits all nine' })
  p4({ 'sync' })
  local result = server.dir .. '/result.txt'
  H.write(result, 'merged-z\n')
  child.lua(
    ([[require('perforated.config').set({ merge = { tool = 'FAKE_MERGE_RESULT=%s %s' } })]]):format(
      result,
      H.root .. '/tests/bin/fake-merge'
    )
  )
  H.stub_menu(child)
  H.eq(run_resolve(), { 9, 0 })
  H.eq(child.lua_get('_G.menus[#_G.menus].header'), {
    '8 file(s) merged automatically:',
    '  m/a.txt',
    '  m/b.txt',
    '  m/c.txt',
    '  m/d.txt',
    '  m/e.txt',
    '  m/f.txt',
    '  … and 2 more',
    '1 file(s) merged with your merge tool:',
    '  m/z.txt',
  })
end

T['m4']['resolve: :P4 cancel during the merge loop stops it after the open tool'] = function()
  setup()
  conflicts({ 'main/a.txt', 'main/b.txt' })
  local log = server.dir .. '/merges.log'
  local tool = server.dir .. '/slow-merge'
  H.write(tool, ('#!/bin/sh\necho "$3" >> %s\nsleep 1\nexit 1\n'):format(log))
  vim.uv.fs_chmod(tool, tonumber('755', 8))
  child.lua(('require("perforated.config").set({ merge = { tool = %q } })'):format(tool))
  H.stub_menu(child)
  child.lua([[_G.r = nil
    require('perforated.resolve').run(require('perforated').workspace(), nil,
      function(n, left) _G.r = { n, left } end)]])
  -- While the first file's tool is open:
  H.eq(
    vim.wait(10000, function()
      return vim.uv.fs_stat(log) ~= nil
    end, 20),
    true
  )
  child.cmd('P4 cancel')
  wait('_G.r ~= nil')
  H.eq(#vim.fn.readfile(log), 1) -- the tool wasn't opened for the second file
  H.eq(child.lua_get('_G.r'), { 0, 2 })
  local texts = vim.tbl_map(function(i)
    return i.text
  end, child.fn.getqflist())
  table.sort(texts)
  H.eq(#texts, 2)
  H.neq(table.concat(texts, '\n'):find('resolve cancelled', 1, true), nil)
  H.neq(
    table.concat(child.lua_get('_G.menus[#_G.menus].header'), '\n'):find('cancelled', 1, true),
    nil
  )
end

T['m4']['resolve: a failed check of what\'s left is an error, not "merged"'] = function()
  setup()
  conflicts({ 'main/a.txt' })
  local wrapper = server.dir .. '/failing-p4'
  H.write(
    wrapper,
    ('#!/bin/sh\ncase "$*" in *"resolve -n -o"*) echo "Connect to server failed" >&2; exit 1;; esac\nexec %s "$@"\n'):format(
      P.p4
    )
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    'vim.g.perforated = vim.tbl_extend("force", vim.g.perforated, { p4 = ... })',
    { wrapper }
  )
  child.lua([[require('perforated.config').reload()]])
  H.stub_menu(child)
  H.eq(run_resolve(), { 0, 0 })
  local header = table.concat(child.lua_get('_G.menus[#_G.menus].header'), '\n')
  H.eq(header:find('merged automatically', 1, true), nil)
  H.neq(header:find("checking what's left failed", 1, true), nil)
  H.neq(header:find('Connect to server failed', 1, true), nil)
  H.neq(p4({ '-ztag', 'fstat', '-Ru', root .. '/main/a.txt' }), '') -- still unresolved
end

T['m4']["resolve: a GUI merge tool that can't open says why"] = function()
  -- What the tool printed (here: a GUI tool's display error) is the reason.
  local log = root .. '/merge.log'
  setup({
    merge = {
      -- p4merge with an unreachable $DISPLAY: Qt's lines, then SIGABRT. `exec`, as bash does
      -- for `sh -c 'tool …'`: Neovim sees the signal itself (code 0, signal 6), no shell's 134.
      tool = ("FAKE_MERGE_LOG=%s FAKE_MERGE_SIGNAL=ABRT FAKE_MERGE_STDERR='%s' exec %s"):format(
        log,
        table.concat({
          'qt.qpa.xcb: could not connect to display :1',
          'This application failed to start because no Qt platform plugin could be initialized.',
          '',
          'Available platform plugins are: eglfs, minimal, offscreen, xcb.',
          '',
          'Aborted (core dumped)',
        }, '\\n'),
        H.root .. '/tests/bin/fake-merge'
      ),
    },
    diff = { external_terminal = false }, -- run as a GUI tool
  })
  child.lua([[vim.env.DISPLAY = ':0']])
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua([[vim.bo.readonly = false]])
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'mine1' })
  child.cmd('write')
  bob_submits('main/a.txt', 'bob1\nl2\nl3\nl4\nl5\n')
  p4({ 'sync' })
  H.stub_menu(child)
  local function resolve()
    child.lua([[_G.r = nil
      _G.ws = _G.ws or require('perforated').workspace()
      require('perforated.resolve').run(_G.ws, nil,
        function(n, left) _G.r = { n, left } end)]])
    wait('_G.r ~= nil')
    H.eq(child.lua_get('_G.r'), { 0, 1 })
    return child.lua_get('_G.menus[#_G.menus]').header[2]
  end
  H.eq(
    resolve(),
    '  main/a.txt  (merge tool exited with 134: qt.qpa.xcb: could not connect to display :1)'
  )
  H.eq(vim.fn.filereadable(log), 1)
  -- No display at all (tmux started outside the desktop): said before launching anything.
  vim.fn.delete(log)
  child.lua([[vim.env.DISPLAY = nil; vim.env.WAYLAND_DISPLAY = nil]])
  if child.lua_get([[vim.fn.has('mac')]]) == 0 then
    H.neq(resolve():find('no display: $DISPLAY and $WAYLAND_DISPLAY are unset', 1, true), nil)
    H.eq(vim.fn.filereadable(log), 0) -- the tool never ran
  end
end

T['m4'][':P4 reopen moves the current file to another changelist'] = function()
  setup()
  local cl = new_change('target')
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.cmd('P4 reopen -c ' .. cl)
  H.eq(
    vim.wait(10000, function()
      return (opened()['//depot/main/a.txt'] or {}).change == cl
    end, 100),
    true
  )
end

T['m4']['delete wipes the buffer; move renames the buffer and keeps it attached'] = function()
  setup()
  child.cmd('P4 move ' .. root .. '/main/renamed.txt')
  wait(([[vim.api.nvim_buf_get_name(0) == %q]]):format(root .. '/main/renamed.txt'))
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/main/renamed.txt'].action, 'move/add')
  H.eq(vim.fn.filereadable(root .. '/main/a.txt'), 0)
  child.cmd('edit ' .. root .. '/main/b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  local b = child.api.nvim_get_current_buf()
  child.cmd('P4 delete')
  wait(('not vim.api.nvim_buf_is_valid(%d)'):format(b))
  H.eq(opened()['//depot/main/b.txt'].action, 'delete')
end

T['m4']["sync: a writable file p4 can't clobber: quickfix, a centred pop-up, the result says so"] = function()
  setup()
  bob_submits('main/b.txt', 'bob b\n')
  vim.uv.fs_chmod(root .. '/main/b.txt', tonumber('644', 8))
  -- the pop-up waits for a key: record what it shows and answer OK
  child.lua(
    [[_G.menu = nil
    require('perforated.ui.float').menu = function(opts) _G.menu = opts; return opts.items[1], '' end]]
  )
  H.record_busy(child)
  child.lua(
    [[_G.r = nil
    require('perforated.ops').sync(require('perforated').workspace(), {}, function(ok) _G.r = ok end)]]
  )
  wait('_G.r ~= nil')
  local menu =
    child.lua_get([[{ title = _G.menu.title, relative = _G.menu.relative, header = _G.menu.header,
    keys = vim.tbl_map(function(i) return i.key end, _G.menu.items) }]])
  H.eq(menu.title, 'Sync: not everything went through')
  H.eq(menu.relative, 'editor') -- centred
  local header = table.concat(menu.header, '\n')
  H.neq(header:find('1 file(s) were NOT updated', 1, true), nil)
  H.neq(header:find('main/b.txt', 1, true), nil)
  H.eq(menu.keys, { '<CR>', 'c' }) -- nothing to resolve: OK, or open the list
  -- the result message names it too
  local said = table.concat(
    child.lua_get(
      [[vim.tbl_map(function(t) return t.title .. ' ' .. table.concat(t.lines, ' ') end, require('perforated.ui.toast').history())]]
    ),
    '\n'
  )
  H.neq(said:find('1 not updated (writable, not opened)', 1, true), nil)
  -- once the files to resolve are done, the list doesn't claim "all resolved" while it still
  -- holds a file the sync couldn't update
  child.lua(([[local qf = require('perforated.ui.qf')
    qf.set({ title = 'P4 sync · 2 file(s) need attention', kind = 'sync_attention', items = {
      qf.item(%q, "can't clobber writable file (not opened)", { kind = 'sync_attention' }),
      qf.item(%q, 'must resolve', { kind = 'unresolved' }),
    } })
    qf.prune_resolved()]]):format(root .. '/main/b.txt', root .. '/main/a.txt'))
  wait([[#vim.fn.getqflist() == 1]]) -- a.txt isn't unresolved: dropped
  H.eq(
    child.lua_get([[vim.fn.getqflist({ title = 1 }).title]]),
    'P4 sync · 2 file(s) need attention'
  )
  local qf = child.lua_get(
    [[vim.tbl_map(function(e) return vim.api.nvim_buf_get_name(e.bufnr) .. ' ' .. e.text end, vim.fn.getqflist())]]
  )
  H.eq(#qf, 1)
  H.neq(qf[1]:find(root .. '/main/b.txt', 1, true), nil)
  H.neq(qf[1]:find("can't clobber", 1, true), nil)
  H.eq(table.concat(vim.fn.readfile(root .. '/main/b.txt'), '\n'), 'b1')
end

T['m4']["sync: a file p4 couldn't clobber isn't counted, however its path is spelled"] = function()
  setup()
  child.lua(
    [[require('perforated.ui.float').menu = function(opts) return opts.items[1], '' end
    local root = ...
    local ws = require('perforated').workspace()
    local run = ws.run
    ws.run = function(self, args, opts, cb)
      if args[1] ~= 'sync' then
        return run(self, args, opts, cb)
      end
      local recs = {
        { clientFile = root .. '/main/a.txt', action = 'updated' },
        { clientFile = root .. '/main/b.txt', action = 'updated' },
      }
      _G.kept = opts.keep_records
      -- as the runner does: each record streams to on_record; kept only if asked
      for _, r in ipairs(recs) do
        if opts.on_record then opts.on_record(r) end
      end
      local kept = opts.keep_records ~= false and recs or {}
      cb({ ok = false, records = kept, all = kept, count = #recs, warnings = {},
        errors = { "Can't clobber writable file " .. root .. '/main/./b.txt' } })
    end
    _G.r = nil
    require('perforated.ops')._run_sync(ws, {}, 'workspace', nil, true, function(ok) _G.r = ok end)]],
    { root }
  )
  wait('_G.r ~= nil')
  local said = table.concat(
    child.lua_get(
      [[vim.tbl_map(function(t) return t.title .. ' ' .. table.concat(t.lines, ' ') end, require('perforated.ui.toast').history())]]
    ),
    '\n'
  )
  H.neq(said:find('1 updated · 1 not updated (writable, not opened)', 1, true), nil)
  H.eq(child.lua_get('_G.kept'), false) -- the records aren't held until the sync ends
end

T['m4']['file arguments: globs expand to every match; p4 wildcards in names are escaped'] = function()
  setup()
  H.eq(
    child.lua_get([[require('perforated.p4').escape('/w/i@2x#1%*.png')]]),
    '/w/i%402x%231%25%2A.png'
  )
  H.eq(
    child.lua_get([[require('perforated.p4').escape('//depot/i%402x.png')]]),
    '//depot/i%402x.png'
  )
  child.cmd('P4 edit ' .. root .. '/main/*.txt')
  H.eq(
    vim.wait(10000, function()
      local o = opened()
      return o['//depot/main/a.txt'] ~= nil and o['//depot/main/b.txt'] ~= nil
    end, 100),
    true
  )
  -- a file opened for add: move reports success (p4 answers with action "add")
  H.write(root .. '/main/n.txt', 'new\n')
  p4({ 'add', root .. '/main/n.txt' })
  child.cmd('edit ' .. root .. '/main/n.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua([[_G.r = nil]])
  child.lua(
    ([[require('perforated.ops').move(0, %q, function(ok) _G.r = ok end)]]):format(
      root .. '/main/m.txt'
    )
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), true)
  H.eq(opened()['//depot/main/m.txt'].action, 'add')
  H.eq(child.api.nvim_buf_get_name(0), root .. '/main/m.txt')
end

T['m4']['a file with p4 wildcards in its name: add, attach, check out, revert'] = function()
  setup()
  local path = root .. '/main/icon@2x.txt'
  H.write(path, 'px\n')
  child.cmd('edit ' .. vim.fn.fnameescape(path))
  wait([[(require('perforated.buffer').get() or {}).status == 'new']])
  child.lua(
    [[require('perforated.checkout').add(require('perforated').workspace(), { vim.api.nvim_buf_get_name(0) })]]
  )
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  p4({ 'submit', '-d', 'icon' })
  child.lua([[require('perforated.buffer').refresh(vim.api.nvim_get_current_buf())]])
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua(
    [[require('perforated.checkout').edit(require('perforated').workspace(), { vim.api.nvim_buf_get_name(0) })]]
  )
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  H.eq(opened()['//depot/main/icon%402x.txt'].action, 'edit')
  child.lua(
    [[require('perforated.checkout').revert(require('perforated').workspace(), { vim.api.nvim_buf_get_name(0) })]]
  )
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
end

T['m4']["describe: S unshelves another user's shelf (all, or one file) into a picked CL"] = function()
  setup()
  server:p4({ 'sync' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  local out = server:p4({ 'change', '-i' }, {
    client = 'bob_ws',
    user = 'bob',
    cwd = bob,
    stdin = 'Change: new\nDescription:\n\tbob shelf\n',
  }).stdout
  local cl = out:match('Change (%d+) created')
  server:p4(
    { 'edit', '-c', cl, bob .. '/main/a.txt', bob .. '/main/b.txt' },
    { client = 'bob_ws', user = 'bob', cwd = bob }
  )
  H.write(bob .. '/main/b.txt', 'bob b\n')
  server:p4({ 'shelve', '-c', cl }, { client = 'bob_ws', user = 'bob', cwd = bob })
  -- the target: the picker answers "default"
  child.lua([[require('perforated.checkout').pick_change = function(_, cb) cb('default') end]])
  -- the last line containing `text` (files are listed under Files, then under Shelved)
  local function goto_text(text)
    local row
    for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find(text, 1, true) then
        row = i
      end
    end
    assert(row, 'no line with ' .. text)
    child.api.nvim_win_set_cursor(0, { row, 0 })
  end
  child.cmd('P4 describe ' .. cl)
  wait([[vim.api.nvim_buf_get_name(0):find('describe', 1, true) ~= nil]])
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('Shelved (2)', 1, true) ~= nil]]
  )
  -- one shelved file
  goto_text('//depot/main/b.txt') -- the Shelved section is open
  child.type_keys('S')
  H.eq(
    vim.wait(10000, function()
      return opened()['//depot/main/b.txt'] ~= nil
    end, 100),
    true
  )
  H.eq(opened()['//depot/main/a.txt'], nil) -- only that one
  H.eq(vim.fn.readfile(root .. '/main/b.txt'), { 'bob b' })
  -- the whole shelf, from the header
  p4({ 'revert', root .. '/main/b.txt' })
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.type_keys('S')
  H.eq(
    vim.wait(10000, function()
      local o = opened()
      return o['//depot/main/a.txt'] ~= nil and o['//depot/main/b.txt'] ~= nil
    end, 100),
    true
  )
  H.eq(opened()['//depot/main/a.txt'].change, 'default')
end

T['m4']["delete changelist: another client's CL with opened files is refused, its shelf kept"] = function()
  setup({ change = { allow_force = true } })
  server:p4({ 'sync' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  local out = server:p4({ 'change', '-i' }, {
    client = 'bob_ws',
    user = 'bob',
    cwd = bob,
    stdin = 'Change: new\nDescription:\n\tbob work\n',
  }).stdout
  local cl = out:match('Change (%d+) created')
  server:p4(
    { 'edit', '-c', cl, bob .. '/main/b.txt' },
    { client = 'bob_ws', user = 'bob', cwd = bob }
  )
  server:p4({ 'shelve', '-c', cl }, { client = 'bob_ws', user = 'bob', cwd = bob })
  child.lua(
    ([[_G.r = nil
    require('perforated.ops').delete_change(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), false)
  H.neq(p4({ 'describe', '-S', '-s', cl }):find('//depot/main/b.txt', 1, true), nil)
end

T['m4']['integrate: preview, confirm, integrate into a branch, resolve'] = function()
  setup()
  -- branch main → rel, then a fix on main to cherry-pick
  p4({ 'integrate', '//depot/main/...', '//depot/rel/...' })
  p4({ 'submit', '-d', 'branch rel' })
  bob_submits('main/b.txt', 'b-fix\n', 'fix b')
  local fix = server:p4({ 'changes', '-m1', '//depot/main/b.txt' }).stdout:match('Change (%d+)')
  child.lua([[
    require('perforated.ui.prompt').input = function(_, cb) cb('//depot/rel/...') end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
  ]])
  H.stub_menu(child) -- resolve's result pop-up
  child.lua(
    ([[require('perforated.integrate').run(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait('_G.r == true')
  H.eq(opened()['//depot/rel/b.txt'].action, 'integrate')
  H.eq(p4({ '-ztag', 'fstat', '-Ru', '//depot/rel/b.txt' }), '') -- resolved (clean)
  H.eq(table.concat(vim.fn.readfile(root .. '/rel/b.txt'), '\n'), 'b-fix')
end

T['m4']['integrate: the target defaults to the client stream; relative paths line up'] = function()
  setup()
  -- Two "streams" as depot paths; the changed files sit a few levels below the root.
  for _, f in ipairs({ 's1/app/src/core/x.txt', 's1/app/src/util/y.txt', 's1/top.txt' }) do
    H.write(root .. '/' .. f, 'v1\n')
    p4({ 'add', root .. '/' .. f })
  end
  p4({ 'submit', '-d', 's1' })
  p4({ 'integrate', '//depot/s1/...', '//depot/s2/...' })
  p4({ 'submit', '-d', 'branch s2' })
  p4({ 'edit', root .. '/s1/app/src/core/x.txt', root .. '/s1/app/src/util/y.txt' })
  H.write(root .. '/s1/app/src/core/x.txt', 'fix\n')
  H.write(root .. '/s1/app/src/util/y.txt', 'fix\n')
  p4({ 'submit', '-d', 'fix in s1' })
  local fix = server:p4({ 'changes', '-m1', '//depot/s1/...' }).stdout:match('Change (%d+)')
  -- The workspace as a client of stream s2: its root holds s2's files.
  local spec =
    p4({ 'client', '-o' }):gsub('\nView:.*$', '\nView:\n\t//depot/s2/... //alice_ws/...\n')
  server:p4({ 'client', '-i' }, { stdin = spec })
  p4({ 'sync', '-q' })
  child.lua([[_G.defaults = {}
    require('perforated.ui.prompt').input = function(o, cb)
      table.insert(_G.defaults, o.default) cb(o.default) end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
    _G.ws = require('perforated').workspace()
    _G.ws.info.clientStream = '//depot/s2']])
  H.stub_menu(child) -- resolve's result pop-up
  child.lua(
    ([[require('perforated.integrate').run(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait('_G.r ~= nil')
  -- the files' common directory is //depot/s1/app/src; the target the stream root, and the
  -- files land at the same paths in s2
  H.eq(child.lua_get('_G.defaults'), { '//depot/s2/...' })
  H.eq(child.lua_get('_G.r'), true)
  local o = opened()
  H.eq(o['//depot/s2/app/src/core/x.txt'].action, 'integrate')
  H.eq(o['//depot/s2/app/src/util/y.txt'].action, 'integrate')
  H.eq(o['//depot/s2/top.txt'], nil)
  H.eq(table.concat(vim.fn.readfile(root .. '/app/src/core/x.txt'), '\n'), 'fix')

  -- No default: not a stream client, or the source is in the client's stream.
  local function default_for(stream, src)
    child.lua(([[_G.dt = nil
      local ws = _G.ws
      ws.info.clientStream, ws.integrate_target = %s, nil
      require('perforated.integrate').default_target(ws, %q, function(t) _G.dt = t end)
    ]]):format(stream and ('%q'):format(stream) or 'nil', src))
    wait('_G.dt ~= nil')
    return child.lua_get('_G.dt')
  end
  H.eq(default_for(nil, '//depot/s1/app'), '')
  H.eq(default_for('//depot/s2', '//depot/s2/app'), '')
  H.eq(default_for('//depot/s2', '//depot/s1'), '//depot/s2/...') -- the stream root itself
  -- a target as deep as the source: as it is; a shallower one: the source cut to its depth
  local function root_of(src, tgt)
    return child.lua_get(([[require('perforated.integrate').source_root(%q, %q)]]):format(src, tgt))
  end
  H.eq(root_of('//depot/s1/app/src', '//depot/s2/app/src'), '//depot/s1/app/src')
  H.eq(root_of('//depot/s1/app/src', '//depot/s2'), '//depot/s1')
  H.eq(root_of('//depot/s1', '//depot/s2/app'), '//depot/s1')
  -- where the files are, from `where` rows: an excluded row skipped; a filtered view's row
  -- (src/...) less its tail; nothing mapped: nil (the stream's name is offered)
  local function mapped(rows)
    return child.lua_get(
      ([[require('perforated.integrate').mapped_root(vim.json.decode(%q), 'c')]]):format(
        vim.json.encode(rows)
      )
    )
  end
  H.eq(
    mapped({
      { depotFile = '//s/b2/src/x/...', clientFile = '//c/src/x/...', unmap = '' },
      { depotFile = '//s/b2/src/...', clientFile = '//c/src/...' },
    }),
    '//s/b2'
  )
  H.eq(mapped({ { depotFile = '//s/b2/...', clientFile = '//c/...' } }), '//s/b2')
  H.eq(mapped({}), vim.NIL)
  -- the last answer wins over the stream
  child.lua(
    [[_G.dt = nil; _G.ws.integrate_target = '//depot/rel/...'
    require('perforated.integrate').default_target(_G.ws, '//depot/s1/app', function(t) _G.dt = t end)]]
  )
  H.eq(child.lua_get('_G.dt'), '//depot/rel/...')
end

T['m4']['integrate: between streams, in a stream client (-F)'] = function()
  setup()
  -- //sd/main with two development children; a fix on dev goes to its sibling dev2.
  server:p4(
    { 'depot', '-i' },
    { stdin = 'Depot: sd\nType: stream\nStreamDepth: //sd/1\nMap: sd/...\n' }
  )
  local function stream(name, typ, parent)
    local o = { 'stream', '-o', '-t', typ }
    if parent then
      vim.list_extend(o, { '-P', parent })
    end
    server:p4({ 'stream', '-i' }, { stdin = server:p4(vim.list_extend(o, { name })).stdout })
  end
  local function stream_client(name, dir, s)
    vim.fn.mkdir(dir, 'p')
    local spec = server:p4({ 'client', '-o', '-S', s, name }).stdout
    server:p4({ 'client', '-i' }, { stdin = (spec:gsub('\nRoot:[^\n]*', '\nRoot:\t' .. dir)) })
  end
  stream('//sd/main', 'mainline')
  local main = server.dir .. '/smain'
  stream_client('main_ws', main, '//sd/main')
  server:submit_files('main_ws', main, { ['app/src/x.txt'] = 'v1\n' }, 'init')
  stream('//sd/dev', 'development', '//sd/main')
  stream('//sd/dev2', 'development', '//sd/main')
  server:p4({ 'populate', '-S', '//sd/dev', '-r', '-d', 'br' }, { client = 'main_ws' })
  server:p4({ 'populate', '-S', '//sd/dev2', '-r', '-d', 'br' }, { client = 'main_ws' })
  local dev = server.dir .. '/sdev'
  stream_client('dev_ws', dev, '//sd/dev')
  server:p4({ 'sync', '-q' }, { client = 'dev_ws', cwd = dev })
  server:p4({ 'edit', dev .. '/app/src/x.txt' }, { client = 'dev_ws', cwd = dev })
  H.write(dev .. '/app/src/x.txt', 'fix\n')
  server:p4({ 'submit', '-d', 'fix on dev' }, { client = 'dev_ws', cwd = dev })
  local fix = server:p4({ 'changes', '-m1', '//sd/dev/...' }).stdout:match('Change (%d+)')
  -- Neovim in a dev2 workspace
  local dev2 = server.dir .. '/sdev2'
  stream_client('dev2_ws', dev2, '//sd/dev2')
  server:p4({ 'sync', '-q' }, { client = 'dev2_ws', cwd = dev2 })
  server:p4config(dev2, 'dev2_ws')
  child.cmd('edit ' .. dev2 .. '/app/src/x.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua([[
    require('perforated.ui.prompt').input = function(o, cb) cb(o.default) end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
  ]])
  H.stub_menu(child) -- resolve's result pop-up
  H.record_busy(child)
  child.lua(
    ([[require('perforated.integrate').run(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), true)
  -- a busy pop-up while p4 integrates (resolve's own follow)
  H.eq(child.lua_get('_G.busy[1]'), { msg = ('Merging CL %s…'):format(fix), open = false })
  local o = server:p4({ '-ztag', 'opened' }, { client = 'dev2_ws', cwd = dev2 }).stdout
  H.neq(o:find('depotFile //sd/dev2/app/src/x.txt', 1, true), nil)
  H.eq(table.concat(vim.fn.readfile(dev2 .. '/app/src/x.txt'), '\n'), 'fix')
end

T['m4']['integrate: into a virtual stream: the target is where its files are'] = function()
  setup()
  -- //sd/main → //sd/dev (development) → //sd/v1 → //sd/v2 (virtual, two levels): a v2
  -- workspace's files are dev's, under //sd/dev, not //sd/v2.
  server:p4(
    { 'depot', '-i' },
    { stdin = 'Depot: sd\nType: stream\nStreamDepth: //sd/1\nMap: sd/...\n' }
  )
  local function stream(name, typ, parent)
    local o = { 'stream', '-o', '-t', typ }
    if parent then
      vim.list_extend(o, { '-P', parent })
    end
    server:p4({ 'stream', '-i' }, { stdin = server:p4(vim.list_extend(o, { name })).stdout })
  end
  local function stream_client(name, dir, s)
    vim.fn.mkdir(dir, 'p')
    local spec = server:p4({ 'client', '-o', '-S', s, name }).stdout
    server:p4({ 'client', '-i' }, { stdin = (spec:gsub('\nRoot:[^\n]*', '\nRoot:\t' .. dir)) })
  end
  stream('//sd/main', 'mainline')
  local main = server.dir .. '/smain'
  stream_client('main_ws', main, '//sd/main')
  server:submit_files('main_ws', main, { ['app/src/x.txt'] = 'v1\n' }, 'init')
  stream('//sd/dev', 'development', '//sd/main')
  server:p4({ 'populate', '-S', '//sd/dev', '-r', '-d', 'br' }, { client = 'main_ws' })
  stream('//sd/v1', 'virtual', '//sd/dev')
  stream('//sd/v2', 'virtual', '//sd/v1')
  server:p4({ 'edit', main .. '/app/src/x.txt' }, { client = 'main_ws', cwd = main })
  H.write(main .. '/app/src/x.txt', 'fix\n')
  server:p4({ 'submit', '-d', 'fix on main' }, { client = 'main_ws', cwd = main })
  local fix = server:p4({ 'changes', '-m1', '//sd/main/...' }).stdout:match('Change (%d+)')
  -- Neovim in a v2 workspace
  local v2 = server.dir .. '/sv2'
  stream_client('v2_ws', v2, '//sd/v2')
  server:p4({ 'sync', '-q' }, { client = 'v2_ws', cwd = v2 })
  server:p4config(v2, 'v2_ws')
  child.cmd('edit ' .. v2 .. '/app/src/x.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua([[_G.defaults = {}
    require('perforated.ui.prompt').input = function(o, cb)
      table.insert(_G.defaults, o.default) cb(o.default) end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
  ]])
  H.stub_menu(child) -- resolve's result pop-up
  child.lua(
    ([[require('perforated.integrate').run(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.defaults'), { '//sd/dev/...' })
  H.eq(child.lua_get('_G.r'), true)
  local o = server:p4({ '-ztag', 'opened' }, { client = 'v2_ws', cwd = v2 }).stdout
  H.neq(o:find('depotFile //sd/dev/app/src/x.txt', 1, true), nil)
  H.eq(table.concat(vim.fn.readfile(v2 .. '/app/src/x.txt'), '\n'), 'fix')
end

T['m4']['integrate: three changelists one after another, between virtual streams'] = function()
  setup()
  -- //sd/main → //sd/dev; virtual //sd/vmain (of main) and //sd/vdev (of dev). C1..C3 are
  -- submitted in vmain (their files are main's) and integrated into a vdev workspace one after
  -- another, into one pending changelist, then submitted: as if merged in that order.
  server:p4(
    { 'depot', '-i' },
    { stdin = 'Depot: sd\nType: stream\nStreamDepth: //sd/1\nMap: sd/...\n' }
  )
  local function stream(name, typ, parent)
    local o = { 'stream', '-o', '-t', typ }
    if parent then
      vim.list_extend(o, { '-P', parent })
    end
    server:p4({ 'stream', '-i' }, { stdin = server:p4(vim.list_extend(o, { name })).stdout })
  end
  local function stream_client(name, dir, st)
    vim.fn.mkdir(dir, 'p')
    local spec = server:p4({ 'client', '-o', '-S', st, name }).stdout
    server:p4({ 'client', '-i' }, { stdin = (spec:gsub('\nRoot:[^\n]*', '\nRoot:\t' .. dir)) })
  end
  local function lines(f)
    local out = {}
    for i = 1, 10 do
      out[i] = ('%s line %d'):format(f, i)
    end
    return out
  end
  stream('//sd/main', 'mainline')
  local main = server.dir .. '/smain'
  stream_client('main_ws', main, '//sd/main')
  local init = {}
  for i = 1, 6 do
    init['src/f' .. i .. '.txt'] = table.concat(lines('f' .. i), '\n') .. '\n'
  end
  server:submit_files('main_ws', main, init, 'init')
  stream('//sd/dev', 'development', '//sd/main')
  server:p4({ 'populate', '-S', '//sd/dev', '-r', '-d', 'br' }, { client = 'main_ws' })
  stream('//sd/vmain', 'virtual', '//sd/main')
  stream('//sd/vdev', 'virtual', '//sd/dev')
  -- dev's own work: line 10 of f1 and f5
  local dev = server.dir .. '/sdev'
  stream_client('dev_ws', dev, '//sd/dev')
  local function on(client, dir)
    return { client = client, cwd = dir }
  end
  server:p4({ 'sync', '-q' }, on('dev_ws', dev))
  local function change(client, dir, files, line, text, desc)
    for _, f in ipairs(files) do
      local path = dir .. '/src/' .. f .. '.txt'
      server:p4({ 'edit', path }, on(client, dir))
      local l = vim.fn.readfile(path)
      l[line] = text
      vim.fn.writefile(l, path)
    end
    if desc then
      server:p4({ 'submit', '-d', desc }, on(client, dir))
      return server:p4({ 'changes', '-m1', '-c', client }).stdout:match('Change (%d+)')
    end
  end
  change('dev_ws', dev, { 'f1', 'f5' }, 10, 'dev10', 'dev work')
  local vm = server.dir .. '/svmain'
  stream_client('vmain_ws', vm, '//sd/vmain')
  server:p4({ 'sync', '-q' }, on('vmain_ws', vm))
  local c1 = change('vmain_ws', vm, { 'f1', 'f2', 'f3', 'f4' }, 1, 'C1', 'C1')
  local c2 = change('vmain_ws', vm, { 'f1', 'f2', 'f5' }, 2, 'C2', 'C2')
  change('vmain_ws', vm, { 'f1', 'f2', 'f5', 'f6' }, 3, 'C3')
  vim.fn.writefile(lines('f7'), vm .. '/src/f7.txt')
  server:p4({ 'add', vm .. '/src/f7.txt' }, on('vmain_ws', vm))
  server:p4({ 'submit', '-d', 'C3' }, on('vmain_ws', vm))
  local c3 = server:p4({ 'changes', '-m1', '-c', 'vmain_ws' }).stdout:match('Change (%d+)')
  -- Neovim in a vdev workspace
  local vd = server.dir .. '/svdev'
  stream_client('vdev_ws', vd, '//sd/vdev')
  server:p4({ 'sync', '-q' }, on('vdev_ws', vd))
  server:p4config(vd, 'vdev_ws')
  child.cmd('edit ' .. vd .. '/src/f1.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.lua([[_G.asked, _G.ws = {}, require('perforated').workspace()
    require('perforated.ui.prompt').input = function(o, cb) cb(o.default) end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
    require('perforated.ui.prompt').confirm = function(msg)
      table.insert(_G.asked, (msg:match('^[^\n]*'))) return 1 end]])
  H.stub_menu(child) -- resolve's result pop-ups
  for _, c in ipairs({ c1, c2, c3 }) do
    child.lua(
      ([[_G.r = nil; require('perforated.integrate').run(_G.ws, %q, function(ok) _G.r = ok end)]]):format(
        c
      )
    )
    wait('_G.r ~= nil')
    H.eq(child.lua_get('_G.r'), true)
  end
  H.eq(child.lua_get('_G.asked'), {
    ('Integrate CL %s (4 file(s)) from //sd/main/... into //sd/dev/...?'):format(c1),
    ('Integrate CL %s (3 file(s)) from //sd/main/... into //sd/dev/...?'):format(c2),
    ('Integrate CL %s (5 file(s)) from //sd/main/... into //sd/dev/...?'):format(c3),
  })
  H.eq(server:p4({ '-ztag', 'fstat', '-Ru', '//sd/dev/...' }, on('vdev_ws', vd)).stdout, '')
  server:p4({ 'submit', '-d', 'C1 C2 C3' }, on('vdev_ws', vd))
  local function expect(f, set)
    local want = lines(f)
    for line, text in pairs(set) do
      want[line] = text
    end
    local got = server:p4({ 'print', '-q', '//sd/dev/src/' .. f .. '.txt' }).stdout
    H.eq({ f, vim.split(vim.trim(got), '\n') }, { f, want })
  end
  expect('f1', { 'C1', 'C2', 'C3', [10] = 'dev10' })
  expect('f2', { 'C1', 'C2', 'C3' })
  expect('f3', { 'C1' })
  expect('f4', { 'C1' })
  expect('f5', { [2] = 'C2', [3] = 'C3', [10] = 'dev10' })
  expect('f6', { [3] = 'C3' })
  expect('f7', {}) -- added in C3: branched
end

T['m4']['integrate: once every file is resolved, the preview list closes'] = function()
  setup()
  -- c.txt and d.txt merge cleanly; a.txt and b.txt conflict and go to the merge tool
  H.write(root .. '/main/c.txt', 'c1\n')
  H.write(root .. '/main/d.txt', 'd1\n')
  p4({ 'add', root .. '/main/c.txt', root .. '/main/d.txt' })
  p4({ 'submit', '-d', 'c and d' })
  p4({ 'integrate', '//depot/main/...', '//depot/rel/...' })
  p4({ 'submit', '-d', 'branch rel' })
  p4({ 'edit', root .. '/rel/a.txt', root .. '/rel/b.txt' })
  H.write(root .. '/rel/a.txt', 'rel1\nl2\nl3\nl4\nl5\n')
  H.write(root .. '/rel/b.txt', 'rel-b\n')
  p4({ 'submit', '-d', 'rel work' })
  local bp4 = function(args)
    server:p4(args, { client = 'bob_ws', user = 'bob', cwd = bob })
  end
  bp4({ 'sync' })
  bp4({ 'edit', bob .. '/main/...' })
  H.write(bob .. '/main/a.txt', 'main1\nl2\nl3\nl4\nl5\n')
  H.write(bob .. '/main/b.txt', 'main-b\n')
  H.write(bob .. '/main/c.txt', 'c2\n')
  H.write(bob .. '/main/d.txt', 'd2\n')
  bp4({ 'submit', '-d', 'fix all four' })
  local fix = server:p4({ 'changes', '-m1', '//depot/main/...' }).stdout:match('Change (%d+)')
  local result = server.dir .. '/result.txt'
  H.write(result, 'merged\n')
  child.lua(([[
    require('perforated.ui.prompt').input = function(_, cb) cb('//depot/rel/...') end
    vim.ui.select = function(items, _, cb) cb(items[1]) end
    require('perforated.config').set({ merge = { tool = 'FAKE_MERGE_RESULT=%s %s' } })
  ]]):format(result, H.root .. '/tests/bin/fake-merge'))
  H.stub_menu(child)
  child.lua(
    ([[_G.r = nil; require('perforated.integrate').run(require('perforated.core.workspace').list()[1], %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), true)
  H.eq(child.lua_get('_G.menus[#_G.menus].header'), {
    '2 file(s) merged automatically:',
    '  rel/c.txt',
    '  rel/d.txt',
    '2 file(s) merged with your merge tool:',
    '  rel/a.txt',
    '  rel/b.txt',
  })
  H.eq(p4({ '-ztag', 'fstat', '-Ru', root .. '/rel/...' }), '')
  -- the window is closed; the preview stays in the history, marked done
  H.eq(child.lua_get([[vim.fn.getqflist({ winid = 0 }).winid]]), 0)
  H.eq(
    child.lua_get([[vim.fn.getqflist({ title = 1 }).title]]),
    ('P4 integrate CL %s preview · integrated'):format(fix)
  )
  H.eq(child.lua_get('#vim.fn.getqflist()'), 4)
end

T['m4']['integrate: a conflict merged with the tool goes into the read-only file; submits'] = function()
  setup()
  p4({ 'integrate', '//depot/main/...', '//depot/rel/...' })
  p4({ 'submit', '-d', 'branch rel' })
  -- rel changes line 1 of both files; so does main: conflicts
  p4({ 'edit', root .. '/rel/a.txt', root .. '/rel/b.txt' })
  H.write(root .. '/rel/a.txt', 'rel1\nl2\nl3\nl4\nl5\n')
  H.write(root .. '/rel/b.txt', 'rel-b\n')
  p4({ 'submit', '-d', 'rel work' })
  bob_submits('main/a.txt', 'main1\nl2\nl3\nl4\nl5\n', 'fix a')
  local fix_a = server:p4({ 'changes', '-m1', '//depot/main/a.txt' }).stdout:match('Change (%d+)')
  bob_submits('main/b.txt', 'main-b\n', 'fix b')
  local fix_b = server:p4({ 'changes', '-m1', '//depot/main/b.txt' }).stdout:match('Change (%d+)')
  local result, log = server.dir .. '/result.txt', server.dir .. '/merge.log'
  -- p4merge (the fake, by that name): pane titles first
  local p4merge = server.dir .. '/bin/p4merge'
  vim.fn.mkdir(server.dir .. '/bin', 'p')
  vim.uv.fs_symlink(H.root .. '/tests/bin/fake-merge', p4merge)
  child.lua(([[
    require('perforated.ui.prompt').input = function(_, cb) cb('//depot/rel/...') end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
    require('perforated.config').set({ merge = { tool = 'FAKE_MERGE_RESULT=%s FAKE_MERGE_LOG=%s %s' } })
  ]]):format(result, log, p4merge))
  H.stub_menu(child) -- resolve's result pop-up
  local function integrate(change, file)
    child.lua(
      ([[_G.r = nil; require('perforated.integrate').run(require('perforated.core.workspace').list()[1], %q, function(ok) _G.r = ok end)]]):format(
        change
      )
    )
    wait('_G.r ~= nil')
    H.eq(child.lua_get('_G.r'), true)
    H.eq(
      child.lua_get('_G.menus[#_G.menus].header'),
      { '1 file(s) merged with your merge tool:', '  ' .. file }
    )
  end
  -- not loaded in Neovim: p4 left the integrated file read-only
  H.write(result, 'merged-a\nl2\nl3\nl4\nl5\n')
  integrate(fix_a, 'rel/a.txt')
  H.eq(vim.fn.readfile(root .. '/rel/a.txt')[1], 'merged-a')
  -- titles: which side is the source, which the target, at which revisions
  local args = vim.fn.readfile(log)
  H.eq(vim.list_slice(args, 1, 8), {
    '-nb',
    'base: //depot/main/a.txt#1',
    '-nl',
    'theirs (source): //depot/main/a.txt#2',
    '-nr',
    'yours (target): //depot/rel/a.txt#2 (workspace)',
    '-nm',
    'merged → //depot/rel/a.txt',
  })
  H.eq(args[9]:match('/base #1/depot/main/a%.txt$') ~= nil, true)
  H.eq(args[10]:match('/theirs #2/depot/main/a%.txt$') ~= nil, true)
  H.eq(args[11], root .. '/rel/a.txt')
  H.eq(args[12]:match('/merged/a%.txt$') ~= nil, true)
  -- the program of a tool setting: after assignments and `env`
  H.eq(
    child.lua_get([[vim.tbl_map(require('perforated.tools').exe,
      { 'env LANG=C p4merge -C utf8', 'X=1 /opt/P4Merge.exe', 'meld', '' })]]),
    { 'p4merge', 'p4merge', 'meld', '' }
  )
  -- loaded in a buffer
  child.cmd('edit ' .. root .. '/rel/b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  H.write(result, 'merged-b\n')
  integrate(fix_b, 'rel/b.txt')
  local buf = child.fn.bufnr(root .. '/rel/b.txt')
  H.eq(child.api.nvim_buf_get_lines(buf, 0, -1, false), { 'merged-b' })
  H.eq(child.api.nvim_get_option_value('modified', { buf = buf }), false)
  H.eq(vim.fn.readfile(root .. '/rel/b.txt'), { 'merged-b' })
  -- accepted as an edited merge: submit takes the tool's result (not "tampered with")
  H.eq(p4({ '-ztag', 'fstat', '-Ru', root .. '/rel/...' }), '')
  p4({ 'submit', '-d', 'integrate fixes' })
  H.eq(p4({ 'print', '-q', '//depot/rel/a.txt' }), 'merged-a\nl2\nl3\nl4\nl5\n')
  H.eq(p4({ 'print', '-q', '//depot/rel/b.txt' }), 'merged-b\n')
  H.neq(
    p4({ 'filelog', '-m1', '//depot/rel/a.txt' }):find('edit from //depot/main/a.txt', 1, true),
    nil
  )
end

-- rel branched from main; Bob submits rel/a.txt#2 (line 3), so Alice's rel/a.txt (#1) is behind
-- head; then a fix of line 1 on main. Confirmations record their question and choices, and
-- answer from `_G.answers` (1 when none is left).
local function stale_setup()
  setup()
  p4({ 'integrate', '//depot/main/...', '//depot/rel/...' })
  p4({ 'submit', '-d', 'branch rel' })
  bob_submits('rel/a.txt', 'l1\nl2\nbob3\nl4\nl5\n', 'rel work')
  bob_submits('main/a.txt', 'fix1\nl2\nl3\nl4\nl5\n', 'fix a')
  local fix = server:p4({ 'changes', '-m1', '//depot/main/a.txt' }).stdout:match('Change (%d+)')
  child.lua([[
    _G.asked, _G.answers = {}, {}
    require('perforated.ui.prompt').input = function(_, cb) cb('//depot/rel/...') end
    vim.ui.select = function(items, _, cb) cb(items[1]) end -- default changelist
    require('perforated.ui.prompt').confirm = function(msg, choices)
      table.insert(_G.asked, { msg = msg, choices = choices })
      return table.remove(_G.answers, 1) or 1
    end
  ]])
  H.stub_menu(child) -- resolve's result pop-up
  return fix
end

local function integrate_cl(change)
  child.lua(
    ([[_G.r = nil; require('perforated.integrate').run(require('perforated.core.workspace').list()[1], %q, function(ok) _G.r = ok end)]]):format(
      change
    )
  )
  wait('_G.r ~= nil')
  return child.lua_get('_G.r'), child.lua_get('_G.asked')
end

T['m4']['integrate: a target file behind head and not checked out: p4 brings it up to date'] = function()
  local fix = stale_setup()
  local ok, asked = integrate_cl(fix)
  H.eq(ok, true)
  H.eq(#asked, 1)
  H.eq(asked[1].choices, '&Integrate\n&Cancel')
  H.neq(asked[1].msg:find('rel/a.txt  you have #1, head #2', 1, true), nil)
  H.neq(
    asked[1].msg:find('p4 brings the files not checked out to the latest revision', 1, true),
    nil
  )
  -- merged on top of Bob's revision
  H.eq(vim.fn.readfile(root .. '/rel/a.txt'), { 'fix1', 'l2', 'bob3', 'l4', 'l5' })
end

T['m4']['integrate: a checked-out target behind head: sync it first, resolve, confirm again'] = function()
  local fix = stale_setup()
  p4({ 'edit', root .. '/rel/a.txt' })
  H.write(root .. '/rel/a.txt', 'l1\nl2\nl3\nl4\nmine5\n')
  child.lua([[_G.answers = { 1, 1 }]]) -- sync the stale file; then integrate
  local ok, asked = integrate_cl(fix)
  H.eq(ok, true)
  H.eq(#asked, 2)
  H.neq(asked[1].msg:find('rel/a.txt  you have #1, head #2 (checked out)', 1, true), nil)
  H.eq(
    asked[1].choices,
    '&Sync the 1 stale file(s), then integrate\nSync the &whole workspace, then integrate\n&Integrate without syncing\n&Cancel'
  )
  H.eq(asked[2].choices, '&Integrate\n&Cancel') -- after the sync: nothing stale any more
  -- your edit, Bob's revision, then main's fix; opened at the head revision
  H.eq(vim.fn.readfile(root .. '/rel/a.txt'), { 'fix1', 'l2', 'bob3', 'l4', 'mine5' })
  local f = p4({ '-ztag', 'fstat', '-T', 'haveRev,headRev,action', root .. '/rel/a.txt' })
  H.neq(f:find('haveRev 2', 1, true), nil)
  H.eq(p4({ '-ztag', 'fstat', '-Ru', root .. '/rel/...' }), '')
  p4({ 'submit', '-d', 'integrate fix' }) -- not out of date
  H.eq(p4({ 'print', '-q', '//depot/rel/a.txt' }), 'fix1\nl2\nbob3\nl4\nmine5\n')
end

T['m4']['integrate: a conflict left after the sync stops the integrate'] = function()
  local fix = stale_setup()
  p4({ 'edit', root .. '/rel/a.txt' })
  H.write(root .. '/rel/a.txt', 'l1\nl2\nmine3\nl4\nl5\n') -- conflicts with Bob's line 3
  child.lua(([[
    require('perforated.config').set({ merge = { tool = 'FAKE_MERGE_EXIT=1 %s' } })
    _G.answers = { 2 } -- sync the whole workspace first
  ]]):format(H.root .. '/tests/bin/fake-merge'))
  local ok, asked = integrate_cl(fix)
  H.eq(ok, false)
  H.eq(#asked, 1) -- stopped before the integrate's confirmation
  H.neq(
    H.messages(child)
      :find('integrate stopped: 1 file(s) still need resolving after the sync', 1, true),
    nil
  )
  local f = p4({ '-ztag', 'fstat', '-T', 'action,unresolved', root .. '/rel/a.txt' })
  H.neq(f:find('action edit', 1, true), nil) -- not opened for integrate
  H.neq(f:find('unresolved', 1, true), nil)
end

T['m4']['integrate: into a new changelist with the original description, edited'] = function()
  setup()
  p4({ 'integrate', '//depot/main/...', '//depot/rel/...' })
  p4({ 'submit', '-d', 'branch rel' })
  bob_submits('main/b.txt', 'b-fix\n', 'Fix the b parser\n\nDetails here.')
  local fix = server:p4({ 'changes', '-m1', '//depot/main/b.txt' }).stdout:match('Change (%d+)')
  child.lua([[
    require('perforated.ui.prompt').input = function(_, cb) cb('//depot/rel/...') end
    vim.ui.select = function(items, o, cb)
      _G.labels = vim.tbl_map(o.format_item, items)
      _G.picker_title = o.prompt
      cb(items[#items]) -- the last: a new changelist with the description
    end
  ]])
  child.lua([[require('perforated.config').set({ picker = 'select' })]])
  H.stub_menu(child) -- resolve's result pop-up
  child.lua(
    ([[require('perforated.integrate').run(require('perforated').workspace(), %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait([[vim.bo.filetype == 'perforated-description']])
  local labels = child.lua_get('_G.labels')
  H.eq(labels[#labels], ("+ new changelist with CL %s's description…"):format(fix))
  H.eq(labels[#labels - 1], '+ new changelist…')
  -- pre-filled, in normal mode, to edit before saving
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'Fix the b parser', '', 'Details here.' })
  H.eq(child.api.nvim_get_mode().mode, 'n')
  child.type_keys('A', ' (from main)', '<C-s>')
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), true)
  local cl = opened()['//depot/rel/b.txt'].change
  H.neq(cl, 'default')
  H.neq(p4({ 'describe', '-s', cl }):find('Fix the b parser (from main)', 1, true), nil)

  -- Cancelled at the preview: the changelist made for it is deleted again.
  p4({ 'revert', '//...' })
  p4({ 'change', '-d', cl })
  local function pending()
    return server:p4({ 'changes', '-s', 'pending' }).stdout
  end
  H.eq(pending(), '')
  child.lua([[_G.r = nil
    require('perforated.ui.prompt').confirm = function() return 2 end]])
  child.lua(
    ([[require('perforated.integrate').run(require('perforated.core.workspace').list()[1], %q, function(ok) _G.r = ok end)]]):format(
      fix
    )
  )
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('<C-s>')
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), false)
  H.eq(pending(), '')
end

-- Fake p4: a slow sync streams output; :P4 jobs shows it and :P4 cancel stops it.
T['sync monitoring'] = function()
  local r = H.tmp()
  H.write(r .. '/.p4config', 'P4CLIENT=ws1\n')
  H.write(r .. '/a.c', 'x')
  child = H.child({
    fake = {
      rules = {
        {
          match = '^info',
          records = { { clientName = 'ws1', clientRoot = r, userName = 'alice' } },
        },
        { match = '^set', stdout = 'P4CLIENT=ws1\n' },
        {
          match = '^sync',
          hang_after = true,
          records = {
            { depotFile = '//depot/a.c', clientFile = r .. '/a.c', action = 'updated', rev = '2' },
            { depotFile = '//depot/b.c', clientFile = r .. '/b.c', action = 'added', rev = '1' },
          },
        },
        { match = '.', records = {} },
      },
    },
    env = { P4CONFIG = '.p4config' },
    config = { p4 = H.fake_p4, poll = { interval = 0 }, startup_check = false },
  })
  child.cmd('edit ' .. r .. '/a.c')
  H.wait(child, [[(require('perforated.core.workspace').list()[1] or {}).settings ~= nil]], 10000)
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  child.lua(
    [[require('perforated.ops').sync(require('perforated').workspace(), {}, function(ok) _G.r = ok end)]]
  )
  wait([[(require('perforated.jobs').list()[1] or {}).count == 2]])
  H.eq(child.lua_get([[require('perforated.jobs').list()[1].last]]), '//depot/b.c')
  child.cmd('P4 jobs')
  wait([[vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:find('2 file', 1, true) ~= nil]])
  child.type_keys('x') -- stop the job under the cursor
  wait('_G.r == false', 8000)
  H.eq(child.lua_get([[#require('perforated.jobs').list()]]), 0)
  child.stop()
end

return T
