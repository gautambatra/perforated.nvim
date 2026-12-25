-- M3: describe, history, annotate, blame line, lookup, Swarm links (real p4d).
local H = require('tests.helpers')
local P = require('tests.helpers.p4d')
local T = MiniTest.new_set()

local child, server, root

-- History of a.txt:
--   CL 1  add   a1 / a2 / a3 (+ b.txt)
--   CL 2  edit  line 2 → B2          (bob)
--   CL 3  edit  line 3 → C3
--   CL 4  pending: b.txt opened and shelved; a.txt opened in the default CL, line 1 → local
local function setup()
  server = P.new()
  root = server.dir .. '/ws'
  server:client('alice_ws', root)
  server:submit_files(
    'alice_ws',
    root,
    { ['a.txt'] = 'a1\na2\na3\n', ['b.txt'] = 'b1\n' },
    'initial import\nwith detail'
  )
  local bob = server.dir .. '/bob'
  server:client('bob_ws', bob, 'bob')
  server:p4({ 'sync' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  server:p4({ 'edit', bob .. '/a.txt' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  H.write(bob .. '/a.txt', 'a1\nB2\na3\n')
  server:p4({ 'submit', '-d', 'bob fixes line 2' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  server:p4({ 'sync' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/a.txt', 'a1\nB2\nC3\n')
  server:p4({ 'submit', '-d', 'alice changes line 3' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = 'Change: new\nDescription:\n\tshelf work\n',
  })
  server:p4({ 'edit', '-c', '4', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/b.txt', 'b2\n')
  server:p4({ 'shelve', '-c', '4' }, { client = 'alice_ws', cwd = root })
  server:p4config(root, 'alice_ws')
  child = H.child({
    env = { P4CONFIG = '.p4config' },
    config = {
      p4 = P.p4,
      poll = { interval = 0 },
      startup_check = false,
      checkout = { prompt = false },
    },
  })
  child.o.lines, child.o.columns = 40, 160
  child.cmd('edit ' .. root .. '/a.txt')
  H.wait(child, [[(require('perforated.buffer').get() or {}).status == 'clean']], 15000)
end

local function wait(expr, ms)
  vim.uv.sleep(50)
  if child.is_blocked() then
    error('child blocked: ' .. vim.inspect(vim.rpcrequest(child.job.channel, 'nvim_get_mode')))
  end
  H.eq(H.wait(child, expr, ms or 15000), true)
end

local function text()
  return table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
end

local function wait_text(s)
  wait(
    ([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find(%q, 1, true) ~= nil]]):format(
      s
    )
  )
end

local function goto_line(s)
  for i, l in ipairs(child.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if l:find(s, 1, true) then
      child.api.nvim_win_set_cursor(0, { i, 0 })
      return i
    end
  end
  error('line not found: ' .. s .. '\n' .. text())
end

-- The diff tab is open: two windows in diff mode. (Not "two windows in the tab": a view's
-- footer float counts too, so that is true before the diff opens.)
local DIFF_OPEN =
  [[#vim.tbl_filter(function(w) return vim.wo[w].diff end, vim.api.nvim_tabpage_list_wins(0)) == 2]]

--- The names in the tab's windows (not the floats: a "Loading …" note while a revision loads).
local WIN_NAMES =
  [[(function() local t = vim.tbl_map(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) end, vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == '' end, vim.api.nvim_tabpage_list_wins(0))); table.sort(t); return t end)()]]

--- p4 commands run since the log was cleared, as "cmd arg…" strings (global options dropped).
local function p4_calls(pattern)
  return child.lua_get(([[(function()
    local out = {}
    for _, e in ipairs(require('perforated.core.log').entries()) do
      local s = table.concat(e.argv, ' ')
      if s:find(%q) then out[#out + 1] = s end
    end
    return out
  end)()]]):format(pattern))
end

T['m3'] = MiniTest.new_set({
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

T['m3']['describe a submitted CL: header, description, inline diff, d'] = function()
  child.cmd('P4 describe 3')
  wait_text('CL 3')
  wait_text('//depot/a.txt')
  local t = text()
  H.neq(t:find('submitted', 1, true), nil)
  H.neq(t:find('alice@alice_ws', 1, true), nil)
  H.neq(t:find('alice changes line 3', 1, true), nil)
  goto_line('//depot/a.txt')
  child.type_keys('<Tab>')
  wait_text('+C3')
  t = text()
  H.neq(t:find('-a3', 1, true), nil)
  H.neq(t:find('@@', 1, true), nil)
  child.type_keys('d')
  wait(DIFF_OPEN)
  H.eq(child.lua_get(WIN_NAMES), { 'perforated:////depot/a.txt#2', 'perforated:////depot/a.txt#3' })
end

T['m3']['describe a pending CL: workspace diff and shelved files (vs base, vs head)'] = function()
  child.cmd('P4 describe 4')
  wait_text('Shelved (1)')
  local t = text()
  H.neq(t:find('shelf work', 1, true), nil)
  H.neq(t:find('Files (1)', 1, true), nil)
  goto_line('Files (1)')
  child.type_keys('j', '<Tab>') -- the opened b.txt: base vs workspace file
  wait_text('+b2')
  local row = goto_line('Shelved (1)') + 1
  child.api.nvim_win_set_cursor(0, { row, 0 })
  child.type_keys('d')
  wait(DIFF_OPEN)
  H.eq(
    child.lua_get(WIN_NAMES),
    { 'perforated:////depot/b.txt#1', 'perforated:////depot/b.txt@=4' }
  )
  child.cmd('tabclose')
  wait([[vim.bo.filetype == 'perforated']])
  child.api.nvim_win_set_cursor(0, { row, 0 })
  child.type_keys('gH') -- gh is the file's history, as in the client view
  wait(DIFF_OPEN)
  H.eq(
    child.lua_get(WIN_NAMES),
    { 'perforated:////depot/b.txt#head', 'perforated:////depot/b.txt@=4' }
  )
end

T['m3']['<CR> as in the client view: history … more loads; describe: header menu, diff line opens, ? lists it once'] = function()
  child.lua([[require('perforated.ui.float').menu = function(o)
    _G.menu = vim.tbl_map(function(i) return i.label end, vim.tbl_filter(function(i) return not i.separator end, o.items))
  end]])
  child.lua([[require('perforated.config').set({ history = { limit = 2 } })]])
  child.cmd('P4 filelog')
  wait_text('more (gn)')
  goto_line('more (gn)')
  child.type_keys('<CR>')
  wait_text('initial import')
  H.eq(child.lua_get('_G.menu'), vim.NIL) -- loads, no menu
  goto_line('#2')
  child.type_keys('<CR>') -- a revision: its menu (as before)
  wait([[_G.menu ~= nil]])
  H.eq(vim.tbl_contains(child.lua_get('_G.menu'), 'Diff against previous revision'), true)
  child.lua('_G.menu = nil')
  child.type_keys('q')
  child.cmd('P4 describe 4')
  wait_text('Shelved (1)')
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  H.neq(child.api.nvim_get_current_line():find('CL 4', 1, true), nil)
  child.type_keys('<CR>') -- the changelist's header: its menu (did nothing)
  wait([[_G.menu ~= nil]])
  H.eq(vim.tbl_contains(child.lua_get('_G.menu'), 'Unshelve'), true)
  child.lua('_G.menu = nil')
  goto_line('Files (1)')
  child.type_keys('j', '<CR>') -- a file still unfolds into its diff
  wait_text('+b2')
  H.eq(child.lua_get('_G.menu'), vim.NIL)
  -- `?` lists <CR> once, after l / <Tab> and h
  child.type_keys('?')
  wait(
    [[vim.tbl_contains(vim.api.nvim_buf_get_lines(0, 0, -1, false), '  ?                 Help')
    or table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('Collapse', 1, true) ~= nil]]
  )
  local help = child.api.nvim_buf_get_lines(0, 0, -1, false)
  local cr, expand, enter = 0, nil, nil
  for i, l in ipairs(help) do
    if l:match('^%s*<CR>') then
      cr, enter = cr + 1, i
    end
    if l:find('Expand / toggle', 1, true) then
      expand = i
    end
  end
  H.eq({ cr, expand ~= nil and enter ~= nil and expand < enter }, { 1, true })
  child.type_keys('q')
  -- <CR> on a diff line opens the file there
  wait([[vim.bo.filetype == 'perforated']])
  goto_line('+b2')
  child.type_keys('<CR>')
  wait([[vim.fs.basename(vim.api.nvim_buf_get_name(0)) == 'b.txt']])
end

T['m3']['gr in describe reverts unchanged files; <F5> refreshes describe and history'] = function()
  server:p4({ 'edit', '-c', '4', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  local function opened()
    local out = server:p4({ 'opened' }, { client = 'alice_ws', cwd = root }).stdout
    return { out:find('a.txt', 1, true) ~= nil, out:find('b.txt', 1, true) ~= nil }
  end
  H.eq(opened(), { true, true })
  child.cmd('P4 describe 4')
  wait_text('Files (2)')
  local function map(lhs)
    return child.lua_get(('vim.fn.maparg(%q, "n", false, true).desc or ""'):format(lhs))
  end
  H.eq(map('<F5>'), 'perforated: Refresh')
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.type_keys('gr') -- the header: every unchanged file (a.txt), not the edited b.txt
  H.eq(
    vim.wait(10000, function()
      return opened()[1] == false
    end, 100),
    true
  )
  H.eq(opened(), { false, true })
  child.type_keys('q')
  child.cmd('P4 filelog')
  wait_text('#3')
  H.eq(map('<F5>'), 'perforated: Refresh')
  H.eq(map('gr'):find('perforated', 1, true), nil)
end

T['m3']['<S-Tab> collapses in the client view too; describe lists w, not gw'] = function()
  local function map(lhs)
    return child.lua_get(('vim.fn.maparg(%q, "n", false, true).desc or ""'):format(lhs))
  end
  child.cmd('P4')
  wait([[vim.bo.filetype == 'perforated']])
  H.eq(map('<S-Tab>'), 'perforated: Collapse')
  child.cmd('P4 describe 4')
  wait_text('Shelved (1)')
  H.eq(map('gw'), 'perforated: Diff shelved vs workspace file') -- still works
  child.type_keys('?')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('Collapse', 1, true) ~= nil]]
  )
  local help = text()
  H.neq(help:find('w                 Diff shelved vs workspace file', 1, true), nil)
  H.eq(help:find('gw', 1, true), nil)
end

T['m3']['describe Q: files to quickfix (workspace paths when mapped)'] = function()
  child.cmd('P4 describe 1')
  wait_text('//depot/b.txt')
  child.type_keys('Q')
  wait([[#vim.fn.getqflist() == 2]])
  local names = child.lua_get(
    [[vim.tbl_map(function(e) return vim.api.nvim_buf_get_name(e.bufnr) end, vim.fn.getqflist())]]
  )
  table.sort(names)
  H.eq(names, { root .. '/a.txt', root .. '/b.txt' })
end

T['m3']['the history pop-up closes on <Esc> as well as q'] = function()
  child.cmd('P4 filelog')
  wait_text('initial import')
  local win = child.api.nvim_get_current_win()
  H.eq(child.api.nvim_win_get_config(win).relative, 'editor')
  child.type_keys('<Esc>')
  H.eq(child.api.nvim_win_is_valid(win), false)
end

T['m3']['history: m m D, V…D and gD diff two revisions (older left)'] = function()
  child.cmd('P4 filelog')
  wait_text('initial import')
  -- mark #3 and #1, D
  goto_line('#3')
  child.type_keys('m')
  goto_line('#1 ')
  child.type_keys('m', 'D')
  wait(DIFF_OPEN)
  H.eq(child.lua_get(WIN_NAMES), { 'perforated:////depot/a.txt#1', 'perforated:////depot/a.txt#3' })
  child.cmd('tabclose')
  -- the marks were cleared: D with nothing marked says what to do
  local said =
    [[require('perforated.ui.toast').history()[#require('perforated.ui.toast').history()].lines[1] ]]
  child.type_keys('D')
  H.eq(#child.api.nvim_list_tabpages(), 1)
  H.neq(child.lua_get(said):find('mark two revisions', 1, true), nil)
  goto_line('#3')
  child.type_keys('m', 'D')
  H.neq(child.lua_get(said):find('1 revision marked', 1, true), nil)
  child.type_keys('m', 'm', 'D') -- #2 and #1 too: three
  H.neq(child.lua_get(said):find('3 revisions marked', 1, true), nil)
  H.eq(#child.api.nvim_list_tabpages(), 1)
  child.type_keys('u')
  -- select #3 … #2 with V, D
  goto_line('#3')
  child.type_keys('V', 'j', 'D')
  wait(DIFF_OPEN)
  H.eq(child.lua_get(WIN_NAMES), { 'perforated:////depot/a.txt#2', 'perforated:////depot/a.txt#3' })
  child.cmd('tabclose')
  -- gD on #2: pick another revision (#1) from the file's history
  child.lua([[require('perforated.picker').pick = function(spec)
    _G.picked = vim.tbl_map(spec.format, spec.items)
    for _, it in ipairs(spec.items) do
      if tostring(it.rev) == '1' then return spec.on_choice({ it }) end
    end
  end]])
  goto_line('#2')
  child.type_keys('gD')
  wait(DIFF_OPEN)
  H.eq(child.lua_get(WIN_NAMES), { 'perforated:////depot/a.txt#1', 'perforated:////depot/a.txt#2' })
  local picked = table.concat(child.lua_get('_G.picked'), '\n')
  H.neq(picked:find('(this one)', 1, true), nil) -- #2 is marked as the one you started from
end

T['m3']['history: float, d diffs vs previous, gd describes, paging, Q loclist'] = function()
  child.lua([[require('perforated.config').set({ history = { limit = 2 } })]])
  child.cmd('P4 filelog')
  wait_text('#3')
  local t = text()
  H.neq(t:find('#2', 1, true), nil)
  H.eq(t:find('#1 ', 1, true), nil) -- page 1 = 2 revisions
  H.eq(child.api.nvim_win_get_cursor(0)[1], 1)
  H.neq(t:find('more (gn)', 1, true), nil)
  child.type_keys('gn')
  wait_text('initial import')
  goto_line('#2')
  child.type_keys('d')
  wait(DIFF_OPEN)
  H.eq(child.lua_get(WIN_NAMES), { 'perforated:////depot/a.txt#1', 'perforated:////depot/a.txt#2' })
  child.cmd('tabclose')
  child.type_keys('q') -- the history float stays open in its tab
  child.cmd('P4 filelog')
  wait_text('#3')
  goto_line('#2')
  child.type_keys('gd')
  wait_text('bob fixes line 2')
  H.neq(text():find('bob@bob_ws', 1, true), nil)
  child.cmd('tabclose')
  child.type_keys('q') -- the history float stays open in its tab
  child.cmd('P4 filelog')
  wait_text('#3')
  child.type_keys('Q')
  wait([[#vim.fn.getloclist(0) == 2]])
  H.eq(
    child.lua_get([[vim.fn.bufname(vim.fn.getloclist(0)[1].bufnr)]]),
    'perforated:////depot/a.txt#3'
  )
end

--- Confirmations: recorded in `_G.asked`, answered with `_G.answer`; pickers take `_G.take`.
local function sync_stubs()
  child.lua([[
    _G.asked, _G.answer = {}, 1
    require('perforated.ui.prompt').confirm = function(msg, choices)
      table.insert(_G.asked, msg .. ' | ' .. choices:gsub('\n', '/'))
      return _G.answer
    end
    require('perforated.picker').pick = function(spec)
      _G.title, _G.listed = spec.title, vim.tbl_map(spec.format, spec.items)
      for _, r in ipairs(spec.items) do
        if r.rev == _G.take then return spec.on_choice({ r }) end
      end
    end
  ]])
end

local function have(rel)
  return server
    :p4({ 'have', root .. '/' .. rel }, { client = 'alice_ws', cwd = root }).stdout
    :match('#(%d+) %-')
end

local function wait_have(rel, rev)
  local ok = vim.wait(10000, function()
    return have(rel) == rev
  end, 100)
  H.eq({ ok, have(rel) }, { true, rev })
end

T['m3']['history: gs syncs the file to latest, g# to the revision, g@ the workspace to its CL'] = function()
  sync_stubs()
  child.cmd('P4 filelog')
  wait_text('#3')
  local labels = child.lua_get([[(function()
    local keys, view = require('perforated.ui.keys'), require('perforated.views.history')._last
    return vim.tbl_map(function(i) return (i.key or '') .. ' ' .. (i.label or '') end,
      keys.menu_items(view.actions, view.tree:node_at(), view.menu_layout))
  end)()]])
  H.eq(vim.tbl_contains(labels, 'gs Sync file to latest revision'), true)
  H.eq(vim.tbl_contains(labels, 'g# Sync file to this revision'), true)
  H.eq(vim.tbl_contains(labels, 'g@ Sync whole workspace to this CL'), true)
  goto_line('#2')
  child.lua('_G.answer = 3') -- Cancel
  child.type_keys('g@')
  wait('#_G.asked == 1')
  H.neq(child.lua_get('_G.asked[1]'):find('Sync the whole workspace to @2?', 1, true), nil)
  child.lua('_G.answer = 1')
  goto_line('#2')
  child.type_keys('g#')
  wait('#_G.asked == 2')
  H.neq(child.lua_get('_G.asked[2]'):find('a.txt#2?', 1, true), nil)
  wait_have('a.txt', '2')
  wait([[#require('perforated.jobs').list() == 0]])
  goto_line('#2')
  child.type_keys('gs')
  wait('#_G.asked == 3')
  H.neq(
    child.lua_get('_G.asked[3]'):find('Get the latest revision of //depot/a.txt?', 1, true),
    nil
  )
  wait_have('a.txt', '3')
  wait([[#require('perforated.jobs').list() == 0]])
  -- a revision of the file it was branched from isn't one of this file's
  H.eq(
    child.lua_get([[(function()
      local ws = require('perforated').workspace()
      for _, a in ipairs(require('perforated.views.history').rev_actions({ ws = ws, depot = '//depot/a.txt' })) do
        if a.id == 'sync_to_revision' then
          return { a.when({ depotFile = '//depot/a.txt' }), a.when({ depotFile = '//depot/old.txt' }) }
        end
      end
    end)()]]),
    { true, false }
  )
end

-- p4 doesn't take an opened file back ("is opened at a later revision - not changed"), but
-- records the older revision as the have one: the changes since would show as the user's.
T['m3'][':P4 sync %# picks a revision; an opened file is only taken back by reverting it'] = function()
  sync_stubs()
  server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/a.txt', 'mine\nB2\nC3\n')
  child.lua([[_G.take = '1'; _G.answer = 2]]) -- Cancel
  child.cmd('P4 sync %#')
  wait('#_G.asked == 1')
  H.eq(child.lua_get('_G.title'), 'Sync a.txt to')
  H.eq(#child.lua_get('_G.listed'), 3)
  H.neq(child.lua_get('_G.listed[1]'):find('(have)', 1, true), nil)
  local asked = child.lua_get('_G.asked[1]')
  H.neq(asked:find('a.txt is checked out at #3', 1, true), nil)
  H.neq(asked:find('| &Revert and sync/&Cancel', 1, true), nil)
  H.eq(H.wait(child, 'false', 500), false)
  H.eq(have('a.txt'), '3') -- nothing moved
  H.eq(vim.fn.readfile(root .. '/a.txt')[1], 'mine')
  child.lua('_G.answer = 1')
  child.cmd('P4 sync %#')
  wait('#_G.asked == 2')
  wait_have('a.txt', '1')
  wait([[vim.api.nvim_buf_get_lines(0, 1, 2, false)[1] == 'a2']])
  wait([[(require('perforated.buffer').get() or {}).status ~= 'opened']])
  H.eq(server:p4({ 'opened', root .. '/a.txt' }, { client = 'alice_ws', cwd = root }).stdout, '')
end

T['m3']['sync to a revision: a newer one of an opened file, a deleted one, not a file of ours'] = function()
  sync_stubs()
  -- opened at #2: #3 is an ordinary sync (resolved later)
  server:p4({ 'sync', root .. '/a.txt#2' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'edit', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  child.lua([[_G.answer = 3]])
  local function to(path, rev)
    child.lua(
      [[
        _G.asked, _G.r = {}, nil
        local path, rev = ...
        require('perforated.ops').sync_to_revision(require('perforated').workspace(), path, rev,
          function(ok) _G.r = ok end)
      ]],
      { path, rev }
    )
    wait('_G.r == false')
    return child.lua_get('_G.asked[1]')
  end
  H.neq(to('//depot/a.txt', { rev = '3', action = 'edit' }):find('&Sync/&Preview', 1, true), nil)
  local asked = to('//depot/a.txt', { rev = '3', action = 'delete' })
  H.neq(asked:find('your local copy will be removed', 1, true), nil)
  asked = to('//depot/a.txt', { rev = '1', action = 'delete' })
  H.neq(asked:find('Revert it and sync to #1', 1, true), nil)
  H.neq(asked:find('your local copy will be removed', 1, true), nil)
  H.eq(to('//depot/nope.txt', { rev = '1' }), vim.NIL)
  H.eq(H.wait_message(child, 'nope.txt is not in this workspace'), true)
end

T['m3']['history of a local path pages too'] = function()
  child.lua([[require('perforated.config').set({ history = { limit = 2 } })]])
  child.lua(
    ([[require('perforated.views.history').open(require('perforated').workspace(), %q)]]):format(
      root .. '/a.txt'
    )
  )
  wait_text('#3')
  H.neq(text():find('more (gn)', 1, true), nil)
  child.type_keys('gn')
  wait_text('initial import')
end

T['m3']['previous revision: a re-add has no previous content of its own'] = function()
  local got = child.lua_get([[(function()
    local h = require('perforated.history')
    return {
      h.previous({ depotFile = '//d/f', rev = '4', action = 'edit' }),
      h.previous({ depotFile = '//d/f', rev = '4', action = 'add' }),
      h.previous({ depotFile = '//d/f', rev = '1', action = 'branch',
        from = { how = 'branch from', file = '//d/g', erev = '#7' } }),
    }
  end)()]])
  H.eq(got, { { spec = '//d/f#3' }, { empty = 'added' }, { spec = '//d/g#7' } })
end

T['m3']['history presenter = quickfix'] = function()
  child.lua([[require('perforated.config').set({ history = { presenter = 'quickfix' } })]])
  child.cmd('P4 filelog')
  wait([[#vim.fn.getloclist(0) == 3]])
end

T['m3']['annotate: two p4 calls, CL per line, ~ walks back, <BS> returns, Q'] = function()
  H.wait_idle(child)
  child.lua([[require('perforated.core.log').clear()]])
  child.api.nvim_win_set_cursor(0, { 3, 0 }) -- not line 1: the column starts empty
  child.cmd('P4 annotate')
  wait([[vim.api.nvim_buf_get_lines(0, 0, -1, false)[1]:find('^1 ') ~= nil]])
  local lines = child.api.nvim_buf_get_lines(0, 0, -1, false)
  H.eq(lines[1]:match('^(%d+)%s+(%S+)'), '1')
  H.eq({ lines[2]:match('^(%d+)%s+(%S+)') }, { '2', 'bob' })
  H.eq({ lines[3]:match('^(%d+)%s+(%S+)') }, { '3', 'alice' })
  H.eq(#lines, 3)
  -- One call: `annotate -c -i -u -q` carries the user and date of every line.
  H.eq(p4_calls('annotate')[1]:match('annotate .*'), 'annotate -c -i -u -q //depot/a.txt#3')
  H.eq(H.p4_subcommands(child), { 'annotate' })
  H.eq(child.wo.scrollbind, true)
  -- both windows follow a mouse-wheel scroll of the other (ui/scrollsync.lua)
  H.eq(child.lua_get([[vim.w.perforated_scrollsync]]), true)
  H.eq(child.lua_get([=[vim.w[vim.fn.win_getid(vim.fn.winnr('l'))].perforated_scrollsync]=]), true)
  H.eq(child.api.nvim_win_get_cursor(0)[1], 3)
  H.eq(child.lua_get([=[vim.api.nvim_win_get_cursor(vim.fn.win_getid(vim.fn.winnr('l')))[1]]=]), 3)
  -- ~ on line 3 (CL 3 = #3): the file at #2, where line 3 came from CL 1.
  child.api.nvim_win_set_cursor(0, { 3, 0 })
  child.type_keys('~')
  wait([[vim.api.nvim_buf_get_lines(0, 2, 3, false)[1]:find('^1 ') ~= nil]])
  H.eq(#p4_calls('filelog'), 1) -- the file's history, fetched for the first ~
  H.eq(
    child.lua_get(
      [[vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(vim.fn.win_getid(vim.fn.winnr('l'))))]]
    ),
    'perforated:////depot/a.txt#2'
  )
  child.type_keys('<BS>')
  wait([[vim.api.nvim_buf_get_lines(0, 2, 3, false)[1]:find('^3 ') ~= nil]])
  H.eq(
    child.lua_get(
      [[vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(vim.fn.win_getid(vim.fn.winnr('l'))))]]
    ),
    root .. '/a.txt'
  )
  -- Q on line 2: lines from CL 2 in the source window's location list.
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  child.type_keys('Q')
  wait([[#vim.fn.getloclist(vim.fn.win_getid(vim.fn.winnr('l'))) == 1]])
  child.lua([[vim.api.nvim_set_current_win(require('perforated.views.annotate')._last.win)]])
  child.type_keys('<CR>') -- describe
  wait_text('bob fixes line 2')
end

T['m3']['annotate follows branches: lines keep the change that wrote them'] = function()
  server:p4({ 'integrate', '//depot/a.txt', '//depot/c.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'submit', '-d', 'branch a to c' }, { client = 'alice_ws', cwd = root }) -- CL 5
  child.cmd('edit ' .. root .. '/c.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  child.cmd('P4 annotate')
  wait([[vim.api.nvim_buf_get_lines(0, 0, -1, false)[1]:find('^1 ') ~= nil]])
  local lines = child.api.nvim_buf_get_lines(0, 0, -1, false)
  H.eq({ lines[2]:match('^(%d+)%s+(%S+)') }, { '2', 'bob' })
  H.eq({ lines[3]:match('^(%d+)%s+(%S+)') }, { '3', 'alice' })
  -- ~ on line 3 (CL 3 changed a.txt, the branch source): annotates a.txt#2.
  child.api.nvim_win_set_cursor(0, { 3, 0 })
  child.type_keys('~')
  wait(
    [[vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(vim.fn.win_getid(vim.fn.winnr('l')))) == 'perforated:////depot/a.txt#2']]
  )
end

T['m3']['annotate: local edits show "Not submitted"; q closes'] = function()
  child.lua([[vim.bo.readonly = false; vim.bo.modifiable = true]])
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'mine', 'mine too' })
  wait([[#(require('perforated.buffer').get().hunks or {}) > 0]])
  child.cmd('P4 annotate')
  wait([[(vim.api.nvim_buf_get_lines(0, 2, 3, false)[1] or ''):find('^2 ') ~= nil]])
  -- Every line is labelled, including consecutive lines from the same change.
  H.eq(child.api.nvim_buf_get_lines(0, 0, 2, false), { 'Not submitted', 'Not submitted' })
  child.type_keys('q')
  -- Normal windows only (a message pop-up is a float).
  H.eq(
    child.lua_get(
      [[#vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == '' end, vim.api.nvim_tabpage_list_wins(0))]]
    ),
    1
  )
  H.eq(child.wo.scrollbind, false)
end

--- Run p4 through a wrapper whose `annotate` runs `body` first (sh), e.g. a sleep.
local function slow_annotate(body)
  local wrapper = server.dir .. '/wrap-p4'
  H.write(
    wrapper,
    ('#!/bin/sh\ncase "$*" in *" annotate "*) %s;; esac\nexec %s "$@"\n'):format(body, P.p4)
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { p4 = ... })
    require('perforated.config').reload(); require('perforated.core.env').reset()]],
    { wrapper }
  )
end

local BLAME_MARKS =
  [[#vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces()['perforated.blame'], 0, -1, {})]]

--- The last log entry of an `annotate` call: its err ('cancelled'), or false while it runs.
local LAST_ANNOTATE = [[(function()
  local last
  for _, e in ipairs(require('perforated.core.log').entries()) do
    if vim.tbl_contains(e.argv, 'annotate') then last = e end
  end
  return last and (last.err or 'ok') or false
end)()]]

T['m3']['annotate: slower than the runner timeout, it still answers'] = function()
  child.lua([[require('perforated.config').set({ runner = { timeout = 300 } })]])
  slow_annotate('sleep 1')
  child.cmd('P4 annotate')
  wait([[next(require('perforated.views.annotate')._views) ~= nil]])
  child.lua([[vim.api.nvim_set_current_win(require('perforated.views.annotate')._last.win)]])
  wait_text('bob')
end

T['m3']['annotate: one whose descriptions could not be fetched is not cached'] = function()
  local flag = server.dir .. '/no-descs'
  slow_annotate(':') -- (the wrapper in place; annotate itself as usual)
  H.write(
    server.dir .. '/wrap-p4',
    ('#!/bin/sh\ncase "$*" in *"filelog -l -i"*|*"describe -s"*) [ -e %s ] && exit 1;; esac\nexec %s "$@"\n'):format(
      flag,
      P.p4
    )
  )
  H.write(flag, '')
  local ask = [[_G.ann = nil
    require('perforated.history').annotate(require('perforated').workspace(), '//depot/a.txt#3',
      { descriptions = true }, function(a) _G.ann = a end)]]
  child.lua(ask)
  wait('_G.ann ~= nil')
  H.eq(child.lua_get('_G.ann.meta[2].desc'), vim.NIL)
  -- Asked again once they can be fetched: a new annotate, with them.
  vim.uv.fs_unlink(flag)
  child.lua(ask)
  wait('_G.ann ~= nil')
  H.eq(child.lua_get('_G.ann.meta[2].desc'), 'bob fixes line 2')
  H.eq(#p4_calls('annotate'), 2)
end

T['m3']['annotate: closing the view stops its annotate'] = function()
  child.lua([[require('perforated.core.log').clear()]])
  slow_annotate('exec sleep 30') -- (exec: a cancel kills what holds the pipes)
  child.cmd('P4 annotate')
  wait([[require('perforated.core.queue').global().running >= 1]])
  vim.uv.sleep(300)
  child.lua(
    [[require('perforated.views.annotate').close(require('perforated.views.annotate')._last)]]
  )
  wait(LAST_ANNOTATE .. " == 'cancelled'", 5000)
end

T['m3']['annotate: a caller cancelling leaves a shared request running for the others'] = function()
  slow_annotate('sleep 1')
  child.lua([[_G.got = {}
    local h = require('perforated.history')
    local ws = require('perforated').workspace(0)
    local spec = '//depot/a.txt#3'
    local a = h.annotate(ws, spec, {}, function(ann) _G.got.a = ann and ann.count end)
    h.annotate(ws, spec, {}, function(ann) _G.got.b = ann and ann.count end)
    a.cancel()]])
  wait('_G.got.b ~= nil')
  H.eq(child.lua_get('_G.got'), { b = 3 })
  H.eq(#p4_calls(' annotate '), 1)
end

T['m3']['blame line: moving to another file stops the first file annotate'] = function()
  child.lua([[require('perforated.core.log').clear()]])
  slow_annotate('exec sleep 30') -- (exec: a cancel kills what holds the pipes)
  child.cmd('P4 blame on')
  child.type_keys('<Ignore>')
  wait(
    [[#vim.tbl_filter(function(e) return vim.tbl_contains(e.argv, 'annotate') end,
    require('perforated.core.log').entries()) == 0 and require('perforated.core.queue').global().running >= 1]]
  )
  child.cmd('edit ' .. root .. '/b.txt')
  wait(LAST_ANNOTATE .. " == 'cancelled'", 5000)
end

T['m3']['blame line: a failed annotate is not asked again on every cursor stop'] = function()
  child.lua([[require('perforated.blame').FAIL_MS = 1500]])
  slow_annotate('echo "annotate broke" >&2; exit 1')
  child.lua([[require('perforated.core.log').clear()]])
  child.cmd('P4 blame on')
  child.type_keys('<Ignore>')
  wait(LAST_ANNOTATE .. ' ~= false')
  for row = 1, 3 do
    child.api.nvim_win_set_cursor(0, { row, 0 })
    child.type_keys('<Ignore>')
    vim.uv.sleep(250) -- past the blame_line.delay debounce
  end
  H.wait_idle(child)
  H.eq(#p4_calls(' annotate '), 1)
  H.eq(child.lua_get(BLAME_MARKS), 0)
  vim.uv.sleep(1500) -- remembered no longer
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  child.type_keys('<Ignore>')
  wait(
    ('#(%s) == 2'):format(
      [[vim.tbl_filter(function(e) return vim.tbl_contains(e.argv, 'annotate') end,
    require('perforated.core.log').entries())]]
    )
  )
end

T['m3']['blame line: virtual text after the debounce, one annotate for many moves'] = function()
  child.lua([[require('perforated.core.log').clear()]])
  child.cmd('P4 blame on')
  for _ = 1, 5 do
    child.type_keys('j', 'k')
  end
  child.api.nvim_win_set_cursor(0, { 2, 0 })
  child.type_keys('<Ignore>') -- CursorMoved
  wait(
    [[#vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces()['perforated.blame'], 0, -1, {}) > 0]]
  )
  local vt = child.lua_get(
    [=[vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces()['perforated.blame'], 0, -1, { details = true })[1][4].virt_text[1][1]]=]
  )
  H.neq(vt:find('bob', 1, true), nil)
  H.neq(vt:find('bob fixes line 2', 1, true), nil)
  H.neq(vt:find('CL 2 ', 1, true), nil)
  child.api.nvim_win_set_cursor(0, { 3, 0 })
  child.type_keys('<Ignore>')
  H.eq(H.wait(child, 'false', 500), false)
  H.eq(#p4_calls('annotate'), 1)
  H.eq(#p4_calls('filelog'), 1) -- descriptions
  child.cmd('P4 blame off')
  H.eq(
    child.lua_get(
      [[#vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_get_namespaces()['perforated.blame'], 0, -1, {})]]
    ),
    0
  )
end

T['m3']['lookup: number → describe, user → changes; Swarm URL from config'] = function()
  child.lua([[require('perforated.config').set({ swarm = { url = 'https://swarm.example/' } })]])
  child.cmd('P4 lookup 2')
  wait_text('bob fixes line 2')
  child.type_keys('gX')
  wait([[vim.fn.getreg('"') == 'https://swarm.example/changes/2']])
  H.expect.no_equality(child.lua_get([[vim.fn.maparg('gx', 'n', false, true).buffer]]), 1) -- no "open"
  child.cmd('P4 lookup bob')
  wait_text('bob fixes line 2')
  H.eq(text():find('alice changes', 1, true), nil)
end

T['m3']['lookup: a user lists all their submits, not only those in the client view'] = function()
  -- A second depot, outside alice_ws's view (//depot/... only), where bob submits.
  server:p4({ 'depot', '-i' }, { stdin = 'Depot: other\nType: local\nMap: other/...\n' })
  local elsewhere = server.dir .. '/bob_other'
  server:client('bob_other', elsewhere, 'bob')
  server:submit_files(
    'bob_other',
    elsewhere,
    { ['other/x.txt'] = 'x\n' },
    'bob works elsewhere',
    'bob'
  )
  child.cmd('P4 lookup bob')
  wait_text('bob works elsewhere')
  H.neq(text():find('bob fixes line 2', 1, true), nil)
end

T['m3']['client view: gh history, gd describe on a CL'] = function()
  child.cmd('P4')
  wait_text('CL 4')
  goto_line('CL 4')
  child.type_keys('gd')
  wait_text('Shelved (1)')
  child.cmd('tabclose')
  wait([[vim.bo.filetype == 'perforated']])
  goto_line('b.txt')
  child.type_keys('gh')
  wait([[vim.api.nvim_win_get_config(0).relative == 'editor']]) -- the history pop-up
  wait_text('initial import')
end

-- Stand-ins for what the keys open, recording what they were asked for.
local SPIES = [[
  _G.spied = {}
  local function spy(mod, fn, arg)
    require(mod)[fn] = function(...) table.insert(_G.spied, fn .. ' ' .. tostring(select(arg, ...))) end
  end
  spy('perforated.views.history', 'open', 2)
  spy('perforated.views.change_editor', 'edit', 2)
  spy('perforated.ops', 'delete_change', 2)
]]

T['m3']['describe: gh history, i description, dd delete, as in the client view'] = function()
  child.lua(SPIES)
  child.cmd('P4 describe 4')
  wait_text('Shelved (1)')
  goto_line('//depot/b.txt')
  child.type_keys('gh')
  child.api.nvim_win_set_cursor(0, { 1, 0 }) -- the header
  child.type_keys('i')
  child.type_keys('dd')
  H.eq(child.lua_get('_G.spied'), { 'open //depot/b.txt', 'edit 4', 'delete_change 4' })
  -- d on a file still diffs at once: it doesn't wait for a second d.
  goto_line('//depot/b.txt')
  child.type_keys('d')
  wait(DIFF_OPEN)
end

T['m3']['describe: the old keys gL, C and <Del> still work but are not listed'] = function()
  child.lua(SPIES)
  child.cmd('P4 describe 4')
  wait_text('Shelved (1)')
  goto_line('//depot/b.txt')
  child.type_keys('gL')
  child.api.nvim_win_set_cursor(0, { 1, 0 })
  child.type_keys('C')
  child.type_keys('<Del>')
  H.eq(child.lua_get('_G.spied'), { 'open //depot/b.txt', 'edit 4', 'delete_change 4' })
  child.type_keys('?')
  local help = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  H.neq(help:find('gh · <C%-t> +File history'), nil)
  H.neq(help:find('\n +i +Edit description'), nil)
  H.neq(help:find('\n +dd +Delete changelist'), nil)
  H.eq(help:find('gL', 1, true), nil)
  H.eq(help:find('<Del>', 1, true), nil)
  H.eq(help:find('\n +C ', 1, false), nil)
  child.type_keys('q')
  -- Choosing an action's keys drops its old ones.
  child.lua([[require('perforated.config').get().keys = { history = { 'X' } }]])
  child.cmd('bwipeout | P4 describe 4')
  wait_text('Shelved (1)')
  H.eq(child.lua_get([[vim.fn.maparg('gL', 'n', false, true).desc]]), vim.NIL)
  H.eq(child.lua_get([[vim.fn.maparg('X', 'n', false, true).desc]]), 'perforated: File history')
end

T['m3']['annotate: gh and t work while the annotate is still on its way'] = function()
  slow_annotate('exec sleep 30')
  child.lua(SPIES)
  child.lua([[require('perforated.views.timelapse').open = function(_, path, o)
    table.insert(_G.spied, 'timelapse ' .. path .. ' ' .. tostring(o.rev))
  end]])
  child.cmd('P4 annotate')
  wait([[next(require('perforated.views.annotate')._views) ~= nil and vim.bo.buftype == 'nofile']])
  child.type_keys('gh')
  child.type_keys('t')
  H.eq(child.lua_get('_G.spied'), { 'open //depot/a.txt', 'timelapse //depot/a.txt 3' })
end

T['m3']['annotate and time-lapse: gh is the history, gL still works'] = function()
  child.lua(SPIES)
  child.cmd('P4 annotate')
  wait([[next(require('perforated.views.annotate')._views) ~= nil and vim.bo.buftype == 'nofile']])
  child.type_keys('gh')
  child.type_keys('gL')
  child.cmd('tabonly | only | edit ' .. root .. '/a.txt')
  child.cmd('P4 timelapse')
  wait(
    [[require('perforated.views.timelapse')._last ~= nil and require('perforated.views.timelapse')._last.tl ~= nil]]
  )
  child.type_keys('gh')
  child.type_keys('gL')
  H.eq(
    child.lua_get('_G.spied'),
    { 'open //depot/a.txt', 'open //depot/a.txt', 'open //depot/a.txt', 'open //depot/a.txt' }
  )
end

return T
