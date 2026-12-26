-- M2: client view, changelist editor, diff tab — against a real p4d.
local H = require('tests.helpers')
local P = require('tests.helpers.p4d')
local T = MiniTest.new_set()

local child, server, root

local function setup()
  server = P.new()
  root = server.dir .. '/ws'
  server:client('alice_ws', root)
  server:submit_files(
    'alice_ws',
    root,
    { ['a.txt'] = 'a1\n', ['b.txt'] = 'b1\n', ['c.txt'] = 'c1\n', ['d.txt'] = 'd1\n' },
    'initial import'
  )
  server:p4config(root, 'alice_ws')
  -- CL "Fix parser" with a.txt opened and shelved; b.txt opened in default; c.txt opened+stale.
  server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = 'Change: new\nDescription:\n\tFix parser\n\tsecond line\n',
  })
  server:p4({ 'edit', '-c', '2', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/a.txt', 'a2\n')
  server:p4({ 'shelve', '-c', '2' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'edit', root .. '/b.txt', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  -- bob submits c.txt → alice's c.txt is stale
  local bob = server.dir .. '/bob'
  server:client('bob_ws', bob, 'bob')
  server:p4({ 'sync' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  server:p4({ 'edit', bob .. '/c.txt' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  H.write(bob .. '/c.txt', 'c2\n')
  server:p4({ 'submit', '-d', 'bob changes c' }, { client = 'bob_ws', user = 'bob', cwd = bob })
  -- untracked file for reconcile
  H.write(root .. '/new.txt', 'new\n')
  child = H.child({
    env = { P4CONFIG = '.p4config' },
    config = {
      p4 = P.p4,
      poll = { interval = 0 },
      startup_check = false,
      checkout = { prompt_grace = 0 },
    },
  })
  child.o.lines, child.o.columns = 40, 140
  -- Each panel move shows its file at once (the tests below move faster than a person).
  child.lua([[require('perforated.diff.tab').SELECT_MS = 0]])
  child.cmd('edit ' .. root .. '/d.txt')
  H.wait(child, [[(require('perforated.buffer').get() or {}).status == 'clean']], 15000)
end

local function wait(expr, ms)
  H.eq(H.wait(child, expr, ms or 15000), true)
end

local VIEW =
  [[require('perforated.views.client')._get(require('perforated').workspace(vim.fn.bufnr(%q)).key)]]

local function view_expr(root_path)
  return VIEW:format(root_path .. '/d.txt')
end

--- Open the client view and wait for its data.
local function open_view()
  child.cmd('P4')
  wait(('(%s or {}).data ~= nil and not (%s).loading'):format(view_expr(root), view_expr(root)))
end

local function lines()
  return child.api.nvim_buf_get_lines(0, 0, -1, false)
end

--- Move the cursor to the first line containing `text`.
local function goto_line(text)
  for i, l in ipairs(lines()) do
    if l:find(text, 1, true) then
      child.api.nvim_win_set_cursor(0, { i, 0 })
      return i
    end
  end
  error('line not found: ' .. text .. '\n' .. table.concat(lines(), '\n'))
end

--- The client view footer's text for the line holding `text`.
local function footer_at(text)
  goto_line(text)
  child.cmd('doautocmd CursorMoved')
  return child.lua_get([[(function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local c = vim.api.nvim_win_get_config(w)
      if c.relative == 'win' and c.focusable == false then
        return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)[1]
      end
    end
  end)()]])
end

--- The client view's top bar (its window's winbar) as drawn, and its colours: { start, group }.
local function bar(win)
  return child.lua_get(
    [[(function(win)
    local wb = vim.wo[win].winbar
    if wb == '' then return { str = '', highlights = {} } end
    return vim.api.nvim_eval_statusline(wb, { winid = win, use_winbar = true, highlights = true })
  end)(...)]],
    { win or child.api.nvim_get_current_win() }
  )
end

local function has_bar(text, win)
  return bar(win).str:find(text, 1, true) ~= nil
end

local function has_line(text)
  for _, l in ipairs(lines()) do
    if l:find(text, 1, true) then
      return true
    end
  end
  return false
end

local function opened()
  local out = server:p4({ '-ztag', 'opened' }, { client = 'alice_ws', cwd = root }).stdout
  local files = {}
  for depot, change in out:gmatch('%.%.%. depotFile (%S+).-%.%.%. change (%S+)') do
    files[depot] = change
  end
  return files
end

T['client view'] = MiniTest.new_set({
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

T['client view']['gW switches to another of your clients in the same window'] = function()
  local root2 = server.dir .. '/ws2'
  server:client('alice_other', root2)
  server:p4({ 'sync' }, { client = 'alice_other', cwd = root2 })
  server:p4({ 'change', '-i' }, {
    client = 'alice_other',
    cwd = root2,
    stdin = 'Change: new\nClient: alice_other\nDescription:\n\tOther work\n',
  })
  open_view()
  local win = child.api.nvim_get_current_win()
  child.lua([[vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do if it.client == 'alice_other' then return cb(it) end end
  end]])
  child.type_keys('gW')
  wait([[(function()
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find('Other work', 1, true) then return true end
    end
  end)()]])
  H.eq(child.api.nvim_get_current_win(), win)
  H.eq(has_bar('Client alice_other'), true)
  H.eq(has_line('Fix parser'), false)
  -- The file buffers keep their own workspace.
  H.eq(
    child.lua_get(
      [[require('perforated').workspace(vim.fn.bufnr(...)):client()]],
      { root .. '/d.txt' }
    ),
    'alice_ws'
  )
  -- And back.
  child.lua([[vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do if it.client == 'alice_ws' then return cb(it) end end
  end]])
  child.type_keys('gW')
  wait([[(function()
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find('Fix parser', 1, true) then return true end
    end
  end)()]])
  H.eq(has_bar('Client alice_ws'), true)
end

T['client view']['gW keeps the client and shows p4 message when the switch fails'] = function()
  local spec = server:p4({ 'client', '-o', 'alice_far' }).stdout
  spec = spec:gsub('\nRoot:[^\n]*', '\nRoot:\t' .. server.dir .. '/far')
  spec = spec:gsub('\nHost:[^\n]*', '\nHost:\telsewhere')
  if not spec:find('\nHost:') then
    spec = spec .. '\nHost:\telsewhere\n'
  end
  server:p4({ 'client', '-i' }, { stdin = spec })
  open_view()
  child.lua([[vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do if it.client == 'alice_far' then return cb(it) end end
  end]])
  child.type_keys('gW')
  H.eq(H.wait_message(child, 'can only be used from host', 15000), true)
  H.eq(H.wait_message(child, 'Perforce: error'), true)
  H.eq(has_bar('Client alice_ws'), true)
  H.eq(has_line('Fix parser'), true)
end

T['client view']['Recent submitted lists my submits from outside this client view'] = function()
  -- alice_ws no longer maps //depot/elsewhere/...; alice submits there from another client.
  local spec = server:p4({ 'client', '-o', 'alice_ws' }).stdout
  spec = spec .. '\t-//depot/elsewhere/... //alice_ws/elsewhere/...\n'
  server:p4({ 'client', '-i' }, { stdin = spec })
  local root2 = server.dir .. '/ws2'
  server:client('alice_other', root2)
  server:submit_files('alice_other', root2, { ['elsewhere/x.txt'] = 'x\n' }, 'Outside my view')
  child.lua([[require('perforated.config').set({ client_view = { submitted_limit = 1 } })]])
  open_view()
  H.eq(has_line('Outside my view'), true)
  H.eq(has_line('CL 1  20'), false) -- the limit: only the newest submitted row
  H.eq(has_line('Recent submitted  (1)'), true) -- the "all" row isn't counted
  -- the full list: <CR> on the last row, all my clients (so the older one too)
  goto_line('all my submitted changelists')
  child.type_keys('<CR>')
  wait([[vim.api.nvim_buf_get_name(0):find('perforated://changes/', 1, true) ~= nil]])
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('initial import', 1, true) ~= nil]]
  )
  H.eq(has_line('all clients'), true)
  H.eq(has_line('Outside my view'), true)
  -- gn on a submitted row opens it too
  child.cmd('tabclose')
  goto_line('Outside my view')
  child.type_keys('gn')
  wait([[vim.api.nvim_buf_get_name(0):find('perforated://changes/', 1, true) ~= nil]])
end

T['client view']['a non-zero opened-file count uses PerforatedCount'] = function()
  open_view()
  local row = goto_line('Fix parser')
  -- Highlights are drawn by a decoration provider: read the tree's per-row spans.
  local groups = child.lua_get(([[(function()
    local v = require('perforated.views.client')._get(vim.b.perforated_ws)
    local hls, line = v.tree.row_hls[%d], vim.api.nvim_buf_get_lines(0, %d, %d + 1, false)[1]
    local out = {}
    for i = 1, #hls, 3 do
      out[line:sub(hls[i] + 1, hls[i + 1])] = hls[i + 2]
    end
    return out
  end)()]]):format(row - 1, row - 1, row - 1))
  H.eq(groups['  (1)'], 'PerforatedCount')
end

T['client view']['the path of a stale file uses PerforatedStale; others keep their colour'] = function()
  open_view()
  local function groups(text)
    local row = goto_line(text)
    return child.lua_get(([[(function()
      local v = require('perforated.views.client')._get(vim.b.perforated_ws)
      local hls, line = v.tree.row_hls[%d], vim.api.nvim_buf_get_lines(0, %d, %d + 1, false)[1]
      local out = {}
      for i = 1, #hls, 3 do
        out[line:sub(hls[i] + 1, hls[i + 1])] = hls[i + 2]
      end
      return out
    end)()]]):format(row - 1, row - 1, row - 1))
  end
  wait([[(]] .. view_expr(root) .. [[).data.modified ~= nil]])
  H.eq(groups('c.txt')['c.txt'], 'PerforatedStale') -- stale (bob submitted c.txt)
  H.neq(groups('b.txt')['b.txt'], 'PerforatedStale')
end

--- Text → highlight group of the client view row containing `text`.
local function row_groups(text)
  local row = goto_line(text)
  return child.lua_get(([[(function()
    local v = require('perforated.views.client')._get(vim.b.perforated_ws)
    local hls, line = v.tree.row_hls[%d], vim.api.nvim_buf_get_lines(0, %d, %d + 1, false)[1]
    local out = {}
    for i = 1, #hls, 3 do
      out[line:sub(hls[i] + 1, hls[i + 1])] = hls[i + 2]
    end
    return out
  end)()]]):format(row - 1, row - 1, row - 1))
end

T['client view']['changelist numbers use PerforatedChangelist; unresolved is orange'] = function()
  open_view()
  H.eq(row_groups('CL 2  Fix parser')['CL 2'], 'PerforatedChangelist')
  H.eq(row_groups('initial import  alice')['1'], 'PerforatedChangelist') -- Sync CL
  H.eq(child.lua_get([[vim.api.nvim_get_hl(0, { name = 'PerforatedUnresolved' }).fg]]), 0xff8700)
  -- a colorscheme or user definition wins
  child.cmd('highlight PerforatedUnresolved guifg=#123456')
  child.lua([[require('perforated.hl').setup()]])
  H.eq(child.lua_get([[vim.api.nvim_get_hl(0, { name = 'PerforatedUnresolved' }).fg]]), 0x123456)
end

T['client view']['stale / unresolved files: their ● and path take the badge colour'] = function()
  H.write(root .. '/c.txt', 'c-local\n') -- changed, so c.txt gets a ●
  open_view()
  wait([[(]] .. view_expr(root) .. [[).data.modified ~= nil]])
  local g = row_groups('c.txt')
  H.eq(g['c.txt'], 'PerforatedStale')
  H.eq(g['● '], 'PerforatedStale')
  -- syncing the opened file schedules a resolve: unresolved outranks stale
  server:p4({ 'sync', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  child.type_keys('<F5>')
  wait(
    ([[vim.iter((%s).data.opened or {}):any(function(f) return f.unresolved ~= nil end)]]):format(
      view_expr(root)
    )
  )
  wait([[(]] .. view_expr(root) .. [[).data.modified ~= nil]])
  goto_line('Pending')
  g = row_groups('c.txt')
  H.eq(g['c.txt'], 'PerforatedUnresolved')
  H.eq(g['● '], 'PerforatedUnresolved')
  H.eq(row_groups('a.txt')['● '], 'PerforatedModified') -- neither: unchanged colour
end

T['client view']['resolved files say how: auto-merged, tool-merged, took theirs, kept yours'] = function()
  -- four files each resolved one way in the shell (p4 keeps how until submit or revert)
  local names = { 'm', 'e', 't', 'y' }
  local files = {}
  for _, n in ipairs(names) do
    files['r/' .. n .. '.txt'] = 'l1\nl2\nl3\n'
  end
  local bob = server.dir .. '/bob'
  server:submit_files('bob_ws', bob, files, 'four to resolve', 'bob')
  local function ap4(args)
    return server:p4(args, { client = 'alice_ws', cwd = root })
  end
  local function bp4(args)
    server:p4(args, { client = 'bob_ws', user = 'bob', cwd = bob })
  end
  ap4({ 'sync', root .. '/r/...' })
  ap4({ 'edit', root .. '/r/...' })
  bp4({ 'edit', bob .. '/r/...' })
  for _, n in ipairs(names) do
    H.write(root .. '/r/' .. n .. '.txt', 'l1\nl2\nmine3\n')
    H.write(bob .. '/r/' .. n .. '.txt', n == 'e' and 'l1\nl2\nbob3\n' or 'bob1\nl2\nl3\n')
  end
  bp4({ 'submit', '-d', 'bob edits r' })
  ap4({ 'sync', root .. '/r/...' })
  ap4({ 'resolve', '-am', root .. '/r/m.txt' })
  H.write(root .. '/r/e.txt', 'l1\nl2\nmerged3\n') -- e conflicts: an edited result
  ap4({ 'resolve', '-af', root .. '/r/e.txt' })
  ap4({ 'resolve', '-at', root .. '/r/t.txt' })
  ap4({ 'resolve', '-ay', root .. '/r/y.txt' })
  -- and c.txt still to resolve: no mark but "unresolved"
  ap4({ 'sync', root .. '/c.txt' })
  open_view()
  local function row(n)
    goto_line('Pending')
    goto_line(n)
    return child.api.nvim_get_current_line()
  end
  H.neq(row('m.txt'):find('auto-merged', 1, true), nil)
  H.neq(row('e.txt'):find('tool-merged', 1, true), nil)
  H.neq(row('t.txt'):find('took theirs', 1, true), nil)
  H.neq(row('y.txt'):find('kept yours', 1, true), nil)
  H.eq(row_groups('m.txt')['  auto-merged'], 'PerforatedResolved')
  H.neq(row('c.txt'):find('unresolved', 1, true), nil)
  H.eq(row('c.txt'):find('merged', 1, true), nil)
  -- resolved in the shell: the next refresh says how
  ap4({ 'resolve', '-at', root .. '/c.txt' })
  child.type_keys('<F5>')
  wait([[vim.iter(vim.api.nvim_buf_get_lines(0, 0, -1, false)):any(function(l)
    return l:find('c.txt', 1, true) and l:find('took theirs', 1, true) end)]])
  -- reverted: no mark
  ap4({ 'revert', root .. '/r/t.txt', root .. '/c.txt' })
  child.type_keys('<F5>')
  wait([[not vim.iter(vim.api.nvim_buf_get_lines(0, 0, -1, false)):any(function(l)
    return l:find('took theirs', 1, true) end)]])
end

T['client view']['Pending: default first, then the newest changelists'] = function()
  server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = 'Change: new\nDescription:\n\tNewer work\n',
  })
  open_view()
  local default, newer, older =
    goto_line('default'), goto_line('Newer work'), goto_line('Fix parser')
  H.eq(default < newer and newer < older, true)
end

T['client view']['a slow Sync CL query does not hold back the other sections'] = function()
  -- Wrap p4 so the Sync CL query (`changes -m1 #have`) takes 3 s.
  local wrapper = server.dir .. '/slow-p4'
  H.write(wrapper, ('#!/bin/sh\ncase "$*" in *#have*) sleep 3;; esac\nexec %s "$@"\n'):format(P.p4))
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    'vim.g.perforated = vim.tbl_extend("force", vim.g.perforated, { p4 = ... })',
    { wrapper }
  )
  child.lua([[require('perforated.config').reload(); require('perforated.core.env').reset()]])
  child.cmd('P4')
  local t0 = vim.uv.hrtime()
  wait(
    [[vim.api.nvim_buf_get_lines(0, 0, -1, false)[1] ~= nil and (function()
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find('Fix parser', 1, true) then return true end
    end
  end)()]],
    2500
  )
  H.eq((vim.uv.hrtime() - t0) / 1e6 < 2500, true)
  H.eq(has_line('Sync CL: loading…'), true)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(has_line('Sync CL: loading…'), false)
end

T['client view']['shows pending CLs, files, shelves, stale files, submitted, reconcile'] = function()
  open_view()
  H.eq(#child.api.nvim_list_tabpages(), 2)
  H.eq(has_bar('Client alice_ws'), true)
  H.eq(has_line('Sync CL: 1  initial import'), true) -- the newest changelist we have
  H.eq(lines()[goto_line('Sync CL:')]:match('^(%s*)Sync CL:'), '    ') -- level with the changelists
  H.eq(goto_line('Sync CL:') < goto_line('Pending'), true)
  H.eq(vim.trim(lines()[goto_line('Pending') - 1]), '') -- a blank line between sections
  H.eq(vim.trim(lines()[goto_line('Recent submitted') - 1]), '')
  H.eq(has_line('Pending'), true)
  H.eq(has_line('default'), true)
  H.eq(has_line('CL 2  Fix parser'), true)
  H.eq(has_line('a.txt'), true)
  H.eq(has_line('Shelved (1)'), true)
  H.eq(has_line('stale'), true) -- c.txt
  H.eq(has_line('Needs attention'), true)
  -- the stale c.txt is in the default changelist: shown after the action
  H.neq(table.concat(lines(), '\n'):find('edit (default)', 1, true), nil)
  H.eq(has_line('Recent submitted'), true)
  H.eq(has_line('initial import'), true)
  H.eq(has_line('Workspace reconcile'), true)
  H.eq(goto_line('Workspace reconcile') < goto_line('Recent submitted'), true)
  -- The footer float shows the keys for the cursor's node.
  local footer = footer_at('b.txt')
  H.expect.no_equality(footer:find('d diff', 1, true), nil)
  H.expect.no_equality(footer:find('r revert', 1, true), nil)
  H.expect.no_equality(footer:find('Q send to quickfix', 1, true), nil)
  H.eq(footer:find('sync workspace', 1, true), nil)
  -- Not on a changelist or file: workspace-wide keys instead of "send to quickfix".
  for _, line in ipairs({ 'Pending', 'Recent submitted' }) do
    footer = footer_at(line)
    H.eq(footer:find('send to quickfix', 1, true), nil)
    H.expect.no_equality(footer:find('gS sync workspace', 1, true), nil)
    H.expect.no_equality(footer:find('W all my clients', 1, true), nil)
  end
  -- A shelf: no "send to quickfix" either.
  footer = footer_at('Shelved (1)')
  H.eq(footer:find('send to quickfix', 1, true), nil)
  H.expect.no_equality(footer:find('S unshelve', 1, true), nil)
end

T['client view']['? help is in sections; the top line and the footer are bars'] = function()
  open_view()
  child.type_keys('?')
  local help = child.api.nvim_buf_get_lines(0, 0, -1, false)
  local sections = vim.tbl_map(
    vim.trim,
    vim.tbl_filter(function(l)
      return l:match('^ %S')
    end, help)
  )
  H.eq(sections, {
    'Move around',
    'Select',
    'Workspace',
    'Changelists',
    'Files',
    'Shelves',
    'Sync and merge',
    'Reconcile',
    'Quickfix',
    'Submitted files',
  })
  -- One row for a key that does the same job on different nodes.
  local gs = vim.tbl_filter(function(l)
    return l:match('^%s+gs%s')
  end, help)
  H.eq(#gs, 1)
  H.neq(gs[1]:find('file, changelist or section', 1, true), nil)
  -- Alternative keys are set apart by a dimmed `·` (not one long key sequence), each key in the
  -- key colour.
  local row = child.lua_get([[(function()
    for i, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find('Expand / toggle', 1, true) then
        local hls = {}
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(0, -1, { i - 1, 0 }, { i - 1, -1 }, { details = true })) do
          hls[#hls + 1] = { vim.trim(l:sub(m[3] + 1, m[4].end_col)), m[4].hl_group }
        end
        return { line = l, hls = hls }
      end
    end
  end)()]])
  H.neq(row.line:find('l · <Tab>', 1, true), nil)
  H.eq(row.hls, {
    { 'l', 'PerforatedKey' },
    { '·', 'PerforatedDim' },
    { '<Tab>', 'PerforatedKey' },
  })
  child.type_keys('q')
  -- Bars: gdu's blue whatever the theme, the top line to the window's edge; headings and keys
  -- black, values and descriptions white.
  child.lua([[vim.cmd('hi clear') -- as :colorscheme does
    vim.api.nvim_set_hl(0, 'Title', { fg = '#56b6c2' })
    vim.api.nvim_set_hl(0, 'Changed', { fg = '#61afef' })
    vim.api.nvim_set_hl(0, 'Normal', { fg = '#abb2bf', bg = '#282c34' })
    vim.api.nvim_exec_autocmds('ColorScheme', {})]])
  H.eq(child.lua_get([[vim.api.nvim_get_hl(0, { name = 'PerforatedBar' })]]), {
    fg = 0,
    bg = 0x2479d0,
    ctermfg = 16,
    ctermbg = 32,
    default = true,
  })
  H.eq(child.lua_get([[vim.api.nvim_get_hl(0, { name = 'PerforatedBarText' })]]), {
    fg = 0xffffff,
    bg = 0x2479d0,
    ctermfg = 231,
    ctermbg = 32,
    default = true,
  })
  H.eq(
    child.lua_get([[vim.api.nvim_get_hl(0, { name = 'PerforatedFooter' }).link]]),
    'PerforatedBar'
  )
  -- the top bar is the winbar: blue to the right edge; headings black, values light
  local b = bar()
  local function hl_of(text)
    local at = b.str:find(text, 1, true) - 1
    local group
    for _, h in ipairs(b.highlights) do
      if h.start <= at then
        group = h.group
      end
    end
    return group
  end
  H.eq(b.str:match('^Client alice_ws  User alice  ') ~= nil, true)
  H.eq(hl_of('Client'), 'PerforatedBar')
  H.eq(hl_of('alice_ws'), 'PerforatedBarText')
  H.eq(hl_of('User'), 'PerforatedBar')
  H.eq(hl_of('alice '), 'PerforatedBarText')
  H.eq(b.highlights[#b.highlights].group, 'PerforatedBar') -- the fill
  H.eq(#b.str, child.api.nvim_win_get_width(0))
  -- the footer: keys black and bold, descriptions light
  child.cmd('doautocmd CursorMoved')
  local foot = child.lua_get([[(function()
    local ns = vim.api.nvim_get_namespaces()['perforated.footer']
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local c = vim.api.nvim_win_get_config(w)
      if c.relative == 'win' and c.focusable == false then
        local b = vim.api.nvim_win_get_buf(w)
        local line = vim.api.nvim_buf_get_lines(b, 0, 1, false)[1]
        local out = {}
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, { details = true })) do
          out[#out + 1] = { vim.trim(line:sub(m[3] + 1, m[4].end_col)), m[4].hl_group }
        end
        return out
      end
    end
  end)()]])
  H.eq(foot[#foot - 1], { '?', 'PerforatedBarBold' })
  H.eq(foot[#foot], { 'help', 'PerforatedBarText' })
end

T['client view']['the top bar stays put: scrolling, splits, other buffers in its window'] = function()
  open_view()
  local win = child.api.nvim_get_current_win()
  H.eq(has_bar('Client alice_ws'), true)
  H.eq(has_line('Client alice_ws'), false) -- not a buffer line: it doesn't scroll
  H.eq(lines()[1]:find('Sync CL:', 1, true) ~= nil, true)
  child.cmd('normal! G')
  H.eq(has_bar('Client alice_ws'), true)
  -- a split shows it too
  child.cmd('split')
  local split = child.api.nvim_get_current_win()
  H.eq(has_bar('Client alice_ws', split), true)
  -- another buffer in a view window: no bar there; the view back: the bar back
  child.cmd('enew')
  H.eq(child.wo.winbar, '')
  H.eq(has_bar('Client alice_ws', win), true)
  child.cmd('buffer ' .. child.lua_get(view_expr(root) .. '.buf'))
  H.eq(has_bar('Client alice_ws'), true)
  child.cmd('close')
  -- the view in a window that never had it, and that buffer elsewhere
  child.cmd('enew')
  child.cmd('edit ' .. root .. '/d.txt')
  H.eq(child.wo.winbar, '')
  child.cmd('buffer ' .. child.lua_get(view_expr(root) .. '.buf'))
  H.eq(has_bar('Client alice_ws'), true)
  -- a narrow window cuts the server address, not the client and the user
  child.cmd('vsplit')
  child.cmd('vertical resize 30')
  local narrow = bar()
  H.eq(#narrow.str, 30)
  H.eq(narrow.str:match('^Client alice_ws  User alice') ~= nil, true)
end

T['client view']['the key footer comes back after :only closes it'] = function()
  open_view()
  H.neq(footer_at('Pending'), nil)
  local function footer_shown()
    wait([[(function()
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        local c = vim.api.nvim_win_get_config(w)
        if c.relative == 'win' and c.focusable == false then return true end
      end
    end)()]])
  end
  -- :only in a split of the view: the footer's window closes (the view stays in this one)
  child.cmd('split')
  child.cmd('only')
  footer_shown()
  H.neq(footer_at('Pending'):find('W all my clients', 1, true), nil)
  -- :only in the footer's own window closes floats too, the footer among them
  child.cmd('split')
  child.cmd('wincmd p')
  child.cmd('only')
  footer_shown()
  H.neq(footer_at('Pending'):find('W all my clients', 1, true), nil)
  child.cmd('vsplit')
  H.neq(footer_at('b.txt'):find('d diff', 1, true), nil)
  -- another buffer in the view's window: gone, and it stays gone
  child.cmd('only')
  child.cmd('enew')
  vim.uv.sleep(100)
  H.eq(
    child.lua_get([[#vim.tbl_filter(function(w)
    local c = vim.api.nvim_win_get_config(w)
    return c.relative == 'win' and c.focusable == false
  end, vim.api.nvim_list_wins())]]),
    0
  )
end

T['client view']['<F5> refreshes the view'] = function()
  open_view()
  H.eq(has_line('b.txt'), true)
  -- Reverted outside the plugin: nothing tells the view, until <F5>.
  server:p4({ 'revert', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  vim.uv.sleep(300)
  H.eq(has_line('b.txt'), true)
  child.type_keys('<F5>')
  wait(
    ('not table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("b.txt", 1, true)'):format(
      view_expr(root)
    )
  )
end

--- Route the child's p4 through a shell wrapper: `body` runs first with the arguments in "$@"
--- (it may exit), then the real p4. `runner` overrides the runner settings. Returns the
--- wrapper's flag file (its rules can test `[ -e "$FLAG" ]`) and its log (one line per call).
local function wrap_p4(body, runner)
  local wrapper, flag, log =
    server.dir .. '/wrap-p4', server.dir .. '/flag', server.dir .. '/p4.log'
  H.write(
    wrapper,
    ('#!/bin/sh\nFLAG=%s\necho "$*" >> %s\n%s\nexec %s "$@"\n'):format(flag, log, body, P.p4)
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    'local p4, runner = ...; vim.g.perforated = vim.tbl_deep_extend("force", vim.g.perforated, { p4 = p4, runner = runner })',
    { wrapper, runner or vim.empty_dict() }
  )
  child.lua([[require('perforated.config').reload(); require('perforated.core.env').reset()]])
  return flag, log
end

local function view_text()
  return table.concat(lines(), '\n')
end

--- F5 in the view, then wait for its refresh to end.
local function f5()
  child.type_keys('<F5>')
  wait(('not (%s).loading'):format(view_expr(root)))
end

--- Open 31 more files for add in CL 2 (more than the old 30-file rule).
local function crowd_cl2()
  local files = {}
  for i = 1, 31 do
    files[i] = ('%s/many/n%02d.txt'):format(root, i)
    H.write(files[i], 'n\n')
  end
  server:p4(vim.list_extend({ 'add', '-c', '2' }, files), { client = 'alice_ws', cwd = root })
end

T['client view']['a changelist with many files starts expanded'] = function()
  crowd_cl2()
  open_view()
  H.eq(has_line('n31.txt'), true)
  H.eq(has_line('a.txt'), true)
end

T['client view']['expand_limit starts bigger changelists collapsed'] = function()
  crowd_cl2()
  child.lua([[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated,
      { client_view = { expand_limit = 30 } })
    require('perforated.config').reload()]])
  open_view()
  H.eq(has_line('n31.txt'), false)
  H.eq(has_line('b.txt'), true) -- (the default changelist: 2 files)
end

T['client view']['a collapsed changelist stays so until a file lands in it'] = function()
  open_view()
  goto_line('CL 2')
  child.type_keys('h')
  goto_line('default')
  child.type_keys('h')
  H.eq(has_line('a.txt'), false)
  f5()
  H.eq(has_line('a.txt'), false)
  -- b.txt moved into CL 2 from elsewhere: CL 2 opens; the default changelist, which only lost
  -- a file, stays collapsed.
  server:p4({ 'reopen', '-c', '2', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  f5()
  H.eq(has_line('a.txt'), true)
  H.eq(has_line('b.txt'), true)
  H.neq(lines()[goto_line('default')]:find('▶', 1, true), nil)
end

T['client view']['a collapsed Pending section opens when a file lands in a changelist'] = function()
  open_view()
  goto_line('Pending')
  child.type_keys('h')
  H.eq(has_line('a.txt'), false)
  server:p4({ 'edit', '-c', '2', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  f5()
  H.eq(has_line('a.txt'), true)
  H.eq(has_line('d.txt'), true)
end

T['client view']['a timed-out opened-files query keeps the files and says why'] = function()
  local flag = wrap_p4(
    [[case "$*" in *"fstat -Ro"*) [ -e "$FLAG" ] && sleep 3;; esac]],
    { timeout = 500, background_timeout = 500 }
  )
  open_view()
  H.eq(has_line('b.txt') and has_line('a.txt'), true)
  H.write(flag, '')
  f5()
  -- The files stay (not an empty changelist), and the view says the refresh failed.
  H.eq(has_line('b.txt') and has_line('a.txt'), true, view_text())
  H.eq(has_line('refresh failed: timed out after 500ms'), true, view_text())
  vim.uv.fs_unlink(flag)
  f5()
  H.eq(has_line('refresh failed'), false, view_text())
  H.eq(has_line('b.txt'), true)
end

T['client view']['its opened-files query has the interactive timeout, not the background one'] = function()
  local flag = wrap_p4(
    [[case "$*" in *"fstat -Ro"*) [ -e "$FLAG" ] && sleep 1.5;; esac]],
    { timeout = 5000, background_timeout = 500 }
  )
  open_view()
  H.write(flag, '')
  f5()
  H.eq(has_line('refresh failed'), false, view_text())
  H.eq(has_line('b.txt') and has_line('a.txt'), true, view_text())
end

T['client view']['a failed changelist query keeps the changelists and says why'] = function()
  local flag = wrap_p4(
    [[case "$*" in *"changes -s pending"*) [ -e "$FLAG" ] && { echo "server busy" >&2; exit 1; };; esac]]
  )
  open_view()
  H.eq(has_line('Fix parser'), true)
  H.write(flag, '')
  f5()
  H.eq(has_line('Fix parser') and has_line('a.txt'), true, view_text())
  H.eq(has_line('refresh failed: server busy'), true, view_text())
end

T['client view']['news from the poll refreshes everything but the Sync CL'] = function()
  local _, log = wrap_p4('')
  open_view()
  local function count(pat)
    local n = 0
    for l in io.lines(log) do
      n = n + (l:find(pat, 1, true) and 1 or 0)
    end
    return n
  end
  local have, pending, submitted =
    count('#have'), count('changes -s pending'), count('-s submitted -l -m')
  H.eq(have > 0, true)
  local function changed(data)
    child.lua(
      [[local ws = require('perforated').workspace(vim.fn.bufnr(...))
        require('perforated.core.events').emit('Changed', vim.tbl_extend('force', { ws = ws.key }, select(2, ...)))]],
      { root .. '/d.txt', data }
    )
    vim.uv.sleep(300) -- the view's 150 ms settle
    wait(('not (%s).loading'):format(view_expr(root)))
  end
  changed({ source = 'poll' })
  H.eq(count('changes -s pending') > pending and count('-s submitted -l -m') > submitted, true)
  H.eq(count('#have'), have)
  -- A change from the plugin that names nothing (a sync, a submit) still asks it.
  changed(vim.empty_dict())
  H.eq(count('#have') > have, true)
end

T['client view']['h/l fold, and folds survive refresh'] = function()
  open_view()
  goto_line('CL 2  Fix parser')
  child.type_keys('h')
  H.eq(has_line('a.txt'), false)
  child.type_keys('<F5>')
  wait(('not (%s).loading'):format(view_expr(root)))
  vim.uv.sleep(200)
  H.eq(has_line('a.txt'), false)
  goto_line('CL 2  Fix parser')
  child.type_keys('l')
  H.eq(has_line('a.txt'), true)
end

T['client view']['r reverts the file under the cursor; view refreshes'] = function()
  open_view()
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  goto_line('b.txt')
  child.type_keys('r')
  wait(
    ([[not vim.tbl_contains(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), 'b.txt')
    and not table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), '\n'):find('b.txt', 1, true)]]):format(
      view_expr(root),
      view_expr(root)
    )
  )
  H.eq(opened()['//depot/b.txt'], nil)
end

T['client view']['V selects rows for multi-file actions (a CL and its files count once)'] = function()
  open_view()
  child.lua([[_G.asked = nil
    require('perforated.ui.prompt').confirm = function(msg) _G.asked = msg; return 2 end]])
  -- the default CL's two files, selected with V
  goto_line('b.txt')
  child.type_keys('V', 'j', 'r')
  wait('_G.asked ~= nil')
  H.eq(child.lua_get('_G.asked'), 'Revert 2 files? Local changes will be lost.')
  H.eq(child.fn.mode(), 'n') -- visual mode left
  -- the CL row and both its files selected: still 2 files
  child.lua('_G.asked = nil')
  goto_line('default')
  child.type_keys('V', 'j', 'j', 'r')
  wait('_G.asked ~= nil')
  H.eq(child.lua_get('_G.asked'), 'Revert 2 files? Local changes will be lost.')
  -- and it really reverts them
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  goto_line('b.txt')
  child.type_keys('V', 'j', 'r')
  wait(
    [[not table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('b.txt', 1, true)]]
  )
  H.eq(has_line('c.txt'), false)
end

T['client view']['M moves marked files to another changelist'] = function()
  open_view()
  child.lua([[vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do if it.change == '2' then return cb(it) end end
  end]])
  goto_line('b.txt')
  child.type_keys('m')
  goto_line('c.txt')
  child.type_keys('m', 'gm')
  H.eq(H.wait(child, 'false', 1500), false)
  local o = opened()
  H.eq(o['//depot/b.txt'], '2')
  H.eq(o['//depot/c.txt'], '2')
end

T['client view']['gm on a changelist moves all its files; the picker offers the others'] = function()
  open_view()
  child.lua([[vim.ui.select = function(items, opts, cb)
    _G.offered = vim.tbl_map(function(it) return it.change end, items)
    _G.title = opts.prompt
    for _, it in ipairs(items) do if it.change == 'default' then return cb(it) end end
  end]])
  goto_line('CL 2  Fix parser')
  child.type_keys('gm')
  wait([[_G.offered ~= nil]])
  H.eq(child.lua_get('_G.offered'), { 'default', 'new' }) -- every other changelist, not CL 2
  H.eq(child.lua_get('_G.title'):find('Move 1 file(s) from CL 2', 1, true) ~= nil, true)
  H.eq(H.wait(child, 'false', 1500), false)
  H.eq(opened()['//depot/a.txt'], 'default')

  -- From the default changelist into a new one (created in the description float).
  child.lua([[vim.ui.select = function(items, _, cb)
    _G.offered = vim.tbl_map(function(it) return it.change end, items)
    for _, it in ipairs(items) do if it.change == 'new' then return cb(it) end end
  end]])
  wait([[(]] .. view_expr(root) .. [[).loading == false]])
  goto_line('default')
  child.type_keys('gm')
  wait([[vim.bo.filetype == 'perforated-description']])
  H.eq(child.lua_get('_G.offered'), { '2', 'new' })
  child.type_keys('Moved here', '<Esc>', '<C-s>')
  H.eq(H.wait(child, 'false', 2000), false)
  local o = opened()
  H.eq(o['//depot/a.txt'], o['//depot/b.txt'])
  H.eq(o['//depot/a.txt'], o['//depot/c.txt'])
  H.neq(o['//depot/a.txt'], 'default')
  H.neq(o['//depot/a.txt'], '2')
end

-- The description save waits for `_G.answer(ok, msg)`: p4 answering late, as from a remote
-- server. `ok == nil` lets the real save run.
local HOLD_SAVE = [[
  _G.saves = 0
  local cls = require('perforated.changelists')
  local real = cls.save_spec
  cls.save_spec = function(ws, text, o, cb)
    _G.saves = _G.saves + 1
    _G.answer = function(ok, msg)
      if ok == nil then
        real(ws, text, o, cb)
      else
        cb(ok, msg)
      end
    end
  end
]]

--- `i` on CL 2, the first line changed: returns the editor float.
local function edit_cl2()
  open_view()
  child.lua(HOLD_SAVE)
  goto_line('CL 2  Fix parser')
  child.type_keys('i')
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('ccFix the parser', '<Esc>')
  return child.api.nvim_get_current_win()
end

T['client view']['description: the float closing during the save is no error'] = function()
  local win = edit_cl2()
  child.cmd('write')
  local footer = child.lua_get(
    ([[table.concat(vim.tbl_map(function(c) return c[1] end, vim.api.nvim_win_get_config(%d).footer), '')]]):format(
      win
    )
  )
  H.neq(footer:find('saving', 1, true), nil)
  child.api.nvim_win_close(win, true) -- e.g. the cursor left it
  child.lua('_G.answer()')
  H.eq(H.wait_message(child, 'CL 2 description saved', 5000), true)
  H.eq(H.messages(child):find('Invalid buffer', 1, true), nil)
  local spec = server:p4({ 'change', '-o', '2' }, { client = 'alice_ws', cwd = root }).stdout
  H.neq(spec:find('\tFix the parser\n', 1, true), nil)
end

T['client view']['description: a failed save after the float closed brings the text back'] = function()
  local win = edit_cl2()
  child.cmd('write')
  child.api.nvim_win_close(win, true)
  child.lua([[_G.answer(false, 'server said no')]])
  wait([[vim.bo.filetype == 'perforated-description']])
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'Fix the parser', 'second line' })
  H.eq(child.bo.modified, true) -- q asks before dropping it
  H.eq(H.wait_message(child, 'server said no', 1000), true)
  -- Saving again works.
  child.cmd('write')
  child.lua('_G.answer()')
  H.eq(H.wait_message(child, 'CL 2 description saved', 5000), true)
  wait([[vim.bo.filetype == 'perforated']])
end

T['client view']['description: one save at a time; discarding during it keeps a failure closed'] = function()
  local win = edit_cl2()
  child.cmd('write')
  child.cmd('write') -- ignored while the first runs
  H.eq(child.lua_get('_G.saves'), 1)
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]]) -- Discard
  child.type_keys('q')
  H.eq(child.api.nvim_win_is_valid(win), false)
  child.lua([[_G.answer(false, 'server said no')]])
  H.eq(H.wait_message(child, 'server said no', 1000), true)
  H.neq(child.bo.filetype, 'perforated-description')
end

T['client view']['the plugin names the buffers you can enter'] = function()
  local function name()
    return child.api.nvim_buf_get_name(0)
  end
  open_view()
  goto_line('CL 2  Fix parser')
  child.type_keys('K')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  H.eq(name(), 'perforated://changelist/2')
  child.type_keys('i')
  wait([[vim.bo.filetype == 'perforated-description']])
  H.eq(name(), 'perforated://description/2')
  child.type_keys('q') -- back to the changelist
  wait([[vim.bo.filetype == 'perforated-changelist']])
  H.eq(name(), 'perforated://changelist/2')
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  child.type_keys('?')
  wait([[vim.api.nvim_win_get_config(0).relative ~= '']])
  H.eq(name(), 'perforated://help/Perforce')
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  child.cmd('P4 jobs')
  H.eq(name(), 'perforated://jobs')
  child.type_keys('q')
  child.lua([[require('perforated.ui.prompt').input({ prompt = 'Name:' }, function() end)]])
  H.eq(name(), 'perforated://input')
  child.type_keys('<Esc>', '<Esc>')
  -- A name in use gets a number, rather than no name.
  H.eq(
    child.lua_get([[(function()
      local bufname, out = require('perforated.ui.bufname'), {}
      for i = 1, 2 do
        local b = vim.api.nvim_create_buf(false, true)
        bufname.set(b, 'same')
        out[i] = vim.api.nvim_buf_get_name(b)
      end
      return out
    end)()]]),
    { 'perforated://same', 'perforated://same (2)' }
  )
end

T['client view']['K popup: i edits the description in place, then comes back'] = function()
  open_view()
  goto_line('CL 2  Fix parser')
  child.type_keys('K')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  local win = child.api.nvim_get_current_win()
  child.type_keys('i') -- as in the client view
  wait([[vim.bo.filetype == 'perforated-description']])
  H.eq(child.api.nvim_get_current_win(), win) -- the same popup, now in edit mode
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'Fix parser', 'second line' })
  child.type_keys('ccFix the parser', '<Esc>', '<C-s>')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('Fix the parser', 1, true) ~= nil]]
  )
  local spec = server:p4({ 'change', '-o', '2' }, { client = 'alice_ws', cwd = root }).stdout
  H.neq(spec:find('\tFix the parser\n\tsecond line', 1, true), nil)
  -- q in edit mode (unmodified) goes back to the popup too; q there closes it.
  child.type_keys('C') -- the old key still works
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
end

T['client view']['D shows "Opening diff view…" until the tab is open'] = function()
  H.write(root .. '/b.txt', 'b2\n')
  open_view()
  child.lua([[
    local toast = require('perforated.ui.toast')
    local busy = toast.busy
    _G.busy = {}
    toast.busy = function(msg)
      table.insert(_G.busy, msg)
      return busy(msg)
    end
  ]])
  goto_line('default')
  child.type_keys('D')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  H.eq(child.lua_get('_G.busy'), { 'Opening diff view…' })
  H.eq(child.lua_get([[#require('perforated.ui.toast').visible()]]), 0)
end

T['client view']['d on a file not loaded yet opens the diff without waiting for its fstat'] = function()
  -- Wrap p4 so a buffer's own status query (`fstat -T …`, not the view's `fstat -Ro`) takes 2 s.
  local wrapper = server.dir .. '/slow-p4'
  H.write(
    wrapper,
    ('#!/bin/sh\ncase "$*" in *"fstat -T"*) sleep 2;; esac\nexec %s "$@"\n'):format(P.p4)
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  open_view()
  child.lua(
    'vim.g.perforated = vim.tbl_extend("force", vim.g.perforated, { p4 = ... })',
    { wrapper }
  )
  child.lua([[require('perforated.config').reload()]])
  H.write(root .. '/b.txt', 'b2\n')
  goto_line('b.txt')
  local tabs = #child.api.nvim_list_tabpages()
  -- The key runs to completion here: a blocking wait inside it shows as its duration.
  local ms = child.lua([[local t = vim.uv.hrtime()
    vim.api.nvim_feedkeys('d', 'x', false)
    return (vim.uv.hrtime() - t) / 1e6]])
  H.eq(ms < 500, true)
  wait(('#vim.api.nvim_list_tabpages() == %d'):format(tabs + 1), 5000)
  H.eq(child.lua_get([[vim.fs.basename(vim.api.nvim_buf_get_name(0))]]), 'b.txt')
end

T['client view']['d waits for a buffer attached later without blocking; gives up after a while'] = function()
  H.write(root .. '/b.txt', 'b2\n')
  open_view()
  -- Attaching late, as for a workspace known only from the environment (waits for p4 info).
  child.lua([[
    local act = require('perforated.core.activation')
    local attach = act.attach
    act.attach = function(buf, path, found)
      if _G.never then return end
      vim.defer_fn(function() attach(buf, path, found) end, 300)
    end
  ]])
  goto_line('b.txt')
  local tabs = #child.api.nvim_list_tabpages()
  local ms = child.lua([[local t = vim.uv.hrtime()
    vim.api.nvim_feedkeys('d', 'x', false)
    return (vim.uv.hrtime() - t) / 1e6]])
  H.eq(ms < 200, true)
  wait(('#vim.api.nvim_list_tabpages() == %d'):format(tabs + 1), 5000)
  -- Never attached: after DIFF_WAIT_MS it says why and the busy indicator goes.
  child.cmd('tabclose')
  child.lua([[_G.never = true; require('perforated.views.client').DIFF_WAIT_MS = 200]])
  goto_line('c.txt')
  child.type_keys('d')
  H.eq(H.wait_message(child, 'status not known yet'), true)
  H.eq(#child.api.nvim_list_tabpages(), tabs)
  H.eq(
    child.lua_get(
      [[vim.tbl_map(function(t) return t.title end, require('perforated.ui.toast').visible())]]
    ),
    { 'Perforce: warning' } -- the message above; "Opening diff view…" is gone
  )
end

T['client view']['marks inside a collapsed changelist still apply'] = function()
  open_view()
  child.lua([[vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do if it.change == '2' then return cb(it) end end
  end]])
  goto_line('b.txt')
  child.type_keys('m', 'h') -- mark, then collapse the default CL (the cursor lands on it)
  H.eq(has_line('b.txt'), false)
  -- gm (a file action) runs on the hidden marked file, not on the changelist under the cursor.
  child.type_keys('gm')
  H.eq(H.wait(child, 'false', 1500), false)
  local o = opened()
  H.eq(o['//depot/b.txt'], '2')
  H.eq(o['//depot/c.txt'], 'default')
end

T['client view'][':P4 from another tab reuses the view; changes made there refresh it'] = function()
  open_view()
  child.cmd('tabprev')
  child.cmd('P4')
  H.eq(#child.api.nvim_list_tabpages(), 2)
  H.eq(child.api.nvim_get_current_buf(), child.lua_get(view_expr(root) .. '.buf'))
  child.cmd('tabprev')
  child.lua(
    ("require('perforated.checkout').revert(require('perforated').workspace(), { %q })"):format(
      root .. '/b.txt'
    )
  )
  wait(
    ('not table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("b.txt", 1, true)'):format(
      view_expr(root)
    )
  )
end

T['client view']['the footer follows the view buffer, not its window'] = function()
  open_view()
  local floats = [[#vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= ''
  end, vim.api.nvim_tabpage_list_wins(0))]]
  H.eq(child.lua_get(floats), 1)
  child.cmd('buffer ' .. root .. '/d.txt')
  H.eq(child.lua_get(floats), 0)
  child.cmd('doautocmd VimResized') -- used to fail: the footer outlived its buffer
  child.cmd('P4')
  wait(floats .. ' == 1')
end

T['client view']['c creates a changelist from the description editor'] = function()
  open_view()
  child.type_keys('c')
  child.type_keys('Brand new work', '<C-s>')
  wait([[require('perforated').workspace() == nil or true]])
  H.eq(H.wait(child, 'false', 1500), false)
  local out =
    server:p4({ '-ztag', 'changes', '-s', 'pending' }, { client = 'alice_ws', cwd = root }).stdout
  H.expect.no_equality(out:find('Brand new work', 1, true), nil)
  wait(
    ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("Brand new work", 1, true) ~= nil'):format(
      view_expr(root)
    )
  )
end

T['client view']['i edits a pending description; only the Description field changes'] = function()
  open_view()
  goto_line('CL 2  Fix parser')
  child.type_keys('i')
  wait([[vim.bo.filetype == 'perforated-description']])
  H.eq(child.api.nvim_buf_get_lines(0, 0, -1, false), { 'Fix parser', 'second line' })
  child.type_keys('ggA', ' (edited)', '<Esc>', ':w<CR>')
  wait([[vim.bo.filetype ~= 'perforated-description']])
  local spec = server:p4({ 'change', '-o', '2' }, { client = 'alice_ws', cwd = root }).stdout
  H.expect.no_equality(spec:find('Fix parser (edited)', 1, true), nil)
  H.expect.no_equality(spec:find('second line', 1, true), nil)
  H.expect.no_equality(spec:find('//depot/a.txt', 1, true), nil) -- files untouched
end

T['client view']['i on a submitted CL updates it with -u'] = function()
  open_view()
  goto_line('initial import')
  child.type_keys('i')
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('ggA', ' v2', '<Esc>', '<C-s>')
  wait([[vim.bo.filetype ~= 'perforated-description']])
  local out =
    server:p4({ '-ztag', 'describe', '-s', '1' }, { client = 'alice_ws', cwd = root }).stdout
  H.expect.no_equality(out:find('initial import v2', 1, true), nil)
  -- The view shows it without <F5>: its row in Recent submitted, and the Sync CL line (CL 1).
  local function shown()
    local n = 0
    for _, l in ipairs(lines()) do
      if l:find('initial import v2', 1, true) then
        n = n + 1
      end
    end
    return n
  end
  H.wait(child, 'false', 1500)
  H.eq(shown(), 2)
end

T['client view']['i is not offered on the default changelist'] = function()
  open_view()
  goto_line('default')
  child.type_keys('i')
  H.eq(child.bo.filetype, 'perforated')
  H.eq(H.wait_message(child, 'does not apply here'), true)
end

T['client view']['d on a shelved file diffs base vs shelf'] = function()
  open_view()
  goto_line('Shelved (1)')
  child.type_keys('l')
  goto_line('//depot/a.txt')
  child.type_keys('d')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  local names = child.lua_get(
    [[vim.tbl_map(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) end, vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == '' end, vim.api.nvim_tabpage_list_wins(0)))]] -- (not the floats: a "Loading …" note)
  )
  table.sort(names)
  H.eq(names, { 'perforated:////depot/a.txt#1', 'perforated:////depot/a.txt@=2' })
end

local FLOAT_LINES = [[(function()
  local w = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(w).relative == '' then return nil end
  return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)
end)()]]

T['client view']['K shows the full description, opened and shelved files'] = function()
  open_view()
  goto_line('CL 2  Fix parser')
  child.type_keys('K')
  wait(FLOAT_LINES .. ' ~= nil')
  local text = table.concat(child.lua_get(FLOAT_LINES), '\n')
  H.expect.no_equality(text:find('second line', 1, true), nil) -- full description
  H.expect.no_equality(text:find('Files (1)', 1, true), nil)
  H.expect.no_equality(text:find('Shelved (1)', 1, true), nil)
  H.expect.no_equality(text:find('//depot/a.txt', 1, true), nil)
  child.type_keys('q')
  H.eq(child.lua_get(FLOAT_LINES), vim.NIL)
end

T['client view']['layout: 4 columns per level; the shelf lines up with the files'] = function()
  open_view()
  local function line_of(text)
    return lines()[goto_line(text)]
  end
  H.eq(line_of('Pending'):match('^▼ Pending') ~= nil, true)
  H.eq(line_of('CL 2  Fix parser'):match('^    ▼ CL 2') ~= nil, true)
  -- files at depth 2 start at column 8 (the ● marker column), and so does the shelf's triangle
  H.eq(line_of('a.txt  #1/#1'):match('^        ● edit') ~= nil, true)
  H.eq(line_of('b.txt'):match('^          edit') ~= nil, true) -- blank marker
  H.eq(line_of('Shelved (1)'):match('^        ▶ ') ~= nil, true)
  child.type_keys('l')
  H.eq(line_of('//depot/a.txt'):match('^            edit') ~= nil, true)
  H.eq(line_of('CL 1  20'):match('^    ▶ CL 1') ~= nil, true) -- expands into its files
end

T['client view']['a recent submitted CL expands into its files; d diffs one; it stays open across a refresh'] = function()
  open_view()
  goto_line('▶ CL 1') -- (not the Sync CL line, which shows the same description)
  H.eq(has_line('//depot/d.txt'), false)
  child.type_keys('l')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('//depot/d.txt#1', 1, true) ~= nil]]
  )
  goto_line('//depot/d.txt#1')
  H.neq(child.api.nvim_get_current_line():find('add', 1, true), nil)
  child.type_keys('d') -- an add: the left side is empty
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  child.cmd('tabclose')
  wait([[vim.bo.filetype == 'perforated']])
  -- Still expanded after a refresh.
  child.type_keys('<F5>')
  wait(('not (%s).loading'):format(view_expr(root)))
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('//depot/d.txt#1', 1, true) ~= nil]]
  )
end

T['client view']['labels, fold triangles, shelved colour and CL-only yank'] = function()
  open_view()
  H.eq(has_line('▼ '), true)
  H.eq(has_line('▶ '), true) -- the collapsed shelf
  local ids = function()
    return child.lua_get(
      [[vim.tbl_map(function(a) return a.desc end,
      require('perforated.ui.keys').valid(]]
        .. view_expr(root)
        .. [[.actions, ]]
        .. view_expr(root)
        .. [[.tree:node_at()))]]
    )
  end
  goto_line('b.txt')
  H.eq(vim.tbl_contains(ids(), 'Diff against have revision'), true)
  H.eq(vim.tbl_contains(ids(), 'Sync to latest revision'), false) -- b.txt isn't stale
  H.eq(vim.tbl_contains(ids(), 'Revert if unchanged'), true)
  H.eq(vim.tbl_contains(ids(), 'Sync workspace'), true)
  H.eq(vim.tbl_contains(ids(), 'Copy CL number'), false)
  goto_line('Shelved (1)')
  child.type_keys('l')
  goto_line('//depot/a.txt')
  H.eq(vim.tbl_contains(ids(), 'Diff shelved vs base revision'), true)
  H.eq(vim.tbl_contains(ids(), 'Diff against have revision'), false)
  goto_line('CL 2  Fix parser')
  H.eq(vim.tbl_contains(ids(), 'Revert unchanged files'), true)
  H.eq(vim.tbl_contains(ids(), 'Sync to latest revision'), false) -- a.txt isn't stale
  goto_line('default')
  H.eq(vim.tbl_contains(ids(), 'Sync to latest revision'), true) -- c.txt is
  goto_line('CL 2  Fix parser')
  child.type_keys('y')
  H.eq(child.fn.getreg('"'), '2')
  H.eq(child.fn.maparg('.', 'n') ~= '', true)
  H.eq(child.fn.maparg('<Space>', 'n'), '')
end

--- Labels of the `.` menu for the line containing `text` ('-' for a separator).
local function menu_labels(text)
  goto_line(text)
  local v = view_expr(root)
  return child.lua_get(
    ([[vim.tbl_map(function(i) return i.separator and '-' or i.label end,
      require('perforated.ui.keys').menu_items(%s.actions, %s.tree:node_at(), %s.menu_layout))]]):format(
      v,
      v,
      v
    )
  )
end

--- Label → Ctrl hint of the `.` menu for the line containing `text`.
local function menu_hints(text)
  goto_line(text)
  local v = view_expr(root)
  return child.lua_get(([[(function()
    local out = {}
    for _, i in ipairs(require('perforated.ui.keys').menu_items(%s.actions, %s.tree:node_at(), %s.menu_layout)) do
      if i.label then out[i.label] = i.hint end
    end
    return out
  end)()]]):format(v, v, v))
end

T['client view']['changelist menu: fixed order, groups, only what applies'] = function()
  server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = 'Change: new\nDescription:\n\tEmpty one\n',
  })
  open_view()
  H.eq(menu_labels('CL 2  Fix parser'), {
    'Submit…',
    '-',
    'View changelist',
    'Diff all files',
    'Edit description',
    'Copy CL number',
    'Copy Swarm URL',
    'Send to quickfix',
    'Delete changelist', -- with files too (it asks what happens to them)
    '-',
    'Revert unchanged files',
    'Revert files',
    'Move all files to another changelist',
    '-',
    'Shelve files',
    'Unshelve files',
    'Delete shelved files',
    '-',
    'Create new changelist',
    'Sync entire workspace',
    'Switch client',
  })
  -- default: stale c.txt → get latest; no CL number, description, shelf or Swarm
  H.eq(menu_labels('default'), {
    'Submit…',
    '-',
    'View changelist',
    'Diff all files',
    'Send to quickfix',
    'Sync to latest revision',
    '-',
    'Revert unchanged files',
    'Revert files',
    'Move all files to another changelist',
    '-',
    'Shelve files', -- into a new changelist (ops.shelve_default)
    '-',
    'Create new changelist',
    'Sync entire workspace',
    'Switch client',
  })
  -- describe stays on `gd`, in no menu of the view (submitted rows included)
  local sub = menu_labels('initial import')
  H.eq(vim.tbl_contains(sub, 'View changelist'), true) -- really a submitted row
  H.eq(vim.tbl_contains(sub, 'Describe changelist'), false)
  H.eq(child.lua_get([[vim.fn.maparg('gd', 'n', false, true).buffer]]), 1)
  -- an empty CL can be deleted; one with files can't
  local empty = menu_labels('Empty one')
  H.eq(vim.tbl_contains(empty, 'Delete changelist'), true)
  H.eq(vim.tbl_contains(empty, 'Submit…'), false)
  H.eq(empty[1], 'View changelist') -- no leading separator
  -- `.` draws the groups with rules, and the keys still choose
  goto_line('CL 2  Fix parser')
  child.type_keys('.')
  local menu = [[(function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      local b = vim.api.nvim_win_get_buf(w)
      if vim.api.nvim_win_get_config(w).relative ~= '' and vim.api.nvim_buf_get_lines(b, 0, 1, false)[1]:find('Submit') then
        return vim.api.nvim_buf_get_lines(b, 0, -1, false)
      end
    end
  end)()]]
  wait(menu .. ' ~= nil')
  local shown = child.lua_get(menu)
  H.eq(shown[1]:match('^%s+P%s+Submit…%s+Ctrl%+S$') ~= nil, true)
  -- Ctrl shortcuts sit in one right-hand column, without parentheses
  local cols = {}
  for _, l in ipairs(shown) do
    local col = l:find('Ctrl+', 1, true)
    if col then
      cols[vim.fn.strdisplaywidth(l:sub(1, col - 1))] = true
    end
    H.eq(l:find('(Ctrl', 1, true), nil)
  end
  H.eq(vim.tbl_count(cols), 1)
  H.eq(#shown[2] > 0 and shown[2]:gsub('─', '') == '', true)
  child.type_keys('K')
  wait(FLOAT_LINES .. ' ~= nil')
  H.expect.no_equality(
    table.concat(child.lua_get(FLOAT_LINES), '\n'):find('second line', 1, true),
    nil
  )
end

T['client view']['dd deletes an empty changelist; d still diffs files at once'] = function()
  local out = server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = 'Change: new\nDescription:\n\tscratch\n' }
  ).stdout
  local cl = out:match('Change (%d+) created')
  open_view()
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  -- d then another key on a changelist: nothing happens.
  goto_line('CL ' .. cl)
  child.type_keys('d', 'j')
  vim.uv.sleep(300)
  H.eq(has_line('scratch'), true)
  goto_line('CL ' .. cl)
  child.type_keys('d', 'd')
  wait(
    ('not table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("scratch", 1, true)'):format(
      view_expr(root)
    )
  )
  H.eq(
    server:p4({ 'changes', '-s', 'pending' }, { cwd = root }).stdout:find('scratch', 1, true),
    nil
  )
  -- On a file a single d diffs, without waiting for a second key.
  H.write(root .. '/b.txt', 'b2\n')
  -- (The delete refreshes the view, which redraws the rows: settle on b.txt first.)
  wait(('not (%s).loading'):format(view_expr(root)))
  vim.uv.sleep(300)
  goto_line('b.txt')
  child.type_keys('d')
  -- (Let the child take the key before waiting inside it: vim.wait doesn't process typeahead.)
  vim.uv.sleep(200)
  wait([[#vim.api.nvim_list_tabpages() == 3]])
end

T['client view']['Q/gQ are keys everywhere but only on a changelist menu; the shelved-file menu'] = function()
  open_view()
  H.eq(vim.tbl_contains(menu_labels('Needs attention'), 'Send to quickfix'), false)
  H.eq(vim.tbl_contains(menu_labels('b.txt'), 'Send to location list'), false)
  goto_line('Needs attention')
  child.type_keys('Q') -- still a shortcut
  wait([[#vim.fn.getqflist() > 0]])
  child.cmd('cclose')
  goto_line('Shelved (1)')
  child.type_keys('l')
  H.eq(menu_labels('//depot/a.txt'), {
    'Diff shelved vs base revision',
    'Diff shelved vs workspace file',
    '-',
    'Unshelve file',
    'Delete shelved file',
    '-',
    'File history',
    'Time-lapse view',
    '-',
    'Mark / unmark',
    '-',
    'Create new changelist',
    'Sync entire workspace',
    'Switch client',
  })
end

T['client view']['gr reverts an unchanged file; gh opens its history'] = function()
  open_view()
  goto_line('b.txt') -- opened, unchanged
  child.type_keys('gr')
  wait(
    ('not table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("b.txt", 1, true)'):format(
      view_expr(root)
    )
  )
  H.eq(opened()['//depot/b.txt'], nil)
  goto_line('a.txt')
  child.type_keys('gh')
  wait([[vim.api.nvim_buf_get_name(0):find('perforated://history/', 1, true) ~= nil]])
end

T['client view']['submitted changelist and file menus; o, K and gD on a file'] = function()
  open_view()
  H.eq(menu_labels('▶ CL 1'), {
    'View changelist',
    'Copy CL number',
    '-',
    'Diff all files',
    'Integrate into this workspace',
    'Edit description',
    'Sync workspace to this CL',
    'Copy Swarm URL',
    '-',
    'All my submitted changelists',
    'Sync entire workspace',
    'Switch client',
  })
  goto_line('▶ CL 1')
  child.type_keys('l')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('//depot/d.txt#1', 1, true) ~= nil]]
  )
  H.eq(menu_labels('//depot/d.txt#1'), {
    'Open',
    '-',
    'File history',
    'Time-lapse view',
    'Diff against previous revision',
    'Diff against revision…',
    '-',
    'View changelist',
  })
  -- o: that revision, read-only, in a tab
  goto_line('//depot/d.txt#1')
  child.type_keys('o')
  wait([[vim.api.nvim_buf_get_name(0) == 'perforated:////depot/d.txt#1']])
  child.cmd('tabclose')
  wait([[vim.bo.filetype == 'perforated']])
  -- K: the file's changelist
  goto_line('//depot/d.txt#1')
  child.type_keys('K')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  H.neq(
    table.concat(child.api.nvim_buf_get_lines(0, 0, 1, false)):find('CL 1 · submitted', 1, true),
    nil
  )
  child.type_keys('q')
  -- gD: pick a revision from the file's history, then diff. d.txt has only #1, marked
  -- "(this one)"; diffing it with itself says so instead of opening a tab.
  child.lua([[vim.ui.select = function(items, opts, cb)
      _G.offered = vim.tbl_map(opts.format_item, items)
      cb(items[1])
    end
    require('perforated.config').set({ picker = 'select' })]])
  wait([[vim.bo.filetype == 'perforated']])
  goto_line('//depot/d.txt#1')
  child.type_keys('gD')
  wait([[_G.offered ~= nil]])
  H.neq(child.lua_get('_G.offered[1]'):find('(this one)', 1, true), nil)
  H.eq(H.wait_message(child, 'identical'), true)
end

T['client view']['file menu: fixed order, groups, only what applies'] = function()
  open_view()
  local tail = {
    '-',
    'Diff against have revision',
    'Diff against revision…',
    '-',
    'File history',
    'Annotate',
    'Time-lapse view',
    '-',
    'Mark / unmark',
    '-',
    'Create new changelist',
    'Sync entire workspace',
    'Switch client',
  }
  local function with_tail(head)
    return vim.list_extend(head, tail)
  end
  -- b.txt: default CL (shelved via a new changelist), not stale (no get latest)
  H.eq(
    menu_labels('b.txt'),
    with_tail({
      'Open file',
      'Sync to revision…',
      '-',
      'Revert if unchanged',
      'Revert',
      'Move to another changelist',
      'Shelve',
    })
  )
  -- c.txt is stale; a.txt (CL 2) can be shelved
  H.eq(
    vim.list_slice(menu_labels('c.txt'), 1, 3),
    { 'Open file', 'Sync to latest revision', 'Sync to revision…' }
  )
  H.eq(vim.tbl_contains(menu_labels('a.txt'), 'Shelve'), true)
  H.eq(vim.tbl_contains(menu_labels('c.txt'), 'Resolve'), false) -- stale, not unresolved
  -- Resolve: only on an unresolved file, next to revert (as on a changelist)
  server:p4({ 'sync', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  child.type_keys('<F5>')
  wait(
    ([[vim.iter((%s).data.opened or {}):any(function(f) return f.unresolved ~= nil end)]]):format(
      view_expr(root)
    )
  )
  goto_line('Pending')
  local labels = menu_labels('c.txt')
  local at
  for i, l in ipairs(labels) do
    if l == 'Resolve' then
      at = i
    end
  end
  H.neq(at, nil)
  H.eq(
    vim.list_slice(labels, at - 1, at + 1),
    { 'Revert', 'Resolve', 'Move to another changelist' }
  )
end

--- An undo file Neovim can't read for a workspace file (loading the file then raises E823).
local function damage_undo(rel)
  child.o.undodir = root .. '/.undo'
  child.o.undofile = true
  child.fn.mkdir(root .. '/.undo', 'p')
  H.write(child.fn.undofile(root .. '/' .. rel), 'garbage')
end

-- Neovim loads a file whose undo file is damaged, but raises an error: `d` stopped there with a
-- traceback (and worked the second time, the file being loaded by then).
T['client view']['d and D open a file whose undo file is damaged, with a warning'] = function()
  damage_undo('a.txt')
  damage_undo('b.txt')
  damage_undo('c.txt')
  open_view()
  goto_line('a.txt')
  child.type_keys('d')
  wait(
    [[vim.wo.diff and #vim.tbl_filter(function(w) return vim.wo[w].diff end, vim.api.nvim_tabpage_list_wins(0)) == 2]]
  )
  H.eq(H.wait_message(child, 'a.txt: E823: Not an undo file'), true)
  H.eq(H.wait_message(child, 'delete it to stop this error'), true)
  -- (on screen: in the diff's tab, not left behind in the view's)
  wait([[vim.iter(vim.api.nvim_tabpage_list_wins(0)):any(function(w)
    local b = vim.api.nvim_win_get_buf(w)
    return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false)):find('E823', 1, true) ~= nil
  end)]])
  H.eq(child.cmd_capture('messages'):find('traceback', 1, true), nil)
  child.cmd('tabclose')
  H.write(root .. '/b.txt', 'b2\n')
  H.write(root .. '/c.txt', 'c-mine\n')
  goto_line('default')
  child.type_keys('D')
  wait([[vim.fn.bufloaded(vim.fn.bufnr('b.txt')) == 1]])
  H.eq(H.wait_message(child, 'b.txt: E823: Not an undo file'), true)
  wait('vim.fn.tabpagenr("$") > 1')
  H.eq(child.cmd_capture('messages'):find('traceback', 1, true), nil)
end

T['client view']['o opens a file whose undo file is damaged; a real failure is still raised'] = function()
  damage_undo('b.txt')
  open_view()
  goto_line('b.txt')
  child.type_keys('o')
  wait([[vim.api.nvim_buf_get_name(0):match('b.txt$') ~= nil]])
  H.eq(H.wait_message(child, 'b.txt: E823: Not an undo file'), true)
  H.eq(child.cmd_capture('messages'):find('traceback', 1, true), nil)
  child.cmd('enew | set nohidden')
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'unsaved' })
  local r = child.lua(
    [[return { pcall(require('perforated.load').open, 'edit', ...) }]],
    { root .. '/c.txt' }
  )
  H.eq(r[1], false)
  H.neq(r[2]:find('E37', 1, true), nil)
end

T['client view']['g@ syncs a file to a picked revision; gD diffs against one'] = function()
  open_view()
  child.lua([[
    require('perforated.picker').pick = function(spec)
      _G.picked = vim.tbl_map(spec.format, spec.items)
      _G.title = spec.title
      spec.on_choice({ spec.items[#spec.items] }) -- the oldest: #1
    end
    require('perforated.ui.prompt').confirm = function(msg) _G.asked = msg; return 1 end
  ]])
  goto_line('c.txt')
  child.type_keys('g@')
  wait('_G.asked ~= nil')
  H.eq(child.lua_get('_G.title'), 'Sync c.txt to')
  local picked = child.lua_get('_G.picked')
  H.eq(#picked, 2)
  H.eq(picked[1]:match('^#2 ') ~= nil, true)
  H.eq(picked[2]:find('(have)', 1, true) ~= nil, true) -- c.txt has #1, head is #2
  H.eq(child.lua_get('_G.asked'):find('c.txt#1', 1, true) ~= nil, true)
  child.lua('_G.picked = nil')
  goto_line('a.txt')
  child.type_keys('gD')
  wait('_G.picked ~= nil')
  H.eq(child.lua_get('_G.title'), 'Diff a.txt against')
  wait([[vim.iter(vim.api.nvim_tabpage_list_wins(0)):any(function(w)
    return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):find('a.txt#1', 1, true) ~= nil
  end)]])
end

T['client view']['action menu: a click chooses an item; a click outside cancels'] = function()
  child.o.mouse = 'a'
  open_view()
  -- Click the screen cell of the menu row containing `text` (or `row, col` when given).
  local function click(text, row, col)
    if text then
      row, col = unpack(child.lua_get(([[(function()
        for _, w in ipairs(vim.api.nvim_list_wins()) do
          local b = vim.api.nvim_win_get_buf(w)
          if vim.api.nvim_win_get_config(w).relative ~= '' then
            for i, l in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
              if l:find(%q, 1, true) then
                local p = vim.fn.screenpos(w, i, 3)
                return { p.row, p.col }
              end
            end
          end
        end
      end)()]]):format(text)))
    end
    child.api.nvim_input_mouse('left', 'press', '', 0, row - 1, col - 1)
    child.api.nvim_input_mouse('left', 'release', '', 0, row - 1, col - 1)
  end
  local menu_open = [[require('perforated.ui.float').active ~= nil]]
  goto_line('CL 2  Fix parser')
  child.type_keys('.')
  wait(menu_open)
  click('View changelist')
  wait(FLOAT_LINES .. ' ~= nil') -- the K popup
  H.expect.no_equality(
    table.concat(child.lua_get(FLOAT_LINES), '\n'):find('second line', 1, true),
    nil
  )
  child.type_keys('q')
  -- outside the menu: closes it, runs nothing
  goto_line('CL 2  Fix parser')
  child.type_keys('.')
  wait(menu_open)
  click(nil, child.o.lines - 2, child.o.columns - 2)
  wait('not (' .. menu_open .. ')')
  H.eq(child.lua_get(FLOAT_LINES), vim.NIL)
end

T['client view']['action menu: j/k, arrows or the pointer highlight an item; <CR> runs it'] = function()
  child.o.mouse = 'a'
  open_view()
  local sel = [[require('perforated.ui.float').selected]]
  goto_line('CL 2  Fix parser')
  child.type_keys('.')
  wait([[require('perforated.ui.float').active ~= nil]])
  H.eq(child.lua_get(sel), 'Submit…') -- no <CR> default: the first item
  H.eq(child.o.mousemoveevent, true) -- only while the menu is open
  child.type_keys('j') -- skips the separator
  H.eq(child.lua_get(sel), 'View changelist')
  child.type_keys('<Down>', '<Down>')
  H.eq(child.lua_get(sel), 'Edit description')
  child.type_keys('k')
  H.eq(child.lua_get(sel), 'Diff all files')
  child.type_keys('k', 'k', 'k', 'k') -- stops at the top
  H.eq(child.lua_get(sel), 'Submit…')
  -- the mouse pointer highlights what it is over
  local function screen_of(text)
    return child.lua_get(([[(function()
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative ~= '' then
          for i, l in ipairs(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)) do
            if l:find(%q, 1, true) then return vim.fn.screenpos(w, i, 4) end
          end
        end
      end
    end)()]]):format(text))
  end
  -- The pointer moves over 'View changelist'. A terminal reports movement only by updating the
  -- mouse position (getcharstr() never returns <MouseMove>), which the menu polls while open;
  -- headless Neovim has no pointer, so the test moves the position itself.
  local p = screen_of('View changelist')
  child.lua(([[
    local getmouse = vim.fn.getmousepos
    vim.fn.getmousepos = function() return { screenrow = %d, screencol = %d } end
    _G.restore = function() vim.fn.getmousepos = getmouse end
  ]]):format(p.row, p.col))
  wait(sel .. " == 'View changelist'") -- no key pressed
  child.lua('_G.restore()')
  child.type_keys('<CR>')
  wait(FLOAT_LINES .. ' ~= nil') -- the K popup
  H.expect.no_equality(
    table.concat(child.lua_get(FLOAT_LINES), '\n'):find('second line', 1, true),
    nil
  )
  H.eq(child.o.mousemoveevent, false) -- restored
  child.type_keys('q')
  -- a confirmation starts on its default, so <CR> alone still means the default
  child.lua([[vim.schedule(function()
    _G.r = require('perforated.ui.prompt').confirm('Sure?', '&Yes\n&No', 2)
  end)]])
  wait([[require('perforated.ui.float').active ~= nil]])
  H.eq(child.lua_get(sel), 'No  (<CR>)')
  child.type_keys('k', '<CR>')
  wait('_G.r == 1')
end

T['client view']['right-click opens the menu of the clicked line, not the cursor line'] = function()
  child.o.mouse = 'a'
  open_view()
  goto_line('Pending') -- the cursor stays here
  local row = goto_line('CL 2  Fix parser')
  goto_line('Pending')
  local pos = child.fn.screenpos(child.api.nvim_get_current_win(), row, 7)
  child.api.nvim_input_mouse('right', 'press', '', 0, pos.row - 1, pos.col - 1)
  wait([[require('perforated.ui.float').active ~= nil]])
  local menu = child.lua_get([[(function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= '' then
        local l = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)
        if l[1] and l[1]:find('Submit', 1, true) then return l end
      end
    end
  end)()]])
  H.neq(menu, vim.NIL) -- the changelist's menu (starts with Submit…)
  H.eq(child.api.nvim_win_get_cursor(0)[1], row)
  -- right-clicking another line while the menu is open replaces it with that line's menu
  local brow
  for i, l in ipairs(lines()) do
    if l:find('b.txt', 1, true) then
      brow = i
      break
    end
  end
  local bpos = child.fn.screenpos(child.api.nvim_get_current_win(), brow, 12)
  child.api.nvim_input_mouse('right', 'press', '', 0, bpos.row - 1, bpos.col - 1)
  wait(
    ([[vim.api.nvim_win_get_cursor(0)[1] == %d and require('perforated.ui.float').active ~= nil]]):format(
      brow
    )
  )
  local first = child.lua_get([[(function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= '' then
        local l = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, 1, false)[1]
        if l and l:find('Open file', 1, true) then return l end
      end
    end
  end)()]])
  H.neq(first, vim.NIL) -- the file's menu (starts with Open file)
  child.type_keys('<Esc>')
end

T['client view']['a changelist resolves only with unresolved files; S, g<Del> act on its shelf'] = function()
  open_view()
  H.eq(vim.tbl_contains(menu_labels('CL 2  Fix parser'), 'Resolve'), false)
  child.lua(
    [[require('perforated.ops').unshelve = function(_, cl, files) _G.unsh = { cl, files } end
    require('perforated.ops').delete_shelved = function(_, cl, files) _G.del = { cl, files } end]]
  )
  goto_line('CL 2  Fix parser')
  child.type_keys('S')
  H.eq(child.lua_get('_G.unsh'), { '2' })
  child.type_keys('g', '<Del>')
  H.eq(child.lua_get('_G.del'), { '2' })
end

T['client view']['w diffs shelved vs workspace: one file, or the whole shelf in a tab'] = function()
  open_view()
  goto_line('Shelved (1)')
  child.type_keys('l')
  H.write(root .. '/a.txt', 'a3\n') -- differ from the shelved a2
  goto_line('//depot/a.txt')
  child.type_keys('w')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  local names = child.lua_get(
    [[vim.tbl_map(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) end, vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == '' end, vim.api.nvim_tabpage_list_wins(0)))]] -- (not the floats: a "Loading …" note)
  )
  table.sort(names)
  H.eq(names, { root .. '/a.txt', 'perforated:////depot/a.txt@=2' })
  child.cmd('tabclose')
  wait([[vim.bo.filetype == 'perforated']])
  goto_line('Shelved (1)')
  child.type_keys('w') -- the whole shelf: a diff tab (panel + pair)
  wait(
    [[#vim.api.nvim_list_tabpages() == 3 and require("perforated.views.base").normal_wins(0) == 3]]
  )
  wait(
    [[vim.tbl_contains(vim.tbl_map(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) end, vim.api.nvim_tabpage_list_wins(0)), 'perforated:////depot/a.txt@=2')]]
  )
  H.neq(
    table
      .concat(
        child.lua_get(
          [[vim.tbl_map(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) end, vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative == '' end, vim.api.nvim_tabpage_list_wins(0)))]] -- (not the floats: a "Loading …" note)
        ),
        ' '
      )
      :find(root .. '/a.txt', 1, true),
    nil
  )
end

T['client view']['shelf vs workspace lists opened files that are not in the shelf'] = function()
  open_view()
  -- The shelf holds a.txt (a2); b.txt and c.txt are opened in the default changelist.
  H.write(root .. '/a.txt', 'a3\n')
  goto_line('Shelved (1)')
  child.type_keys('w')
  wait(
    [[#vim.api.nvim_list_tabpages() == 3 and require("perforated.views.base").normal_wins(0) == 3]]
  )
  local text = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  local section = text:find('Not in Shelf (2):', 1, true)
  H.neq(section, nil)
  H.eq(text:find('a.txt', 1, true) < section, true) -- diffed
  H.eq(text:find('b.txt', 1, true) > section, true) -- listed only
  H.eq(text:find('c.txt', 1, true) > section, true)
  H.eq(child.api.nvim_win_get_cursor(0)[1], 3)
  child.type_keys('G') -- the cursor stays on the file list
  wait('vim.api.nvim_win_get_cursor(0)[1] == 3')
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  -- Every shelved file identical: no tab; the pop-up names the files not in the shelf.
  H.write(root .. '/a.txt', 'a2\n')
  goto_line('Shelved (1)')
  child.type_keys('w')
  wait(
    [[vim.tbl_contains(vim.tbl_map(function(t) return table.concat(t.lines, '|'):find('identical||Not in Shelf (2):|  b.txt|  c.txt', 1, true) ~= nil end, require('perforated.ui.toast').history()), true)]]
  )
  H.eq(#child.api.nvim_list_tabpages(), 2)
  -- Every opened file in the shelf: no section, and no pop-up line for it.
  server:p4({ 'revert', root .. '/b.txt', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/a.txt', 'a3\n')
  goto_line('Shelved (1)')
  child.type_keys('w')
  wait(
    [[#vim.api.nvim_list_tabpages() == 3 and require("perforated.views.base").normal_wins(0) == 3]]
  )
  text = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  H.neq(text:find('a.txt', 1, true), nil)
  H.eq(text:find('Not in Shelf', 1, true), nil)
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  local before = child.lua_get([[#require('perforated.ui.toast').history()]])
  H.write(root .. '/a.txt', 'a2\n')
  goto_line('Shelved (1)')
  child.type_keys('w')
  wait(([[#require('perforated.ui.toast').history() > %d]]):format(before))
  local last = child.lua_get(
    [[table.concat(require('perforated.ui.toast').history()[#require('perforated.ui.toast').history()].lines, ' ')]]
  )
  H.neq(last:find('identical', 1, true), nil)
  H.eq(last:find('Not in Shelf', 1, true), nil)
end

T['client view']['as a float, its keys are in the border footer (not a footer window under it)'] = function()
  child.lua([[require('perforated.config').set({ client_view = { kind = 'float' } })]])
  open_view()
  local footer = [[table.concat(vim.tbl_map(function(c) return c[1] end,
    vim.api.nvim_win_get_config(0).footer or {}), '')]]
  wait(footer .. [[:find('. actions', 1, true) ~= nil]])
  H.eq(child.lua_get([[vim.api.nvim_win_get_config(0).footer_pos]]), 'right')
  -- No footer float: every float in the tab is the view itself.
  H.eq(
    child.lua_get([[#vim.tbl_filter(function(w)
      return vim.api.nvim_win_get_config(w).relative ~= ''
    end, vim.api.nvim_tabpage_list_wins(0))]]),
    1
  )
  -- It follows the cursor, like the footer of the tab view.
  local before = child.lua_get(footer)
  goto_line('Shelved (1)')
  wait(footer .. (' ~= %q'):format(before))
end

T['client view']['as a float it closes on <Esc> and q; in a tab <Esc> does nothing'] = function()
  child.lua([[require('perforated.config').set({ client_view = { kind = 'float' } })]])
  open_view()
  local win = child.api.nvim_get_current_win()
  H.eq(child.api.nvim_win_get_config(win).relative, 'editor')
  child.type_keys('<Esc>')
  H.eq(child.api.nvim_win_is_valid(win), false)
  -- q too (it used to leave an empty float behind when only one editing window was open).
  open_view()
  win = child.api.nvim_get_current_win()
  child.type_keys('q')
  H.eq(child.api.nvim_win_is_valid(win), false)
  -- The same view in a tab: <Esc> keeps its usual meaning.
  child.lua([[require('perforated.config').set({ client_view = { kind = 'tab' } })]])
  open_view()
  win = child.api.nvim_get_current_win()
  H.eq(child.api.nvim_win_get_config(win).relative, '')
  child.type_keys('<Esc>')
  H.eq(child.api.nvim_win_is_valid(win), true)
  H.eq(child.bo.filetype, 'perforated')
end

T['client view']['changed files get ● (and unchanged ones are dimmed); saving updates it'] = function()
  open_view()
  local function row(text)
    for _, l in ipairs(lines()) do
      if l:find(text, 1, true) then
        return l
      end
    end
  end
  wait(([[(%s).data.modified ~= nil]]):format(view_expr(root)))
  H.neq(row('a.txt'):find('● edit', 1, true), nil) -- a.txt differs from its base
  H.eq(row('b.txt'):find('●', 1, true), nil) -- opened, unchanged
  -- edit and save b.txt: its marker appears without a full refresh
  child.cmd('tabfirst')
  child.cmd('edit ' .. root .. '/b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.lua([[vim.bo.readonly = false]])
  child.api.nvim_buf_set_lines(0, 0, 1, false, { 'b changed' })
  child.cmd('write')
  child.cmd('tablast')
  wait(
    [[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do if l:find('b.txt', 1, true) then return l:find('●', 1, true) ~= nil end end end)()]]
  )
  -- describe buffer and :P4 opened carry the same information
  child.cmd('P4 describe 2')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('● edit', 1, true) ~= nil]]
  )
  child.cmd('P4 opened')
  wait([[#vim.fn.getqflist() >= 4]])
  local texts = child.lua_get(
    [[vim.tbl_map(function(e) return vim.api.nvim_buf_get_name(e.bufnr) .. '|' .. e.text end, vim.fn.getqflist())]]
  )
  local by = {}
  for _, t in ipairs(texts) do
    local name, text = t:match('^(.-)|(.*)$')
    by[vim.fs.basename(name)] = text
  end
  H.eq(by['a.txt']:sub(1, #'● '), '● ')
  H.eq(by['b.txt']:sub(1, #'● '), '● ')
  H.eq(by['c.txt']:sub(1, #'· '), '· ')
end

T['client view']['depot revisions load even when opened from inside an autocmd'] = function()
  child.lua(([[
    vim.api.nvim_create_autocmd('User', { pattern = 'NestTest', callback = function()
      _G.nested_buf = require('perforated.uri').buffer(require('perforated').workspace(vim.fn.bufnr(%q)), '//depot/b.txt#1')
    end })
    vim.api.nvim_exec_autocmds('User', { pattern = 'NestTest' })
  ]]):format(root .. '/d.txt'))
  wait([[vim.b[_G.nested_buf].perforated_loaded == true]])
  H.eq(child.lua_get([[vim.api.nvim_buf_get_lines(_G.nested_buf, 0, -1, false)]]), { 'b1' })
end

T['client view']['diff tab: moving the cursor in the panel loads each file (both sides)'] = function()
  -- Edits (the initial import's files are all new: nothing to diff).
  local as_alice = { client = 'alice_ws', cwd = root }
  local cl = server
    :p4(
      { 'change', '-i' },
      vim.tbl_extend('force', as_alice, {
        stdin = 'Change: new\nDescription:\n\ttweak b d\n',
      })
    ).stdout
    :match('Change (%d+) created')
  server:p4({ 'reopen', '-c', cl, root .. '/b.txt' }, as_alice)
  server:p4({ 'edit', '-c', cl, root .. '/d.txt' }, as_alice)
  H.write(root .. '/b.txt', 'b2\n')
  H.write(root .. '/d.txt', 'd2\n')
  server:p4({ 'submit', '-c', cl }, as_alice)
  open_view()
  goto_line('tweak b d')
  child.type_keys('D')
  -- The diff tab (floats count as windows: the client view's footer and the busy pop-up too).
  wait(
    [[#vim.api.nvim_list_tabpages() == 3 and require("perforated.views.base").normal_wins(0) == 3]]
  )
  -- Move through the panel the way a user does (CursorMoved inside the panel).
  local seen = {}
  for row = 3, 4 do
    child.lua(([[
      vim.api.nvim_win_set_cursor(0, { %d, 0 })
      vim.api.nvim_exec_autocmds('CursorMoved', { buffer = 0 })
    ]]):format(row))
    local right = child.lua_get([[vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(0)[3])]])
    wait(('vim.b[%d].perforated_loaded == true'):format(right))
    seen[#seen + 1] = child.api.nvim_buf_get_lines(right, 0, -1, false)[1]
  end
  table.sort(seen)
  H.eq(seen, { 'b2', 'd2' })
  -- The two diff windows share the width equally.
  local w =
    child.lua_get([[vim.tbl_map(vim.api.nvim_win_get_width, vim.api.nvim_tabpage_list_wins(0))]])
  H.eq(math.abs(w[2] - w[3]) <= 1, true)
end

T['client view']['views and diff tabs leave global window options alone'] = function()
  child.o.number, child.o.wrap, child.o.cursorline, child.o.signcolumn = true, true, false, 'auto'
  local function globals()
    return child.lua_get([[{ vim.go.number, vim.go.wrap, vim.go.cursorline, vim.go.signcolumn,
      vim.go.relativenumber, vim.go.foldcolumn }]])
  end
  local before = globals()
  open_view() -- client view: no numbers, cursorline, no wrap — in its own window only
  H.write(root .. '/b.txt', 'b2\n')
  goto_line('default')
  child.type_keys('D') -- diff tab with a file panel
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  child.cmd('tabnext 1')
  child.cmd('P4 annotate')
  -- (the annotate split binds and unwraps the source window)
  wait([[next(require('perforated.views.annotate')._views) ~= nil]])
  H.eq(globals(), before)
  child.cmd('tabnew')
  H.eq(child.wo.number, true) -- a new window still gets line numbers
  H.eq(child.wo.wrap, true)
end

--- Open the diff tab of the default changelist (b.txt changed); returns its window ids.
local function open_diff_tab()
  open_view()
  H.write(root .. '/b.txt', 'b2\n')
  goto_line('default')
  child.type_keys('D')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  wait(
    [[#vim.tbl_filter(function(w) return vim.wo[w].diff end, vim.api.nvim_tabpage_list_wins(0)) == 2]]
  )
  return child.lua_get([[(function()
    local out = {}
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(w).relative == '' then
        local kind = vim.wo[w].diff and 'side' or 'panel'
        out[kind] = out[kind] or {}
        table.insert(out[kind], w)
      end
    end
    return out
  end)()]])
end

local function win_ns(w)
  return child.lua_get(('vim.api.nvim_get_hl_ns({ winid = %d })'):format(w))
end

T['client view']['diff look: default is the colorscheme without syntax, diff windows only'] = function()
  local wins = open_diff_tab()
  local code = child.lua_get([[require('perforated.diff.look').ns_code]])
  H.eq(#wins.side, 2)
  for _, w in ipairs(wins.side) do
    H.eq(win_ns(w), code)
  end
  H.eq(win_ns(wins.panel[1]), -1) -- the panel keeps the colorscheme
  child.cmd('tabnext 1')
  H.eq(win_ns(child.api.nvim_get_current_win()), -1) -- other windows untouched
  -- kept: UI groups fall back to the colorscheme; syntax is blanked (verified on screen: plain text)
  H.eq(child.lua_get([[require('perforated.diff.look')._kept('DiffAdd')]]), true)
  H.eq(child.lua_get([[require('perforated.diff.look')._kept('String')]]), false)
  H.eq(
    child.lua_get(
      [[vim.api.nvim_get_hl(require('perforated.diff.look').ns_code, { name = 'Normal' })]]
    ),
    {}
  )
end

T['client view']['diff look: colors = perforated covers sides, panel and headers; survives :colorscheme'] = function()
  child.lua([[require('perforated.config').set({ diff = { colors = 'perforated' } })]])
  local wins = open_diff_tab()
  local look = [[require('perforated.diff.look')]]
  local code, ui = child.lua_get(look .. '.ns_code'), child.lua_get(look .. '.ns_ui')
  for _, w in ipairs(wins.side) do
    H.eq(win_ns(w), code)
  end
  H.eq(win_ns(wins.panel[1]), ui)
  local function hl(ns, name)
    return child.lua_get(('vim.api.nvim_get_hl(%d, { name = %q })'):format(ns, name))
  end
  H.eq(hl(code, 'Normal').bg, 0xfafafa)
  H.eq(hl(code, 'DiffAdd').bg, 0xe2fbe4)
  H.eq(hl(code, 'WinBar').bg, 0xf0f0f0) -- the headers
  -- crisp separators: a black line on the light background (not the colorscheme's dark one)
  H.eq(hl(code, 'WinSeparator'), { fg = 0x000000, bg = 0xfafafa })
  H.eq(hl(ui, 'WinSeparator'), { fg = 0x000000, bg = 0xfafafa })
  H.eq(hl(ui, 'Normal').bg, 0xfafafa)
  H.eq(hl(ui, 'Comment').fg, 0xa0a1a7) -- the panel keeps (palette) colours
  -- a colorscheme switch (your light/dark toggle) rebuilds; the diff stays light
  child.cmd('colorscheme default')
  H.eq(hl(code, 'Normal').bg, 0xfafafa)
  H.eq(win_ns(wins.side[1]), code)
end

T['client view']['diff look: a user OptionSet diff hook that resets namespaces cannot undo it'] = function()
  -- The snippet suggested for the author's config: reset on diffoff, apply only when unset.
  child.lua([[
    require('perforated.config').set({ diff = { colors = 'perforated' } })
    vim.api.nvim_create_autocmd('OptionSet', { pattern = 'diff', callback = function()
      local win = vim.api.nvim_get_current_win()
      if vim.wo[win].diff then
        if vim.api.nvim_get_hl_ns({ winid = win }) == -1 then
          require('perforated.diff.look').apply({ [win] = 'code' })
        end
      else
        vim.api.nvim_win_set_hl_ns(win, 0)
      end
    end })
  ]])
  local wins = open_diff_tab()
  local code = child.lua_get([[require('perforated.diff.look').ns_code]])
  for _, w in ipairs(wins.side) do
    H.eq(win_ns(w), code)
  end
end

T['client view']['diff look: colorscheme with syntax leaves diff windows alone; overrides'] = function()
  child.lua(
    [[require('perforated.config').set({ diff = { colors = 'colorscheme', syntax = true } })]]
  )
  local wins = open_diff_tab()
  for _, w in ipairs(vim.list_extend(wins.side, wins.panel)) do
    H.eq(win_ns(w), -1)
  end
  child.cmd('tabclose')
  child.lua(
    [[require('perforated.config').set({ diff = { colors = { diff_add = '#123456' }, syntax = false } })]]
  )
  child.cmd('tabnext 2')
  goto_line('default')
  child.type_keys('D')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  local code = child.lua_get([[require('perforated.diff.look').ns_code]])
  H.eq(child.lua_get(('vim.api.nvim_get_hl(%d, { name = "DiffAdd" }).bg'):format(code)), 0x123456)
  H.eq(child.lua_get(('vim.api.nvim_get_hl(%d, { name = "Normal" }).bg'):format(code)), 0xfafafa)
end

T['client view']['diffs: no gutter signs; they open at the top, sides in line'] = function()
  local text = {}
  for n = 1, 60 do
    text[n] = 'm line ' .. n
  end
  -- (its own changelist: the default one holds files that can't be submitted)
  H.write(root .. '/m.txt', table.concat(text, '\n') .. '\n')
  local out = server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = 'Change: new\nDescription:\n\tadd m\n',
  }).stdout
  local cl = out:match('Change (%d+) created')
  server:p4({ 'add', '-c', cl, root .. '/m.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'submit', '-c', cl }, { client = 'alice_ws', cwd = root })
  server:p4({ 'edit', root .. '/m.txt' }, { client = 'alice_ws', cwd = root })
  text[40] = 'm CHANGED'
  H.write(root .. '/m.txt', table.concat(text, '\n') .. '\n')
  child.o.signcolumn = 'yes'
  -- m.txt was being read further down: its window remembers line 55
  child.cmd('edit ' .. root .. '/m.txt')
  child.api.nvim_win_set_cursor(0, { 55, 0 })
  child.cmd('edit ' .. root .. '/d.txt')
  child.cmd('P4 diff -a')
  wait([[#vim.api.nvim_list_tabpages() == 2]])
  goto_line('m.txt')
  local sides =
    [[vim.tbl_filter(function(w) return vim.wo[w].diff end, vim.api.nvim_tabpage_list_wins(0))]]
  local function state()
    return child.lua_get(([[vim.tbl_map(function(w)
      return { vim.fs.basename(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w))),
        vim.api.nvim_win_get_cursor(w)[1], vim.fn.line('w0', w), vim.wo[w].signcolumn }
    end, %s)]]):format(sides))
  end
  -- both sides at the top, without a sign column
  local function at(line)
    wait(([[(function()
      local s = %s
      return #s == 2 and vim.fs.basename(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(s[2]))) == 'm.txt'
        and vim.b[vim.api.nvim_win_get_buf(s[1])].perforated_loaded == true
        and vim.api.nvim_win_get_cursor(s[1])[1] == %d and vim.api.nvim_win_get_cursor(s[2])[1] == %d
        and vim.fn.line('w0', s[1]) == vim.fn.line('w0', s[2])
    end)()]]):format(sides, line, line))
  end
  at(1)
  vim.uv.sleep(200)
  at(1) -- (still, once drawn)
  local s = state()
  H.eq({ s[1][4], s[2][4] }, { 'no', 'no' })
  -- the right header counts the changes, and says which one the cursor is on (one count)
  local function counted(text)
    wait(([=[(function()
      local s = %s
      return #s == 2 and vim.wo[s[2]].winbar:find(%q, 1, true) ~= nil
        and not vim.wo[s[1]].winbar:find('change', 1, true)
    end)()]=]):format(sides, text))
  end
  counted('1 change')
  -- away and back: as it was left; refreshed: the top again
  child.type_keys('<CR>')
  child.type_keys('40G')
  at(40)
  counted('change 1 of 1')
  child.type_keys('<Tab>')
  wait([[vim.fs.basename(vim.api.nvim_buf_get_name(0)) ~= 'm.txt']])
  H.eq(child.api.nvim_win_get_cursor(0)[1], 1)
  child.type_keys('<S-Tab>')
  at(40)
  vim.uv.sleep(200)
  at(40)
  counted('change 1 of 1')
  child.type_keys('<F5>')
  at(1)
  child.type_keys('q')
  wait([[#vim.api.nvim_list_tabpages() == 1]])
  -- the user's file doesn't keep the hidden sign column
  child.cmd('edit ' .. root .. '/m.txt')
  H.eq(child.wo.signcolumn, 'yes')
  -- :P4 diff starts at the top too; closing it goes back to your place in the file
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.api.nvim_win_set_cursor(0, { 55, 0 })
  -- The base not cached (a first diff on a slow server): it fills in after the diff opens.
  child.lua([[require('perforated.core.cache').content():clear()]])
  child.cmd('P4 diff')
  if not H.wait(child, [[#vim.api.nvim_list_tabpages() == 2]], 15000) then
    error('no diff tab; messages: ' .. child.cmd_capture('messages'), 0)
  end
  at(1)
  vim.uv.sleep(200)
  at(1)
  s = state()
  H.eq({ s[1][4], s[2][4] }, { 'no', 'no' })
  -- <F5>: the file as it is on disk, from the top
  child.type_keys('50G')
  at(50)
  text[2] = 'm changed elsewhere'
  H.write(root .. '/m.txt', table.concat(text, '\n') .. '\n')
  child.o.autoread = true
  child.type_keys('<F5>')
  at(1)
  H.eq(child.api.nvim_buf_get_lines(0, 1, 2, false), { 'm changed elsewhere' })
  counted('2 changes') -- the file's new change counted too
  child.type_keys('G')
  counted('after change 2 of 2')
  child.type_keys('q')
  wait([[#vim.api.nvim_list_tabpages() == 1]])
  H.eq(child.api.nvim_win_get_cursor(0)[1], 55)
end

T['client view']['a single diff: <F5> follows the have revision; lines above line 1 show'] = function()
  child.cmd('edit ' .. root .. '/c.txt') -- at #1, head is #2
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.api.nvim_buf_set_lines(0, 0, 0, false, { 'mine 1', 'mine 2' })
  child.cmd('silent write')
  child.cmd('P4 diff')
  local LEFT = [[vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(vim.fn.win_getid(1)))]]
  wait('vim.wo.diff')
  wait(LEFT .. [[ == 'perforated:////depot/c.txt#1']])
  wait([[vim.b[vim.api.nvim_win_get_buf(vim.fn.win_getid(1))].perforated_loaded == true]])
  -- the left side has no "mine" lines: two filler lines above its line 1, in view
  wait([[vim.api.nvim_win_call(vim.fn.win_getid(1), vim.fn.winsaveview).topfill == 2]])
  H.eq(child.fn.line('w0'), 1)
  -- the two lines are a change, the cursor on it (line 1 of both sides)
  wait([[vim.wo.winbar:find('change 1 of 1', 1, true) ~= nil
    and not vim.wo[vim.fn.win_getid(1)].winbar:find('change', 1, true)]])
  -- synced meanwhile: the new have revision
  server:p4({ 'sync', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  child.cmd('P4 refresh')
  wait([[require('perforated.buffer').get().rec.haveRev == '2']])
  child.type_keys('<F5>')
  wait(LEFT .. [[ == 'perforated:////depot/c.txt#2']])
  wait([[vim.b[vim.api.nvim_win_get_buf(vim.fn.win_getid(1))].perforated_loaded == true]])
  H.eq(child.lua_get([[vim.wo[vim.fn.win_getid(1)].diff and vim.wo.diff]]), true)
  H.neq(child.lua_get([[vim.wo[vim.fn.win_getid(1)].winbar]]):find('#2 (have)', 1, true), nil)
  H.eq(child.fn.line('.'), 1)
  child.cmd('wincmd h')
  child.type_keys('q') -- (its keys too)
  wait([[#vim.api.nvim_list_tabpages() == 1]])
end

T['client view']['diffs: no side is diffed while its revision is still loading'] = function()
  -- Every time diff mode comes on: is a side of the tab still empty, waiting for p4? (Neovim
  -- would draw the other side all added: a flash, or a screenful on a slow server.)
  child.lua([[
    _G.bad = {}
    vim.api.nvim_create_autocmd('OptionSet', { pattern = 'diff', callback = function()
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local b = vim.api.nvim_win_get_buf(w)
        if vim.wo[w].diff and vim.b[b].perforated_loaded == false then
          table.insert(_G.bad, vim.api.nvim_buf_get_name(b))
        end
      end
    end })
    require('perforated.core.cache').content():clear()
  ]])
  -- A slow server: each revision arrives a second after it was asked for.
  local wrapper = server.dir .. '/wrap-p4'
  H.write(
    wrapper,
    ('#!/bin/sh\ncase "$*" in *" print "*) sleep 1;; esac\nexec %s "$@"\n'):format(P.p4)
  )
  vim.uv.fs_chmod(wrapper, tonumber('755', 8))
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated,
      { p4 = ..., diff = { prefetch = { files = 0 } } }) -- (each file printed when it shows)
    require('perforated.config').reload(); require('perforated.core.env').reset()]],
    { wrapper }
  )
  local both =
    [[#vim.tbl_filter(function(w) return vim.wo[w].diff end, vim.api.nvim_tabpage_list_wins(0)) == 2]]
  -- A diff tab: the next file, its revision still on its way: both sides show as they are, and
  -- the diff comes on when it has arrived.
  for _, f in ipairs({ 'b.txt', 'c.txt' }) do -- (checked out, unchanged until now)
    H.write(root .. '/' .. f, table.concat(vim.fn.readfile(root .. '/' .. f), '\n') .. '\nmine\n')
  end
  child.cmd('P4 diff -a')
  wait([[#vim.api.nvim_list_tabpages() == 2]])
  wait(both)
  goto_line('b.txt') -- (in the file panel)
  wait([[(function()
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.b[vim.api.nvim_win_get_buf(w)].perforated_loaded == false then return true end
    end
  end)()]])
  H.eq(child.lua_get(both), false) -- (not yet)
  wait(both)
  wait([[vim.b[vim.api.nvim_win_get_buf(vim.fn.win_getid(2))].perforated_loaded ~= false
    and vim.b[vim.api.nvim_win_get_buf(vim.fn.win_getid(3))].perforated_loaded ~= false]])
  goto_line('c.txt')
  wait(both)
  wait(
    [[vim.fs.basename(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(vim.fn.win_getid(3)))) == 'c.txt']]
  )
  H.eq(child.lua_get('_G.bad'), {})
  child.type_keys('q')
  wait([[#vim.api.nvim_list_tabpages() == 1]])
  -- A single diff (it prints the base before it opens): a revision known already is filled
  -- at once, in the same call, so no frame shows it empty.
  child.cmd('edit ' .. root .. '/c.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.api.nvim_buf_set_lines(0, 0, 0, false, { 'mine' })
  child.cmd('silent write')
  child.cmd('P4 diff')
  wait([[#vim.api.nvim_list_tabpages() == 2]])
  wait(both)
  wait([[vim.wo.winbar:find('change', 1, true) ~= nil]]) -- and counted
  H.eq(child.lua_get('_G.bad'), {})
  child.type_keys('q')
  wait([[#vim.api.nvim_list_tabpages() == 1]])
  local spec = child.lua_get([[(function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      local n = vim.api.nvim_buf_get_name(b)
      if n:find('^perforated:////depot/c%.txt#%d+$') then
        vim.api.nvim_buf_delete(b, { force = true })
        return n:sub(#'perforated://' + 1)
      end
    end
  end)()]])
  H.neq(spec, vim.NIL)
  H.eq(
    child.lua_get(
      [[(function(spec)
        local b = require('perforated.uri').buffer(require('perforated.core.workspace').current(), spec)
        return { vim.b[b].perforated_loaded, #vim.api.nvim_buf_get_lines(b, 0, -1, false) > 0 }
      end)(...)]],
      { spec }
    ),
    { true, true }
  )
end

T['client view']['Ctrl+G / g/ open the lookup in every Perforce window'] = function()
  child.lua(
    [[_G.lookups = 0
    require('perforated.ui.prompt').input = function(opts) if opts.prompt:find('Go to', 1, true) then _G.lookups = _G.lookups + 1 end end]]
  )
  local n = 0
  local function check(where, key)
    child.type_keys(key or '<C-g>')
    n = n + 1
    H.eq({ where, child.lua_get('_G.lookups') }, { where, n })
  end
  local function wait_win(expr)
    wait(expr)
    vim.uv.sleep(100)
  end
  open_view()
  check('client view')
  check('client view (g/)', 'g/')
  goto_line('CL 2  Fix parser')
  child.type_keys('K') -- the changelist pop-up
  wait_win(FLOAT_LINES .. ' ~= nil')
  check('changelist pop-up')
  child.type_keys('q')
  child.cmd('P4 describe 2')
  wait_win(
    [[vim.bo.filetype == 'perforated' and vim.api.nvim_buf_get_name(0):find('describe', 1, true) ~= nil]]
  )
  check('describe')
  child.cmd('tabonly | edit ' .. root .. '/a.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.cmd('P4 filelog')
  wait_win(FLOAT_LINES .. ' ~= nil')
  check('history')
  child.type_keys('q')
  child.cmd('P4 annotate')
  wait_win(
    [[next(require('perforated.views.annotate')._views) ~= nil and vim.bo.buftype == 'nofile']]
  )
  check('annotate')
  child.cmd('tabonly | only | edit ' .. root .. '/a.txt')
  child.cmd('P4 timelapse')
  wait_win(
    [[require('perforated.views.timelapse')._last ~= nil and require('perforated.views.timelapse')._last.tl ~= nil]]
  )
  check('time-lapse')
  child.cmd('tabonly | only | edit ' .. root .. '/a.txt')
  child.cmd('P4 diff')
  wait_win([[#vim.api.nvim_list_tabpages() == 2]])
  check('diff (your file)')
  child.cmd('wincmd h')
  check('diff (revision)')
  child.cmd('tabonly | P4 diff -a')
  wait_win(
    [[#vim.api.nvim_list_tabpages() == 2 and vim.api.nvim_buf_get_name(0):find('perforated://files', 1, true) ~= nil]]
  )
  check('diff tab panel')
  child.cmd('wincmd l')
  check('diff tab side')
  child.cmd('tabonly | only | edit perforated:////depot/b.txt\\#1')
  wait_win([[vim.b.perforated_loaded == true]])
  check('revision buffer')
  check('revision buffer (g/)', 'g/')
  child.cmd('P4 opened')
  wait([[#vim.fn.getqflist() > 0]])
  child.cmd('copen')
  wait_win([[vim.bo.buftype == 'quickfix']])
  check('quickfix list')
  -- outside the diff tab your own file keeps Vim's Ctrl+G
  child.cmd('cclose | edit ' .. root .. '/a.txt')
  H.eq(child.lua_get([[vim.fn.maparg('<C-g>', 'n', false, true).buffer or 0]]), 0)
  -- keys.p4v = false: only g/
  child.lua([[require('perforated.config').set({ keys = { p4v = false } })]])
  child.cmd('P4 describe 2')
  wait_win([[vim.api.nvim_buf_get_name(0):find('describe', 1, true) ~= nil]])
  H.eq(child.fn.maparg('<C-g>', 'n'), '')
  check('describe, p4v off (g/)', 'g/')
end

T['client view']['diff views: Ctrl+1 / Ctrl+2 go to the previous / next change'] = function()
  local text = {}
  for n = 1, 60 do
    text[n] = 'n line ' .. n
  end
  H.write(root .. '/n.txt', table.concat(text, '\n') .. '\n')
  local out = server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = 'Change: new\nDescription:\n\tadd n\n',
  }).stdout
  local cl = out:match('Change (%d+) created')
  server:p4({ 'add', '-c', cl, root .. '/n.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'submit', '-c', cl }, { client = 'alice_ws', cwd = root })
  server:p4({ 'edit', root .. '/n.txt' }, { client = 'alice_ws', cwd = root })
  text[10], text[40] = 'n CHANGED 10', 'n CHANGED 40'
  H.write(root .. '/n.txt', table.concat(text, '\n') .. '\n')
  child.cmd('edit ' .. root .. '/n.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.cmd('P4 diff')
  wait([[#vim.api.nvim_list_tabpages() == 2]])
  wait([[vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(vim.fn.win_getid(1))) == 60]])
  local function row()
    return child.api.nvim_win_get_cursor(0)[1]
  end
  H.eq(row(), 1)
  child.type_keys('<C-2>')
  H.eq(row(), 10)
  child.type_keys('<C-2>')
  H.eq(row(), 40)
  child.type_keys('<C-1>')
  H.eq(row(), 10)
  -- outside the diff tab, the user's own file doesn't have them
  child.type_keys('q')
  H.eq(child.fn.maparg('<C-2>', 'n'), '')
  -- P4V-style keys: none with keys.p4v = false
  child.lua([[require('perforated.config').set({ keys = { p4v = false } })]])
  child.cmd('P4 diff')
  wait([[#vim.api.nvim_list_tabpages() == 2]])
  H.eq(child.fn.maparg('<C-2>', 'n'), '')
  H.neq(child.fn.maparg('q', 'n'), '')
end

T['client view']['diff tab panel: the cursor stays on the files; j/k/arrows wrap around'] = function()
  open_view()
  H.write(root .. '/b.txt', 'b2\n')
  H.write(root .. '/c.txt', 'c-mine\n')
  goto_line('default')
  child.type_keys('D')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  local wins = child.api.nvim_tabpage_list_wins(0)
  local function row()
    return child.api.nvim_win_get_cursor(0)[1]
  end
  local function shown()
    return vim.fs.basename(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(wins[3])))
  end
  H.eq(row(), 3) -- rows 1-2: title and a blank line; files on 3 and 4
  H.eq(shown(), 'b.txt')
  child.type_keys('k') -- up from the first file wraps to the last
  H.eq({ row(), shown() }, { 4, 'c.txt' })
  child.type_keys('j') -- down from the last wraps to the first
  H.eq({ row(), shown() }, { 3, 'b.txt' })
  child.type_keys('<Up>')
  H.eq(row(), 4)
  child.type_keys('<Down>')
  H.eq(row(), 3)
  child.type_keys('2j') -- a count moves that many files
  H.eq(row(), 3)
  -- other motions can't leave the list
  child.type_keys('gg')
  H.eq(row(), 3)
  child.type_keys('G')
  wait('vim.api.nvim_win_get_cursor(0)[1] == 4')
  child.api.nvim_win_set_cursor(0, { 1, 0 }) -- e.g. a click on the title
  wait('vim.api.nvim_win_get_cursor(0)[1] == 3')
end

-- The diff tab's footer line (the panel's).
local DIFF_FOOTER = [[(function()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative == 'win' and c.focusable == false then
      return vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false)[1]
    end
  end
  return ''
end)()]]

local DIFF_TAB =
  [[#vim.api.nvim_list_tabpages() == 2 and require('perforated.views.base').normal_wins(0) == 3
  and vim.api.nvim_buf_get_name(0):find('perforated://files', 1, true) ~= nil]]

T['client view']['diff tab panel: the name before its folder; the footer and ? list its keys'] = function()
  H.write(root .. '/src/deep/x.txt', 'x\n')
  server:p4({ 'add', root .. '/src/deep/x.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/b.txt', 'b2\n')
  child.cmd('P4 diff -a')
  wait(DIFF_TAB)
  local panel = table.concat(lines(), '\n')
  H.neq(panel:find('x.txt  src/deep/', 1, true), nil) -- a long folder can't cut off the name
  H.eq(panel:find('src/deep/x.txt', 1, true), nil)
  wait(DIFF_FOOTER .. [[:find('o open file', 1, true) ~= nil]])
  H.neq(child.lua_get(DIFF_FOOTER):find('r revert', 1, true), nil)
  child.type_keys('?')
  local help = table.concat(lines(), '\n')
  for _, row in ipairs({
    'Next file',
    'Previous file',
    'Go to the diff',
    'Open file',
    'Revert',
    'Close',
  }) do
    H.neq(help:find(row, 1, true), nil)
  end
end

T['client view']['diff tab panel: o opens the file where the tab came from; r reverts, asking first'] = function()
  H.write(root .. '/b.txt', 'b2\n')
  H.write(root .. '/c.txt', 'c-mine\n')
  local origin = child.api.nvim_get_current_win() -- d.txt
  child.cmd('P4 diff -a')
  wait(DIFF_TAB)
  local panel = child.api.nvim_get_current_win()
  H.eq(lines()[3]:find('a.txt', 1, true) ~= nil, true) -- a.txt, b.txt, c.txt
  child.type_keys('o')
  H.eq(child.api.nvim_get_current_win(), origin)
  H.eq(child.api.nvim_buf_get_name(0), root .. '/a.txt')
  H.eq(#child.api.nvim_list_tabpages(), 2) -- the diff tab stays
  child.api.nvim_set_current_win(panel)
  -- r asks; "Cancel" keeps the file
  child.lua(
    [[require('perforated.ui.prompt').confirm = function(msg) _G.asked = msg; return 2 end]]
  )
  child.type_keys('j', 'r')
  H.eq(child.lua_get('_G.asked'), 'Revert ' .. root .. '/b.txt? Local changes will be lost.')
  H.eq(#lines() >= 5 and lines()[4]:find('b.txt', 1, true) ~= nil, true)
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  child.type_keys('r')
  wait(
    [[not table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('b.txt', 1, true)]]
  )
  local opened = server:p4({ 'opened' }, { client = 'alice_ws', cwd = root }).stdout
  H.eq(opened:find('b.txt', 1, true), nil)
  H.neq(opened:find('c.txt', 1, true), nil)
  -- the next file is shown in its place
  H.eq(child.api.nvim_win_get_cursor(0)[1], 4)
  local right = child.api.nvim_tabpage_list_wins(0)[3]
  H.eq(vim.fs.basename(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(right))), 'c.txt')
end

-- B13a: `:P4` from a diff tab made its diff side the window the view opened files in; `o` then
-- jumped into the diff tab and put the file in its right-hand side, in diff mode against the
-- other file's revision. The diff tab's own `o` had the same gap when it was opened from a diff.
T['client view']['o never opens a file inside a diff tab'] = function()
  local home = child.api.nvim_get_current_win() -- d.txt, where the view is opened from
  open_view()
  goto_line('a.txt')
  child.type_keys('d')
  wait([[vim.wo.diff and vim.fs.basename(vim.api.nvim_buf_get_name(0)) == 'a.txt']])
  local diff_tab, diff_win = child.api.nvim_get_current_tabpage(), child.api.nvim_get_current_win()
  child.cmd('P4') -- back to the view, from the diff tab
  wait([[vim.bo.filetype == 'perforated']])
  goto_line('c.txt')
  child.type_keys('o')
  wait([[vim.fs.basename(vim.api.nvim_buf_get_name(0)) == 'c.txt']])
  H.eq(child.api.nvim_get_current_win(), home)
  H.eq(child.wo.diff, false)
  H.eq(vim.fs.basename(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(diff_win))), 'a.txt')
  -- A diff tab opened from inside a diff: its `o` doesn't land in the first one either.
  child.api.nvim_set_current_tabpage(diff_tab)
  child.api.nvim_set_current_win(diff_win)
  child.cmd('P4 diff -a')
  wait([[vim.bo.filetype == 'perforated-difftab' or vim.fn.tabpagenr('$') >= 4]])
  wait(DIFF_FOOTER .. [[:find('o open file', 1, true) ~= nil]])
  child.type_keys('o')
  H.eq(child.wo.diff, false)
  H.neq(child.api.nvim_get_current_win(), diff_win)
  H.eq(vim.fs.basename(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(diff_win))), 'a.txt')
end

T['client view']['diff tab panel of a submitted changelist: o opens the revision; no r'] = function()
  -- An edit (the initial import's files are all new: nothing to diff).
  server:p4({ 'edit', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/d.txt', 'd2\n')
  server:p4({ 'submit', '-d', 'tweak d', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  open_view()
  goto_line('tweak d')
  child.type_keys('D')
  wait(
    [[#vim.api.nvim_list_tabpages() == 3 and require('perforated.views.base').normal_wins(0) == 3]]
  )
  wait(DIFF_FOOTER .. [[:find('o open file', 1, true) ~= nil]])
  H.eq(child.lua_get(DIFF_FOOTER):find('revert', 1, true), nil)
  child.type_keys('r')
  H.eq(H.wait_message(child, 'Revert (r) does not apply here', 2000), true)
  child.type_keys('o')
  H.eq(child.api.nvim_buf_get_name(0), 'perforated:////depot/d.txt#2')
  H.eq(#child.api.nvim_list_tabpages() >= 3, true) -- the diff tab stays
end

--- The diff tab's panel rows, and which file the right-hand window shows.
local function right_file()
  local wins = child.api.nvim_tabpage_list_wins(0)
  return vim.fs.basename(child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(wins[3])))
end

T['client view']['diff tab: new and deleted files are listed in their own sections, not diffed'] = function()
  H.write(root .. '/x.txt', 'x\n')
  server:p4({ 'add', root .. '/x.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'revert', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'delete', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/b.txt', 'b2\n')
  child.cmd('P4 diff -a')
  wait(DIFF_TAB)
  local text = table.concat(lines(), '\n')
  local new, del = text:find('New Files (1):', 1, true), text:find('Deleted (1):', 1, true)
  H.neq(new, nil, text)
  H.neq(del, nil, text)
  -- Diffed: a.txt and b.txt, above both sections; x.txt under New Files, c.txt under Deleted.
  H.eq(text:find('b.txt', 1, true) < new and new < text:find('x.txt', 1, true), true, text)
  H.eq(del < text:find('c.txt', 1, true), true, text)
  -- <Tab> only steps the diffs.
  local seen = { [right_file()] = true }
  for _ = 1, 3 do
    child.type_keys('<Tab>')
    seen[right_file()] = true
  end
  H.eq(seen, { ['a.txt'] = true, ['b.txt'] = true })
  -- j goes on to the new and deleted files; the diff stays as it was, o and r apply.
  child.type_keys('gg')
  child.type_keys('j')
  local shown = right_file()
  child.type_keys('j')
  H.neq(lines()[child.api.nvim_win_get_cursor(0)[1]]:find('x.txt', 1, true), nil)
  H.eq(right_file(), shown)
  wait(DIFF_FOOTER .. [[:find('r revert', 1, true) ~= nil]])
  child.type_keys('j')
  H.neq(lines()[child.api.nvim_win_get_cursor(0)[1]]:find('c.txt', 1, true), nil)
  child.type_keys('j') -- wraps round to the first diff
  H.eq(child.api.nvim_win_get_cursor(0)[1], 3)
  -- r on the new file reverts it, and its section goes.
  child.lua([[require('perforated.ui.prompt').confirm = function() return 1 end]])
  child.type_keys('k', 'k', 'r')
  wait(
    [[not table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('New Files', 1, true)]]
  )
  H.eq(
    server:p4({ 'opened' }, { client = 'alice_ws', cwd = root }).stdout:find('x.txt', 1, true),
    nil
  )
  H.neq(lines()[child.api.nvim_win_get_cursor(0)[1]]:find('c.txt', 1, true), nil)
end

T['client view']['D on a changelist of new files only: nothing to diff, the files listed'] = function()
  local cl = server
    :p4({ 'change', '-i' }, {
      client = 'alice_ws',
      cwd = root,
      stdin = 'Change: new\nDescription:\n\tOnly new\n',
    }).stdout
    :match('Change (%d+) created')
  H.write(root .. '/y.txt', 'y\n')
  server:p4({ 'add', '-c', cl, root .. '/y.txt' }, { client = 'alice_ws', cwd = root })
  open_view()
  goto_line('Only new')
  child.type_keys('D')
  wait(
    [[vim.tbl_contains(vim.tbl_map(function(t) local s = t.title .. ' ' .. table.concat(t.lines, ' ') return s:find('nothing to diff', 1, true) ~= nil and s:find('New Files (1):', 1, true) ~= nil and s:find('y.txt', 1, true) ~= nil end, require('perforated.ui.toast').history()), true)]]
  )
  H.eq(#child.api.nvim_list_tabpages(), 2)
end

--- Put the cursor on the first line containing `text` below the line containing `after`.
local function goto_line_after(after, text)
  local from = goto_line(after)
  for i, l in ipairs(lines()) do
    if i > from and l:find(text, 1, true) then
      child.api.nvim_win_set_cursor(0, { i, 0 })
      return i
    end
  end
  error('line not found: ' .. text)
end

--- `D` was pressed: the diff tab's title (its panel's name) and the file on the right.
local function diff_tab_opened()
  wait((DIFF_TAB:gsub('== 2', '== 3')))
  return child.api.nvim_buf_get_name(0):gsub('^perforated://files/', ''), right_file()
end

T['client view']['D on an opened file diffs its changelist, starting on that file'] = function()
  H.write(root .. '/b.txt', 'b2\n')
  H.write(root .. '/c.txt', 'c-mine\n')
  open_view()
  goto_line_after('default', 'c.txt')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'default', 'c.txt' })
  H.eq(child.api.nvim_win_get_cursor(0)[1], 4) -- the second file row: b.txt comes first
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  -- In "Needs attention", the changelist it is opened in.
  goto_line_after('Needs attention', 'c.txt')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'default', 'c.txt' })
end

T['client view']['D on a shelved file diffs the shelf, on a submitted file its changelist'] = function()
  open_view()
  goto_line('Shelved (1)')
  child.type_keys('l')
  goto_line_after('Shelved (1)', '//depot/a.txt')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'CL 2 (shelved)', 'a.txt@=2' })
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])

  server:p4({ 'edit', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/d.txt', 'd2\n')
  local cl = server
    :p4({ 'submit', '-d', 'tweak d', root .. '/d.txt' }, { client = 'alice_ws', cwd = root }).stdout
    :match('Change (%d+) submitted')
  child.type_keys('<F5>')
  local row = ('CL %s  '):format(cl) -- not the Sync CL line, which names it too
  wait(
    ([[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find(%q, 1, true) ~= nil]]):format(
      row
    )
  )
  goto_line(row)
  child.type_keys('l')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('//depot/d.txt#2', 1, true) ~= nil]]
  )
  goto_line('//depot/d.txt#2')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'CL ' .. cl, 'd.txt#2' })
  child.type_keys('q')

  -- :P4 changes too.
  child.cmd('P4 changes')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('tweak d', 1, true) ~= nil]]
  )
  goto_line('tweak d')
  child.type_keys('l')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('//depot/d.txt#2', 1, true) ~= nil]]
  )
  goto_line('//depot/d.txt#2')
  child.type_keys('D')
  wait([[vim.api.nvim_buf_get_name(0) == 'perforated://files/CL ]] .. cl .. [[']])
end

T['client view']['D opens the diff tab for a CL; <Tab> steps files'] = function()
  open_view()
  -- b.txt and c.txt are opened but unchanged: no diff tab, just a pop-up
  goto_line('default')
  child.type_keys('D')
  wait(
    [[vim.tbl_contains(vim.tbl_map(function(t) return (t.title .. ' ' .. table.concat(t.lines, ' ')):find('all 2 files are identical', 1, true) ~= nil end, require('perforated.ui.toast').history()), true)]]
  )
  H.eq(#child.lua_get([[require('perforated.ui.toast').visible()]]), 1)
  H.eq(#child.api.nvim_list_tabpages(), 2)
  -- one changed, one identical: only the changed one is diffed; the other is listed
  H.write(root .. '/b.txt', 'b2\n')
  goto_line('default')
  child.type_keys('D')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  local text = table.concat(child.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  local ident = text:find('Identical (1):', 1, true)
  H.neq(ident, nil)
  H.eq(text:find('c.txt', 1, true) > ident, true)
  H.eq(text:find('b.txt', 1, true) < ident, true)
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  -- both changed
  H.write(root .. '/c.txt', 'c-mine\n')
  goto_line('default')
  child.type_keys('D')
  wait([[#vim.api.nvim_list_tabpages() == 3]])
  local wins = child.api.nvim_tabpage_list_wins(0)
  H.eq(child.lua_get([[require('perforated.views.base').normal_wins(0)]]), 3) -- panel + pair (+ footer)
  local panel = child.api.nvim_buf_get_lines(0, 0, -1, false)
  H.expect.no_equality(table.concat(panel, '\n'):find('b.txt', 1, true), nil)
  H.expect.no_equality(table.concat(panel, '\n'):find('c.txt', 1, true), nil)
  local right_name = function()
    return child.api.nvim_buf_get_name(child.api.nvim_win_get_buf(wins[3]))
  end
  local first = right_name()
  child.type_keys('<Tab>')
  H.neq(right_name(), first)
  child.type_keys('q')
  H.eq(#child.api.nvim_list_tabpages(), 2)
  -- The workspace file that left a diff window doesn't take its header along.
  child.cmd('tabnew | buffer ' .. child.fn.bufnr(first))
  H.eq(child.wo.winbar, '')
  child.cmd('tabclose')
  -- q from the workspace file (the right side) closes the whole tab too, as does :q there.
  for _, close in ipairs({ 'q', ':q<CR>' }) do
    goto_line('default')
    child.type_keys('D')
    wait([[#vim.api.nvim_list_tabpages() == 3]])
    wins = child.api.nvim_tabpage_list_wins(0)
    child.api.nvim_set_current_win(wins[3])
    H.neq(child.api.nvim_buf_get_name(0):find('^' .. vim.pesc(root)), nil)
    H.neq(child.wo.winbar:find('(workspace)', 1, true), nil)
    H.neq(child.api.nvim_get_option_value('winbar', { win = wins[2] }):find('(have)', 1, true), nil)
    child.type_keys(close)
    wait([[#vim.api.nvim_list_tabpages() == 2]])
    wait([[vim.bo.filetype == 'perforated']])
  end
end

T['client view']['reconcile scans on expand; a opens found files'] = function()
  open_view()
  goto_line('Workspace reconcile')
  child.type_keys('l')
  wait(
    ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("new.txt", 1, true) ~= nil'):format(
      view_expr(root)
    )
  )
  goto_line('new.txt')
  child.type_keys('a')
  H.eq(H.wait(child, 'false', 1500), false)
  H.eq(opened()['//depot/new.txt'], 'default')
end

T['client view']['reconcile deletes names p4 reads as revisions; a refused file stays listed'] = function()
  local names = { 'del@2x.txt', 'a#b.txt', 'plain.txt', 'gone.txt' }
  for _, n in ipairs(names) do
    H.write(root .. '/rec/' .. n, 'x\n')
  end
  server:p4({
    'add',
    '-f',
    root .. '/rec/del@2x.txt',
    root .. '/rec/a#b.txt',
    root .. '/rec/plain.txt',
    root .. '/rec/gone.txt',
  }, { client = 'alice_ws', cwd = root })
  server:p4({ 'submit', '-d', 'to delete', '//depot/rec/...' }, { client = 'alice_ws', cwd = root })
  for _, n in ipairs(names) do
    vim.fn.delete(root .. '/rec/' .. n)
  end
  open_view()
  goto_line('Workspace reconcile')
  child.type_keys('l')
  local shown = function(name)
    return ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find(%q, 1, true) ~= nil'):format(
      view_expr(root),
      name
    )
  end
  wait(shown('gone.txt'))
  -- No longer on the client when `a` runs: p4 refuses it.
  server:p4({ 'sync', root .. '/rec/gone.txt#0' }, { client = 'alice_ws', cwd = root })
  for _, n in ipairs(names) do
    goto_line(n)
    child.type_keys('a')
    if n ~= 'gone.txt' then
      wait('not ' .. shown(n))
    end
  end
  H.eq(H.wait_message(child, 'not on client', 5000), true)
  H.wait_idle(child)
  H.eq(child.lua_get(shown('gone.txt')), true)
  local open = opened()
  H.eq(open['//depot/rec/del%402x.txt'], 'default')
  H.eq(open['//depot/rec/a%23b.txt'], 'default')
  H.eq(open['//depot/rec/plain.txt'], 'default')
  H.eq(open['//depot/rec/gone.txt'], nil)
end

-- Names p4 would read as revisions or wildcards, opened for edit; `odd/changed@2x.txt` edited.
local ODD = { 'icon@2x.png', 'a#b.txt', '100%.txt', 'star*.txt', 'changed@2x.txt', 'plain.txt' }

local function open_odd()
  local files = {}
  for _, n in ipairs(ODD) do
    files[root .. '/odd/' .. n] = 'x\n'
    H.write(root .. '/odd/' .. n, 'x\n')
  end
  local paths = vim.tbl_keys(files)
  server:p4(vim.list_extend({ 'add', '-f' }, paths), { client = 'alice_ws', cwd = root })
  server:p4({ 'submit', '-d', 'odd names', '//depot/odd/...' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'edit', '//depot/odd/...' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/odd/changed@2x.txt', 'y\n')
end

T['client view']['changed markers: one batch with names p4 reads as revisions'] = function()
  open_odd()
  child.lua(
    [=[
    local root, names = ...
    local p4 = require('perforated.p4')
    local ws = require('perforated').workspace(vim.fn.bufnr(root .. '/d.txt'))
    local paths = vim.tbl_map(function(n) return root .. '/odd/' .. n end, names)
    require('perforated.modified').query(ws, paths, function(set)
      local out = {}
      for i, p in ipairs(paths) do
        out[names[i]] = set and set[p4.key(ws, p)] or false
      end
      _G.marks = set and out or 'failed'
    end)
  ]=],
    { root, ODD }
  )
  wait('_G.marks ~= nil')
  H.eq(child.lua_get('_G.marks'), {
    ['icon@2x.png'] = false,
    ['a#b.txt'] = false,
    ['100%.txt'] = false,
    ['star*.txt'] = false,
    ['changed@2x.txt'] = true,
    ['plain.txt'] = false,
  })
end

T['client view']['identical-files check: saved files with odd names against their base'] = function()
  open_odd()
  child.lua(
    [=[
    local root, names = ...
    local p4 = require('perforated.p4')
    local ws = require('perforated').workspace(vim.fn.bufnr(root .. '/d.txt'))
    local paths = vim.tbl_map(function(n) return root .. '/odd/' .. n end, names)
    p4.fstat(ws, paths, {}, function(r)
      local list = {}
      for _, path in ipairs(paths) do
        local rec = assert(r.files[p4.key(ws, path)], path)
        ws.fstat[p4.key(ws, path)] = rec
        list[#list + 1] = { left = { spec = p4.base_spec(rec) }, right = { path = path } }
      end
      require('perforated.same').check(ws, list, function(same)
        local out = {}
        for i, n in ipairs(names) do out[n] = same[i] end
        _G.same = out
      end)
    end)
  ]=],
    { root, ODD }
  )
  wait('_G.same ~= nil')
  H.eq(child.lua_get('_G.same'), {
    ['icon@2x.png'] = true,
    ['a#b.txt'] = true,
    ['100%.txt'] = true,
    ['star*.txt'] = true,
    ['changed@2x.txt'] = false,
    ['plain.txt'] = true,
  })
end

T['client view'][':P4 filelog and :P4 timelapse take a local name with @ in it'] = function()
  open_odd()
  local file = root .. '/odd/icon@2x.png'
  child.cmd('P4 filelog ' .. file)
  wait(('table.concat(%s or {}, "\\n"):find("odd names", 1, true) ~= nil'):format(FLOAT_LINES))
  child.type_keys('q')
  child.cmd('P4 timelapse ' .. file)
  local TL = [[require('perforated.views.timelapse')._last]]
  wait(TL .. ' ~= nil and ' .. TL .. '.tl ~= nil')
  H.eq(child.lua_get(TL .. '.tl.depotFile'), '//depot/odd/icon%402x.png')
end

T['client view']['multi-key actions (gS) can be chosen from the action menu'] = function()
  open_view()
  child.lua(
    [[require('perforated.ui.prompt').confirm = function(msg) _G.asked = msg; return 3 end]]
  )
  goto_line('b.txt')
  child.type_keys('.')
  vim.uv.sleep(300) -- the menu waits for keys (no RPC meanwhile)
  child.type_keys('g', 'S')
  wait([[_G.asked == 'Sync the whole workspace?']])
end

T['client view']['Q sends a CL to quickfix; action menu lists only valid actions'] = function()
  open_view()
  goto_line('default')
  child.type_keys('Q')
  local qf = child.fn.getqflist()
  H.eq(#qf, 2)
  H.eq(child.fn.getqflist({ context = 1 }).context.kind, 'client_view')
  child.cmd('wincmd p')
  local valid = child.lua_get([[(function()
    local v = ]] .. view_expr(root) .. [[
    vim.api.nvim_set_current_win(vim.fn.bufwinid(v.buf))
    for i, l in ipairs(vim.api.nvim_buf_get_lines(v.buf, 0, -1, false)) do
      if l:find('b.txt', 1, true) then vim.api.nvim_win_set_cursor(0, { i, 0 }) break end
    end
    return vim.tbl_map(function(a) return a.id end, require('perforated.ui.keys').valid(v.actions, v.tree:node_at()))
  end)()]])
  H.eq(vim.tbl_contains(valid, 'diff'), true)
  H.eq(vim.tbl_contains(valid, 'revert'), true)
  H.eq(vim.tbl_contains(valid, 'edit_description'), false)
end

T['client view']['W switches to all my clients and back; A no longer does'] = function()
  local root2 = server.dir .. '/ws2'
  server:client('alice_ws2', root2)
  server:p4({ 'sync' }, { client = 'alice_ws2', cwd = root2 })
  server:p4({ 'edit', root2 .. '/d.txt' }, { client = 'alice_ws2', cwd = root2 })
  open_view()
  H.eq(has_line('@alice_ws2'), false)
  -- A on a line that isn't a changelist: nothing (it was the scope toggle)
  goto_line('Pending')
  child.type_keys('A')
  vim.uv.sleep(500)
  H.eq(has_bar('[all my clients]'), false)
  H.expect.no_equality(footer_at('Pending'):find('W all my clients', 1, true), nil)
  child.type_keys('W')
  wait(
    ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("@alice_ws2", 1, true) ~= nil'):format(
      view_expr(root)
    )
  )
  H.eq(has_bar('[all my clients]'), true)
  H.expect.no_equality(footer_at('Pending'):find('W this client', 1, true), nil)
  goto_line('Pending')
  child.type_keys('W')
  wait(
    ('table.concat(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false), "\\n"):find("@alice_ws2", 1, true) == nil'):format(
      view_expr(root)
    )
  )
end

--- In the description editor, in insert mode, after the last character of `last` (line `n`).
local function at_end_of(n, last)
  wait([[vim.bo.filetype == 'perforated-description']])
  -- `startinsert!` applies once the child is back in its main loop: poll from here.
  H.eq(
    vim.wait(5000, function()
      return child.lua_get('vim.fn.mode()') == 'i'
    end, 50),
    true
  )
  H.eq(child.api.nvim_win_get_cursor(0), { n, #last })
  H.eq(child.api.nvim_buf_get_lines(0, n - 1, n, false), { last })
end

T['client view']['A edits a description from its end: client view, K, describe, changes'] = function()
  -- Trailing blank lines are skipped
  server:p4({ 'change', '-i' }, {
    client = 'alice_ws',
    cwd = root,
    stdin = server
      :p4({ 'change', '-o', '2' }, { client = 'alice_ws', cwd = root }).stdout
      :gsub('\tsecond line\n', '\tsecond line\n\t\n\t\n'),
  })
  open_view()
  goto_line('CL 2  Fix parser')
  child.type_keys('A')
  at_end_of(2, 'second line')
  child.type_keys(' and more', '<Esc>', '<C-s>')
  wait([[vim.bo.filetype == 'perforated']])
  local function spec()
    return server:p4({ 'change', '-o', '2' }, { client = 'alice_ws', cwd = root }).stdout
  end
  H.eq(
    vim.wait(5000, function()
      return spec():find('\tsecond line and more\n', 1, true) ~= nil
    end, 100),
    true
  )
  -- Not in the `.` menu (the `?` help lists it)
  H.eq(vim.tbl_contains(menu_labels('CL 2  Fix parser'), 'Edit description, from its end'), false)
  -- The K popup
  goto_line('CL 2  Fix parser')
  child.type_keys('K')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  child.type_keys('A')
  at_end_of(2, 'second line and more')
  child.type_keys('<Esc>', 'q')
  wait([[vim.bo.filetype == 'perforated-changelist']])
  child.type_keys('q')
  -- Describe
  child.cmd('P4 describe 2')
  wait(
    [[vim.api.nvim_buf_get_name(0):find('describe', 1, true) ~= nil
    and table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('a.txt', 1, true) ~= nil]]
  )
  child.type_keys('A')
  at_end_of(2, 'second line and more')
  child.type_keys('<Esc>', 'q')
  wait([[vim.api.nvim_buf_get_name(0):find('describe', 1, true) ~= nil]])
  -- :P4 changes: your own submitted changelist
  child.cmd('P4 changes')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('initial import', 1, true) ~= nil]]
  )
  goto_line('initial import')
  child.type_keys('A')
  at_end_of(1, 'initial import')
end

T['client view']['P4V keys are mapped; keys.p4v = false removes them'] = function()
  open_view()
  for _, k in ipairs({ '<C-d>', '<C-r>', '<C-n>' }) do
    H.eq(child.lua_get(([[vim.fn.maparg('%s', 'n', false, true).buffer]]):format(k)), 1)
  end
  -- …and the action menu shows them beside the label
  local hints = menu_hints('CL 2  Fix parser')
  H.eq(hints['Revert files'], 'Ctrl+R')
  H.eq(hints['Create new changelist'], 'Ctrl+N')
  H.eq(hints['Diff all files'], 'Ctrl+D')
  H.eq(hints['View changelist'], nil)
  H.eq(
    child.lua_get(
      [[vim.tbl_map(require('perforated.ui.keys').ctrl_label, { '<C-S-t>', '<C-1>', '<F5>', 'gd' })]]
    ),
    { 'Ctrl+Shift+T', 'Ctrl+1' }
  )
  child.cmd('tabclose')
  child.lua([[require('perforated.config').set({ keys = { p4v = false } })]])
  child.cmd('bwipeout! ' .. child.lua_get(view_expr(root) .. '.buf'))
  open_view()
  H.eq(child.fn.maparg('<C-d>', 'n'), '')
  H.eq(menu_hints('CL 2  Fix parser')['Diff all files'], nil) -- no Ctrl+D
  H.eq(child.lua_get([[vim.fn.maparg('d', 'n', false, true).buffer]]), 1)
end

T['client view'][':P4 refresh re-checks open buffers and says it ran'] = function()
  -- Opened outside Neovim; with polling off nothing else would notice.
  server:p4({ 'edit', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  vim.uv.sleep(200)
  H.eq(child.lua_get([[require('perforated.buffer').get().status]]), 'clean')
  child.cmd('P4 refresh')
  wait([[require('perforated.buffer').get().status == 'opened']])
  H.eq(H.wait_message(child, 'refreshed (1 buffer)', 5000), true)
end

-- With polling off, nothing but the plugin's own Changed events can bring buffers up to date.
local BUF_REC = [[((require('perforated.buffer').get(vim.fn.bufnr(%q)) or {}).rec or {})]]

T['client view']['gm: an open buffer of the moved file shows its new changelist'] = function()
  child.cmd('edit ' .. root .. '/b.txt')
  wait(BUF_REC:format(root .. '/b.txt') .. ".change == 'default'")
  open_view()
  child.lua([[vim.ui.select = function(items, _, cb)
    for _, it in ipairs(items) do if it.change == '2' then return cb(it) end end
  end]])
  goto_line('b.txt')
  child.type_keys('gm')
  wait(BUF_REC:format(root .. '/b.txt') .. ".change == '2'", 5000)
  H.eq(opened()['//depot/b.txt'], '2')
end

T['client view']['the opened-file count follows edits made from the plugin'] = function()
  child.cmd('P4 edit')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  wait([[require('perforated').workspace().opened_count == 4]], 5000) -- a, b, c and d
end

T['client view']['a full refresh re-checks a buffer whose file is no longer opened'] = function()
  child.cmd('edit ' .. root .. '/b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  server:p4({ 'revert', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  child.lua([[require('perforated.poll').refresh(require('perforated').workspace())]])
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']], 5000)
end

T['client view']['a burst of Changed events runs one fstat -Ro'] = function()
  H.wait_idle(child)
  local FULL = [[#vim.tbl_filter(function(e) return vim.tbl_contains(e.argv, '-Ro') end,
    require('perforated.core.log').entries())]]
  local before = child.lua_get(FULL)
  child.lua([[local ws = require('perforated').workspace()
    for _ = 1, 5 do require('perforated.checkout').changed(ws) end]])
  wait(FULL .. ' == ' .. (before + 1), 5000)
  H.eq(H.wait(child, FULL .. ' > ' .. (before + 1), 1000), false)
end

--- Record the p4 commands run from now on, each as "subcommand args…" (global flags left out).
--- Calling it again starts a new record.
local function track_calls()
  child.lua([=[_G.CALLS = {}
    if _G.CALLS_HOOKED then return end
    _G.CALLS_HOOKED = true
    local VALUE = { ['-c'] = true, ['-u'] = true, ['-p'] = true, ['-x'] = true, ['-H'] = true,
      ['-d'] = true, ['-P'] = true, ['-C'] = true }
    local log = require('perforated.core.log')
    local add = log.add
    log.add = function(e)
      local i = 2
      while e.argv[i] and e.argv[i]:sub(1, 1) == '-' do
        i = i + (VALUE[e.argv[i]] and 2 or 1)
      end
      table.insert(_G.CALLS, table.concat(vim.list_slice(e.argv, i), ' '))
      add(e)
    end]=])
end

--- How many recorded commands start with each prefix.
local function count_calls(prefixes)
  local out = {}
  for _, c in ipairs(child.lua_get('_G.CALLS')) do
    for _, p in ipairs(prefixes) do
      if c:sub(1, #p) == p then
        out[p] = (out[p] or 0) + 1
      end
    end
  end
  return out
end

local SECTIONS = {
  'changes -s pending',
  'fstat -Ro',
  'diff -sa',
  'describe -S',
  'changes -m1 -s submitted -l #have',
  'changes -s submitted -l -m',
}

--- Open the view and let every startup query finish before counting.
local function open_view_quiet()
  open_view()
  H.wait_idle(child)
  vim.uv.sleep(500)
  wait(('not (%s).loading'):format(view_expr(root)))
  track_calls()
end

--- Record the p4 commands run from now on, each as "subcommand args…" (global flags left out).
--- Calling it again starts a new record.
local function track_calls()
  child.lua([=[_G.CALLS = {}
    if _G.CALLS_HOOKED then return end
    _G.CALLS_HOOKED = true
    local VALUE = { ['-c'] = true, ['-u'] = true, ['-p'] = true, ['-x'] = true, ['-H'] = true,
      ['-d'] = true, ['-P'] = true, ['-C'] = true }
    local log = require('perforated.core.log')
    local add = log.add
    log.add = function(e)
      local i = 2
      while e.argv[i] and e.argv[i]:sub(1, 1) == '-' do
        i = i + (VALUE[e.argv[i]] and 2 or 1)
      end
      table.insert(_G.CALLS, table.concat(vim.list_slice(e.argv, i), ' '))
      add(e)
    end]=])
end

--- How many recorded commands start with each prefix.
local function count_calls(prefixes)
  local out = {}
  for _, c in ipairs(child.lua_get('_G.CALLS')) do
    for _, p in ipairs(prefixes) do
      if c:sub(1, #p) == p then
        out[p] = (out[p] or 0) + 1
      end
    end
  end
  return out
end

local SECTIONS = {
  'changes -s pending',
  'fstat -Ro',
  'diff -sa',
  'describe -S',
  'changes -m1 -s submitted -l #have',
  'changes -s submitted -l -m',
}

--- Open the view and let every startup query finish before counting.
local function open_view_quiet()
  open_view()
  H.wait_idle(child)
  vim.uv.sleep(500)
  wait(('not (%s).loading'):format(view_expr(root)))
  track_calls()
end

--- Wrap p4 so that, once the flag file exists, each `fstat -Ro` answers `secs` after it asked
--- the server (its answer is as of the start).
local function slow_opened(secs, runner)
  return wrap_p4(
    ([[case "$*" in *"fstat -Ro"*) [ -e "$FLAG" ] && { %s "$@" > "$FLAG.$$"; rc=$?; sleep %s; cat "$FLAG.$$"; exit $rc; };; esac]]):format(
      P.p4,
      secs
    ),
    runner
  )
end

T['client view']['a sync with the view open asks for the opened files once'] = function()
  local flag = slow_opened(1)
  open_view_quiet()
  H.write(flag, '')
  -- No "resolve now?" pop-up for the fixture's unresolved file.
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { sync = { resolve_prompt = false } })
    require('perforated.config').reload()
    require('perforated.ui.prompt').confirm = function() return 1 end; _G.r = nil
    require('perforated.ops').sync(require('perforated').workspace(), {}, function(ok) _G.r = ok end)]]
  )
  wait('_G.r ~= nil', 10000)
  vim.uv.sleep(800) -- room for anything else that would run
  wait(('not (%s).loading'):format(view_expr(root)))
  -- The view's refresh after the sync shares the sync's own query.
  H.eq(count_calls({ 'fstat -Ro' }), { ['fstat -Ro'] = 1 })
end

T['client view']['a change while the opened files are being asked for: the older answer is not kept'] = function()
  local flag = slow_opened(1)
  open_view_quiet()
  H.write(flag, '')
  -- Started before the edit, so its answer doesn't have d.txt: neither the view nor the
  -- opened files may take it. (With the view's timeout, so only the change keeps the view
  -- from sharing it.)
  child.lua([[require('perforated.poll').refresh(require('perforated').workspace(),
    { timeout = require('perforated.config').get().runner.timeout })]])
  child.lua(
    ("require('perforated.checkout').edit(require('perforated').workspace(), { %q })"):format(
      root .. '/d.txt'
    )
  )
  local in_view = ([[(function() local d = (%s).data
    for _, r in ipairs(d.opened or {}) do if r.depotFile == '//depot/d.txt' then return true end end
    return false
  end)()]]):format(view_expr(root))
  wait(in_view, 8000)
  -- The older query ends after the change's answer: d.txt stays.
  wait(
    [[#vim.tbl_filter(function(e) return vim.tbl_contains(e.argv, '-Ro') end,
    require('perforated.core.log').entries()) > 0]],
    5000
  )
  H.wait_idle(child)
  vim.uv.sleep(500)
  H.eq(child.lua_get(in_view), true)
  H.eq(child.lua_get([[require('perforated').workspace().opened['//depot/d.txt'] ~= nil]]), true)
  -- (and no news from the older answer, which would re-read every opened file again)
  H.eq(count_calls({ 'fstat -Ro' }), { ['fstat -Ro'] = 1 })
end

T['client view']['F5 during a background query of the opened files keeps its own timeout'] = function()
  local flag = slow_opened(1.5, { timeout = 5000, background_timeout = 500 })
  open_view_quiet()
  H.write(flag, '')
  child.lua([[require('perforated.poll').refresh(require('perforated').workspace())]]) -- 500 ms
  f5()
  H.eq(has_line('refresh failed'), false, view_text())
  H.eq(has_line('b.txt') and has_line('a.txt'), true, view_text())
end

local function row_of(text)
  for _, l in ipairs(lines()) do
    if l:find(text, 1, true) then
      return l
    end
  end
end

--- Set `poll.reuse` (seconds) in the child.
local function set_reuse(secs)
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { poll = { reuse = ... } })
    require('perforated.config').reload()]],
    { secs }
  )
end

--- Open `rel` in a buffer and wait until it has its state.
local function open_file(rel, status)
  child.cmd('edit ' .. root .. '/' .. rel)
  wait(([[(require('perforated.buffer').get() or {}).status == %q]]):format(status))
  vim.uv.sleep(300) -- room for a query it would still run
  H.wait_idle(child)
end

T['client view']['opening a file just refreshed asks nothing; an older record is asked again'] = function()
  open_view_quiet() -- its refresh fetched a.txt's record moments ago
  open_file('a.txt', 'opened')
  H.eq(count_calls({ 'fstat' }), {}) -- (nor when its buffer is entered)
  -- Older than `poll.reuse`: asked again.
  set_reuse(1)
  vim.uv.sleep(1100)
  child.cmd('bwipeout')
  track_calls()
  open_file('a.txt', 'opened')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 })
end

--- Set `poll` options in the child (a long interval: the timer never fires in a test).
local function set_poll(opts)
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { poll = ... })
    require('perforated.config').reload()]],
    { opts }
  )
end

--- Enter d.txt, then `rel`'s buffer again, and let what that asks finish.
local function reenter(rel)
  child.cmd('buffer ' .. root .. '/d.txt')
  child.cmd('buffer ' .. root .. '/' .. rel)
  vim.uv.sleep(300)
  H.wait_idle(child)
end

T['client view']['entering an untouched file asks nothing while the poll runs; a moved one at once'] = function()
  set_poll({ interval = 3600, reuse = 0, bufenter_throttle = 1 })
  open_file('b.txt', 'opened')
  vim.uv.sleep(1100) -- (past the throttle: it isn't what holds the fstat back)
  track_calls()
  reenter('b.txt')
  H.eq(count_calls({ 'fstat' }), {})
  -- Rewritten outside Neovim (a sync from a terminal): asked on entering, the throttle or not.
  set_poll({ bufenter_throttle = 60 })
  local t = os.time() + 5
  vim.uv.fs_utime(root .. '/b.txt', t, t)
  reenter('b.txt')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 })
end

T['client view']['a file rewritten outside and reloaded by Neovim is asked about on entering'] = function()
  set_poll({ interval = 3600, reuse = 0 })
  open_file('b.txt', 'opened')
  H.write(root .. '/b.txt', 'rewritten elsewhere\n')
  local t = os.time() + 5
  vim.uv.fs_utime(root .. '/b.txt', t, t)
  child.cmd('checktime') -- (autoread: the buffer reloads)
  H.eq(child.lua_get('vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]'), 'rewritten elsewhere')
  track_calls()
  reenter('b.txt')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 })
end

T['client view']['saving a file yourself is no reason to ask about it on entering'] = function()
  set_poll({ interval = 3600, reuse = 0, bufenter_throttle = 1 })
  open_file('b.txt', 'opened')
  child.cmd('call setline(1, "b2") | write')
  vim.uv.sleep(1100)
  H.wait_idle(child)
  track_calls()
  reenter('b.txt')
  H.eq(count_calls({ 'fstat' }), {})
end

T['client view']['an untouched file is asked again once its record is bufenter_max_age old'] = function()
  set_poll({ interval = 3600, reuse = 0, bufenter_max_age = 1, bufenter_throttle = 1 })
  open_file('b.txt', 'opened')
  vim.uv.sleep(1100)
  track_calls()
  reenter('b.txt')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 }) -- (one batch: d.txt's too)
end

T['client view']['with the poll off, entering a buffer asks as before (throttled)'] = function()
  set_poll({ interval = 0, reuse = 0, bufenter_throttle = 1 })
  open_file('b.txt', 'opened')
  vim.uv.sleep(1100)
  track_calls()
  reenter('b.txt')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 }) -- (one batch: b.txt and d.txt)
  reenter('b.txt')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 }) -- (within bufenter_throttle)
end

T['client view']['after a change, a file just refreshed is asked again'] = function()
  open_view_quiet()
  -- A change that names no file's state still means the records may be out of date.
  child.lua(
    [[require('perforated.checkout').changed(require('perforated').workspace(), { changes = true })]]
  )
  open_file('a.txt', 'opened')
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 })
end

T['client view']['a changelist just created is in the next changelist list'] = function()
  open_view_quiet() -- its refresh kept the pending changelists
  child.lua([[_G.cl, _G.list = nil, nil
    local p4, ws = require('perforated.p4'), require('perforated').workspace()
    p4.new_change(ws, 'Brand new', function(cl)
      _G.cl = cl
      p4.pending_changes(ws, function(c) _G.list = vim.tbl_map(function(r) return r.change end, c) end,
        nil, { reuse = true })
    end)]])
  wait('_G.list ~= nil')
  H.eq(vim.tbl_contains(child.lua_get('_G.list'), child.lua_get('_G.cl')), true)
end

T['client view']['the opened-files picker right after a refresh asks nothing'] = function()
  open_view_quiet()
  child.lua(
    [[_G.items = nil
    require('perforated.lists').opened_items(require('perforated').workspace(), function(items) _G.items = items end)]]
  )
  wait('_G.items ~= nil')
  H.eq(child.lua_get('#_G.items') > 0, true)
  -- (its changed markers still ask: `diff -sa`)
  H.eq(count_calls({ 'changes -s pending', 'fstat' }), {})
  -- With `poll.reuse = 0` it always asks.
  set_reuse(0)
  child.lua(
    [[_G.items = nil
    require('perforated.lists').opened_items(require('perforated').workspace(), function(items) _G.items = items end)]]
  )
  wait('_G.items ~= nil')
  H.eq(
    count_calls({ 'changes -s pending', 'fstat -Ro' }),
    { ['changes -s pending'] = 1, ['fstat -Ro'] = 1 }
  )
end

--- Run the background check and wait until it and the view's refresh after it are done.
local function probe()
  child.lua([[require('perforated.poll').probe(require('perforated').workspace())]])
  vim.uv.sleep(300) -- (the view's 150 ms settle)
  H.wait_idle(child)
  wait(('not (%s).loading'):format(view_expr(root)))
end

--- From now on, record the paths each changed-markers query asks about ('all': every file).
local function track_marker_queries()
  child.lua([[_G.MARKERS = {}
    if _G.MARKERS_HOOKED then return end
    _G.MARKERS_HOOKED = true
    local m = require('perforated.modified')
    local query = m.query
    m.query = function(ws, paths, cb)
      table.insert(_G.MARKERS, paths and vim.tbl_map(function(p)
        return vim.fs.basename(p)
      end, paths) or 'all')
      return query(ws, paths, cb)
    end]])
end

T['client view']['a description edited elsewhere refreshes the changelists only'] = function()
  open_view()
  probe() -- baseline
  track_calls()
  track_marker_queries()
  local spec = server:p4({ 'change', '-o', '2' }, { client = 'alice_ws', cwd = root }).stdout
  server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = (spec:gsub('Fix parser', 'Fix the parser')) }
  )
  probe()
  H.eq(has_line('Fix the parser'), true, view_text())
  -- No shelves, no changed markers, no submitted list: only the changelists were asked again.
  H.eq(child.lua_get('_G.MARKERS'), {})
  H.eq(count_calls({ 'describe -S', 'diff -sa', 'changes -s submitted -l -m' }), {})
end

T['client view']['a file opened elsewhere re-checks only that file'] = function()
  open_view()
  probe()
  track_calls()
  track_marker_queries()
  server:p4({ 'edit', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  probe()
  H.eq(has_line('d.txt'), true, view_text())
  H.eq(child.lua_get('_G.MARKERS'), { { 'd.txt' } })
  H.eq(count_calls({ 'describe -S', 'changes -s submitted -l -m' }), {})
  -- Reverted elsewhere: it drops out without a marker query; it may have been submitted, so
  -- Recent submitted is asked again.
  track_calls()
  track_marker_queries()
  server:p4({ 'revert', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  probe()
  H.eq(has_line('d.txt'), false, view_text())
  for _, asked in ipairs(child.lua_get('_G.MARKERS')) do
    H.eq(asked, {}) -- (nothing to ask: no p4 call)
  end
  H.eq(count_calls({ 'describe -S', 'diff -sa' }), {})
  H.eq(count_calls({ 'changes -s submitted -l -m' }), { ['changes -s submitted -l -m'] = 1 })
end

T['client view']['a changelist gone elsewhere asks the submitted list, a new shelf only its own'] = function()
  local out = server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = 'Change: new\nDescription:\n\tShort-lived\n' }
  ).stdout
  local cl = out:match('Change (%d+) created')
  open_view()
  probe()
  track_calls()
  server:p4({ 'change', '-d', cl }, { client = 'alice_ws', cwd = root })
  probe()
  H.eq(has_line('Short-lived'), false, view_text())
  H.eq(count_calls({ 'describe -S', 'diff -sa' }), {})
  H.eq(count_calls({ 'changes -s submitted -l -m' }), { ['changes -s submitted -l -m'] = 1 })
  -- b.txt shelved elsewhere into a new changelist: one shelf query, for that changelist.
  out = server:p4(
    { 'change', '-i' },
    { client = 'alice_ws', cwd = root, stdin = 'Change: new\nDescription:\n\tShelf elsewhere\n' }
  ).stdout
  local cl2 = out:match('Change (%d+) created')
  server:p4({ 'reopen', '-c', cl2, root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'shelve', '-c', cl2 }, { client = 'alice_ws', cwd = root })
  track_calls()
  probe()
  local shelves = vim.tbl_filter(function(c)
    return c:sub(1, 11) == 'describe -S'
  end, child.lua_get('_G.CALLS'))
  H.eq(#shelves, 1, vim.inspect(shelves))
  H.eq(shelves[1]:match('%d+$'), cl2)
end

--- Whether the view marks `rel` as changed.
local function marked(rel)
  return child.lua_get(
    ([[(%s.data.modified or {})[require('perforated.p4').key(require('perforated').workspace(), %q)] == true]]):format(
      view_expr(root),
      root .. '/' .. rel
    )
  )
end

T['client view']['a file edited outside Neovim is marked at the next background check'] = function()
  open_view()
  probe()
  H.eq(marked('b.txt'), false)
  -- Nothing edited: no marker is asked again.
  track_calls()
  track_marker_queries()
  probe()
  H.eq(child.lua_get('_G.MARKERS'), {})
  H.eq(count_calls({ 'diff -sa' }), {})
  -- Edited by another program: only it is asked, and it shows as changed.
  H.write(root .. '/b.txt', 'b1 edited elsewhere\n')
  probe()
  wait(
    ([[(%s.data.modified or {})[require('perforated.p4').key(require('perforated').workspace(), %q)] == true]]):format(
      view_expr(root),
      root .. '/b.txt'
    )
  )
  H.eq(child.lua_get('_G.MARKERS'), { { 'b.txt' } })
  -- Its stats are the new baseline: the next check asks nothing.
  track_marker_queries()
  probe()
  H.eq(child.lua_get('_G.MARKERS'), {})
  -- <F5> still asks every marker.
  f5()
  H.eq(child.lua_get('_G.MARKERS'), { 'all' })
  H.eq(marked('b.txt'), true)
end

--- Open the view quietly, its markers going to the workspace's cache even for files the test
--- set-up wrote a moment ago (`modified.SETTLED_S`).
local function open_view_cached()
  child.lua([[require('perforated.modified').SETTLED_S = -60]])
  open_view_quiet()
end

--- `lists.opened_items` (the opened-files picker, `:P4 opened`); waits for its answer.
local function opened_items()
  child.lua(
    [[_G.items = nil
    require('perforated.lists').opened_items(require('perforated').workspace(), function(items) _G.items = items end)]]
  )
  wait('_G.items ~= nil')
end

--- From now on, record the changelist queries sent (describe, fstat, opened) and the most of
--- them in flight at once (`_G.MAXIN`: 1 = one after another).
local function track_overlap()
  child.lua([=[_G.SENT, _G.IN, _G.MAXIN = {}, 0, 0
    if _G.OVERLAP_HOOKED then return end
    _G.OVERLAP_HOOKED = true
    local ws = require('perforated').workspace()
    local run = ws.run
    local WATCH = { describe = true, fstat = true, opened = true }
    ws.run = function(self, args, opts, cb)
      if not WATCH[args[1]] then
        return run(self, args, opts, cb)
      end
      table.insert(_G.SENT, table.concat(args, ' '))
      _G.IN = _G.IN + 1
      _G.MAXIN = math.max(_G.MAXIN, _G.IN)
      return run(self, args, opts, function(res)
        _G.IN = _G.IN - 1
        cb(res)
      end)
    end]=])
end

--- The recorded queries that start with `prefix`.
local function sent(prefix)
  return vim.tbl_filter(function(c)
    return c:sub(1, #prefix) == prefix
  end, child.lua_get('_G.SENT'))
end

T['client view']['the submit confirmation asks the files and the shelf at once'] = function()
  track_overlap()
  child.lua([[_G.menu = nil
    require('perforated.ui.float').menu = function(o) _G.menu = o end
    require('perforated.ops').submit(require('perforated').workspace(), '2')]])
  wait('_G.menu ~= nil')
  local header = table.concat(child.lua_get('_G.menu.header'), '\n')
  H.neq(header:find('Fix parser', 1, true), nil)
  H.neq(header:find('1 file(s)', 1, true), nil)
  H.neq(header:find('1 shelved file(s)', 1, true), nil)
  H.eq(child.lua_get('_G.MAXIN'), 2)
  -- Only the changelist's files, not every opened file.
  H.eq(#sent('fstat -Ro -e 2 '), 1)
  H.eq(#sent('fstat'), 1)
end

T['client view']['deleting a changelist asks it, its shelf and its files at once'] = function()
  track_overlap()
  child.lua([[_G.msg = nil
    require('perforated.ui.prompt').confirm = function(msg) _G.msg = msg; return 3 end
    require('perforated.ops').delete_change(require('perforated').workspace(), '2')]])
  wait('_G.msg ~= nil')
  local msg = child.lua_get('_G.msg')
  H.neq(msg:find('Delete CL 2 (Fix parser)?', 1, true), nil)
  H.neq(msg:find('1 opened file(s) and 1 shelved file(s)', 1, true), nil)
  H.eq(child.lua_get('_G.MAXIN'), 2)
  H.eq(sent('describe'), { 'describe -S -s 2' })
  H.eq(opened()['//depot/a.txt'], '2') -- (cancelled: nothing changed)
end

T['client view']['re-shelving a changelist asks its shelf and its files at once'] = function()
  track_overlap()
  child.lua([[_G.msg = nil
    require('perforated.ui.prompt').confirm = function(msg) _G.msg = msg; return 2 end
    require('perforated.ops').shelve(require('perforated').workspace(), '2')]])
  wait('_G.msg ~= nil')
  H.neq(child.lua_get('_G.msg'):find('already has 1 shelved file(s)', 1, true), nil)
  H.eq(child.lua_get('_G.MAXIN'), 2)
  H.eq(#sent('opened -c 2'), 1)
end

T['client view']['K on a pending changelist asks it and its shelf at once'] = function()
  track_overlap()
  child.lua([[_G.got = nil
    require('perforated.views.change_info').fetch(require('perforated').workspace(),
      { change = '2', status = 'pending' }, function(d, shelved)
        _G.got = { desc = d.rec.desc, files = #d.files, shelved = #shelved }
      end)]])
  wait('_G.got ~= nil')
  H.eq(child.lua_get('_G.got'), { desc = 'Fix parser\nsecond line\n', files = 1, shelved = 1 })
  H.eq(child.lua_get('_G.MAXIN'), 2)
end

T['client view']['the describe view of a pending changelist asks only its own files'] = function()
  track_overlap()
  child.cmd('P4 describe 2')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('a.txt', 1, true) ~= nil]]
  )
  H.wait_idle(child)
  H.eq(#sent('fstat -Ro -e 2 '), 1)
  H.eq(#sent('fstat'), 1)
  H.eq(child.lua_get('_G.MAXIN'), 2) -- (its shelf and its files)
end

--- Shelve CL 2 with `shelve` options, answering `choice` to the replace question; returns the
--- message, the question asked and the shelve command's arguments.
local function shelve_cl2(opts, choice)
  child.lua(
    [=[_G.note, _G.asked, _G.shelve_args, _G.shelved = nil, nil, nil, nil
    vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { shelve = ... })
    require('perforated.config').reload()
    local choice = select(2, ...)
    require('perforated.ui.prompt').confirm = function(msg) _G.asked = msg; return choice end
    local toast = require('perforated.ui.toast')
    local notify = toast.notify
    toast.notify = function(msg, ...)
      if msg:find('shelve', 1, true) then _G.note = msg end
      return notify(msg, ...)
    end
    local ws = require('perforated').workspace()
    local run = ws.run
    ws.run = function(self, args, ...)
      if args[1] == 'shelve' then _G.shelve_args = args end
      return run(self, args, ...)
    end
    require('perforated.ops').shelve(ws, '2', nil, function(ok) _G.shelved = ok end)]=],
    { opts, choice }
  )
  wait('_G.shelved ~= nil')
  return child.lua_get('_G.note'), child.lua_get('_G.asked'), child.lua_get('_G.shelve_args')
end

--- The files in CL 2's shelf (depot paths).
local function shelf_cl2()
  local out =
    server:p4({ '-ztag', 'describe', '-S', '-s', '2' }, { client = 'alice_ws', cwd = root }).stdout
  local files = {}
  for f in out:gmatch('%.%.%. depotFile%d+ (%S+)') do
    files[#files + 1] = f
  end
  table.sort(files)
  return files
end

T['client view']["shelve.unchanged = 'leave' shelves only the changed files"] = function()
  server:p4({ 'edit', '-c', '2', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  local note, _, args = shelve_cl2({ unchanged = 'leave' }, 1)
  H.eq(note, '[perforated] shelve: 1 file(s) (1 unchanged, not shelved)')
  H.eq(args, { 'shelve', '-f', '-a', 'leaveunchanged', '-c', '2' })
  H.eq(shelf_cl2(), { '//depot/a.txt' })
  H.eq(opened()['//depot/d.txt'], '2') -- (still opened)
end

T['client view']['an unchanged file that keeps an older shelved version is said'] = function()
  server:p4({ 'edit', '-c', '2', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'shelve', '-f', '-c', '2' }, { client = 'alice_ws', cwd = root })
  local note = shelve_cl2({ unchanged = 'leave' }, 1)
  H.eq(
    note,
    '[perforated] shelve: 1 file(s) (1 unchanged, not shelved; 1 kept an older shelved version)'
  )
  H.eq(shelf_cl2(), { '//depot/a.txt', '//depot/d.txt' })
end

T['client view']['replace all says unchanged files leave the shelf'] = function()
  -- d.txt shelved, then reverted: the shelf holds a file no longer opened in CL 2.
  server:p4({ 'edit', '-c', '2', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'shelve', '-f', '-c', '2' }, { client = 'alice_ws', cwd = root })
  server:p4({ 'revert', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  local _, asked = shelve_cl2({ unchanged = 'leave' }, 3)
  H.neq(asked:find('Replace all also drops unchanged files from the shelf.', 1, true), nil)
  _, asked = shelve_cl2({ unchanged = 'shelve' }, 3)
  H.eq(asked:find('unchanged', 1, true), nil)
end

T['client view']['shelve.parallel passes the upload threads'] = function()
  local _, _, args = shelve_cl2({ parallel = 4 }, 1)
  H.eq(args, { 'shelve', '-f', '--parallel=threads=4', '-c', '2' })
  _, _, args = shelve_cl2({ parallel = 0 }, 1)
  H.eq(args, { 'shelve', '-f', '-c', '2' })
end

T['client view']['the opened-files list and the describe view take markers from the cache'] = function()
  open_view_cached() -- (its markers went to the workspace's cache)
  track_marker_queries()
  opened_items()
  child.cmd('P4 describe 2')
  wait(
    [[table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('● edit', 1, true) ~= nil]]
  )
  H.eq(count_calls({ 'diff -sa' }), {})
  -- One file edited (outside Neovim): only it is asked, once; then the cache answers again.
  H.write(root .. '/b.txt', 'b1 edited elsewhere\n')
  opened_items()
  H.eq(child.lua_get('_G.MARKERS'), { { 'b.txt' } })
  opened_items()
  H.eq(child.lua_get('_G.MARKERS'), { { 'b.txt' } })
  -- :P4 refresh asks every marker anew.
  child.cmd('tabfirst')
  child.cmd('P4 refresh')
  vim.uv.sleep(400)
  H.wait_idle(child)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(child.lua_get('_G.MARKERS[#_G.MARKERS]'), 'all')
end

T['client view']['the first refresh caches files modified a while ago, not one just written'] = function()
  -- (a fresh Neovim: the view's first refresh asks before the opened files are known)
  local old = os.time() - 600
  for _, rel in ipairs({ 'a.txt', 'c.txt' }) do
    vim.uv.fs_utime(root .. '/' .. rel, old, old)
  end
  H.write(root .. '/b.txt', 'b1 just now\n')
  open_view_quiet()
  track_marker_queries()
  opened_items()
  H.eq(child.lua_get('_G.MARKERS'), { { 'b.txt' } })
end

T['client view']['an opened file against its base: the identical check asks no diff -sr'] = function()
  open_view_cached() -- (its markers went to the workspace's cache)
  child.lua(
    [[_G.same = nil
    local root = ...
    local ws = require('perforated').workspace()
    local function pair(rel)
      return { left = { spec = '//depot/' .. rel .. '#1' }, right = { path = root .. '/' .. rel } }
    end
    require('perforated.same').check(ws, { pair('a.txt'), pair('b.txt') }, function(s) _G.same = s end)]],
    { root }
  )
  wait('_G.same ~= nil')
  H.eq(child.lua_get('_G.same'), { false, true }) -- a.txt edited, b.txt as checked out
  H.eq(count_calls({ 'diff -s' }), {})
end

T['client view']['the hunks list prints no base of an unchanged file'] = function()
  open_view_cached() -- (its markers went to the workspace's cache)
  child.lua(
    [[_G.printed = {}
    local p4 = require('perforated.p4')
    local batch = p4.print_batch
    p4.print_batch = function(ws, specs, ...)
      vim.list_extend(_G.printed, specs)
      return batch(ws, specs, ...)
    end
    _G.items = nil
    require('perforated.lists').all_hunk_items(require('perforated').workspace(), function(items) _G.items = items end)]]
  )
  wait('_G.items ~= nil')
  -- b.txt and c.txt are opened unchanged: only a.txt's base is printed.
  H.eq(child.lua_get('_G.printed'), { '//depot/a.txt#1' })
  H.eq(child.lua_get('#_G.items') > 0, true)
end

--- `:P4 hunks` over every opened file; a.txt (opened, edited) is the one with a base to print.
local function hunk_items(before)
  child.lua(
    [[_G.items = nil
    require('perforated.core.cache').content():clear()
    ]]
      .. (before or '')
      .. [[
    require('perforated.lists').all_hunk_items(require('perforated').workspace(), function(items) _G.items = items end)]]
  )
  wait('_G.items ~= nil')
end

T['client view']['the hunks list caches a base at its real size'] = function()
  open_view_cached()
  hunk_items()
  -- a.txt#1 is "a1\n": its bytes, and 40 for each line (the Lua string), as `print` counts.
  H.eq(
    child.lua_get([[(function()
      local ws = require('perforated').workspace()
      local node = require('perforated.core.cache').content().map[ws:server_key() .. '|//depot/a.txt#1']
      return node and node.bytes
    end)()]]),
    3 + 40
  )
end

T['client view']['a print of a base the hunks list is printing waits for its answer'] = function()
  open_view_cached()
  track_calls()
  -- A file's own print (its change signs, a diff) asked once the hunks list's print is out.
  hunk_items([[local ws = require('perforated').workspace()
    local run = ws.run
    ws.run = function(self, args, opts, ...)
      local r = run(self, args, opts, ...)
      if args[1] == 'print' and opts and opts.stdin then
        require('perforated.p4').print(ws, '//depot/a.txt#1', {}, function(l) _G.alone = l end)
      end
      return r
    end]])
  wait('_G.alone ~= nil')
  H.eq(child.lua_get('_G.alone'), { 'a1' })
  H.eq(#vim.tbl_filter(function(c)
    return c:find('^print') ~= nil
  end, child.lua_get('_G.CALLS')), 1)
end

T['client view']['a new base revision asks the marker again, the file untouched'] = function()
  open_view_cached() -- (its markers went to the workspace's cache)
  track_marker_queries()
  -- c.txt (opened, stale) synced to #2 from another terminal: its file isn't rewritten (it's
  -- opened; it now needs resolving), but its base moved.
  server:p4({ 'sync', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  child.lua(
    [[_G.done = nil
    require('perforated.poll').refresh(require('perforated').workspace(), {}, function() _G.done = true end)]]
  )
  wait('_G.done')
  opened_items()
  H.eq(child.lua_get('_G.MARKERS'), { { 'c.txt' } })
end

T['client view']['with the view closed, an edit and a revert ask for that file once each'] = function()
  child.cmd('edit ' .. root .. '/d.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'clean']])
  -- The opened files known (the startup check's refresh; off in these tests).
  child.lua([[require('perforated.poll').refresh(require('perforated').workspace())]])
  wait([[require('perforated').workspace().opened ~= nil]])
  H.wait_idle(child)
  vim.uv.sleep(500)
  local function status_after(fn, status, n)
    track_calls()
    child.lua(
      ("require('perforated.checkout').%s(require('perforated').workspace(), { %q })"):format(
        fn,
        root .. '/d.txt'
      )
    )
    wait(([[(require('perforated.buffer').get() or {}).status == %q]]):format(status))
    vim.uv.sleep(800) -- room for anything else that would run
    -- One `fstat` of d.txt (the poll's follow-up), for its buffer and the opened files alike;
    -- none after an edit, whose own answer gives the record (B12b).
    H.eq(count_calls({ 'fstat' }), n > 0 and { fstat = n } or {})
  end
  status_after('edit', 'opened', 0)
  H.eq(child.lua_get([[require('perforated').workspace().opened['//depot/d.txt'].action]]), 'edit')
  status_after('revert', 'clean', 1)
  H.eq(child.lua_get([[require('perforated').workspace().opened['//depot/d.txt'] == nil]]), true)
end

T['client view']['after a move the view shows the new name, asking for the two files only'] = function()
  child.cmd('edit ' .. root .. '/b.txt')
  wait([[(require('perforated.buffer').get() or {}).status == 'opened']])
  open_view_quiet()
  child.lua(
    ([[_G.r = nil; require('perforated.ops').move(vim.fn.bufnr(%q), %q, function(ok) _G.r = ok end)]]):format(
      root .. '/b.txt',
      root .. '/b2.txt'
    )
  )
  wait('_G.r == true')
  wait(([[(function() local d = (%s).data
    for _, r in ipairs(d.opened or {}) do if r.depotFile == '//depot/b2.txt' then return true end end
  end)()]]):format(view_expr(root)))
  vim.uv.sleep(800)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.neq(row_of('b2.txt'):find('move/add', 1, true), nil, view_text())
  H.neq(row_of('b.txt  #'):find('move/delete', 1, true), nil, view_text())
  H.eq(count_calls({ 'fstat -Ro' }), {})
end

T['client view']['after an edit the view asks for pending CLs and that file only'] = function()
  open_view_quiet()
  child.lua(
    ("require('perforated.checkout').edit(require('perforated').workspace(), { %q })"):format(
      root .. '/d.txt'
    )
  )
  wait(([[(function() local d = (%s).data
    for _, r in ipairs(d.opened or {}) do if r.depotFile == '//depot/d.txt' then return true end end
  end)()]]):format(view_expr(root)))
  vim.uv.sleep(800) -- room for anything else that would run
  -- The opened files: none asked; p4 edit's answer gives d.txt's record (B12b), not even one
  -- `fstat` of it, let alone of every opened file.
  H.eq(count_calls(SECTIONS), { ['changes -s pending'] = 1, ['diff -sa'] = 1 })
  H.eq(count_calls({ 'fstat' }), {})
  H.eq(row_of('d.txt'):find('●', 1, true), nil)
  H.neq(row_of('a.txt'):find('●', 1, true), nil) -- markers of other files stay
end

T['client view']['a changed file gets its marker; the others keep theirs'] = function()
  open_view_quiet()
  H.eq(row_of('b.txt'):find('●', 1, true), nil)
  H.write(root .. '/b.txt', 'b changed\n')
  child.lua(
    ("require('perforated.checkout').changed(require('perforated').workspace(), { files = { %q } })"):format(
      root .. '/b.txt'
    )
  )
  wait([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
    if l:find('b.txt', 1, true) then return l:find('●', 1, true) ~= nil end end end)()]])
  H.neq(row_of('a.txt'):find('●', 1, true), nil)
  H.eq(row_of('c.txt'):find('●', 1, true), nil)
  H.eq(count_calls({ 'diff -sa' }), { ['diff -sa'] = 1 })
end

T['client view']['a changelist change re-reads pending CLs and shelves, not files'] = function()
  open_view_quiet()
  local spec = server:p4(
    { '--field', 'Description=Fix the parser', 'change', '-o', '2' },
    { client = 'alice_ws', cwd = root }
  ).stdout
  server:p4({ 'change', '-i' }, { client = 'alice_ws', cwd = root, stdin = spec })
  child.lua(
    [[require('perforated.checkout').changed(require('perforated').workspace(), { changes = true })]]
  )
  wait(
    ([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
    if l:find('Fix the parser', 1, true) then return true end end end)()]]):format(
      view_expr(root)
    )
  )
  vim.uv.sleep(800)
  -- (no opened files either: a changelist change leaves them as they were)
  H.eq(count_calls(SECTIONS), { ['changes -s pending'] = 1, ['describe -S'] = 1 })
  H.eq(count_calls({ 'fstat' }), {})
  H.neq(row_of('a.txt'):find('●', 1, true), nil)
end

T['client view']['after an unshelve the view asks for those files only, not the Sync CL'] = function()
  server:p4({ 'revert', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  child.cmd('edit ' .. root .. '/a.txt') -- a buffer of the file: it becomes opened
  wait(
    [[require('perforated.buffer').get(0) and require('perforated.buffer').get(0).status == 'clean']]
  )
  open_view_quiet()
  H.eq(row_of('a.txt  #'), nil) -- not opened: only the shelf lists it
  child.lua(
    [[require('perforated.ops').unshelve(require('perforated').workspace(), '2', nil, '2', function(ok) _G.r = ok end)]]
  )
  wait('_G.r == true')
  wait(
    ([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
    if l:find('a.txt  #', 1, true) then return l:find('●', 1, true) ~= nil end end end)()]]):format(
      view_expr(root)
    )
  )
  vim.uv.sleep(800)
  -- No `changes -m1 #have` (the whole have list), no submitted list; `diff -sa` for a.txt,
  -- and one `fstat` of it for the view and its buffer.
  H.eq(count_calls(SECTIONS), { ['changes -s pending'] = 1, ['diff -sa'] = 1 })
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 })
  -- (given a file list, `-x -`: not every opened file)
  H.eq(
    child.lua_get([[(function()
      local diffs = vim.tbl_filter(function(e)
        return vim.tbl_contains(e.argv or {}, 'diff')
      end, require('perforated.core.log').entries())
      return vim.tbl_contains(diffs[#diffs].argv, '-x')
    end)()]]),
    true
  )
  wait([[(function() for _, b in ipairs(vim.api.nvim_list_bufs()) do
    local st = require('perforated.buffer').get(b)
    if st and st.path:find('a.txt', 1, true) then return st.status == 'opened' end end end)()]])
end

--- The changelists the last `describe -S` asked about.
local function last_describe_cls()
  return child.lua_get([[(function()
    local d = vim.tbl_filter(function(e)
      return e.argv[2] == 'describe' or vim.tbl_contains(e.argv or {}, 'describe')
    end, require('perforated.core.log').entries())
    local argv, out = d[#d].argv, {}
    for _, a in ipairs(argv) do
      if a:match('^%d+$') then out[#out + 1] = a end
    end
    return out
  end)()]])
end

T['client view']['shelving one changelist re-reads its shelf only; the others stay'] = function()
  local cl = server
    :p4({ 'change', '-i' }, {
      client = 'alice_ws',
      cwd = root,
      stdin = 'Change: new\nClient: alice_ws\nDescription:\n\tTweak d\n',
    }).stdout
    :match('Change (%d+)')
  server:p4({ 'edit', '-c', cl, root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  open_view_quiet()
  H.eq(row_of('Shelved (1)') ~= nil, true) -- CL 2's
  child.lua(
    ([[require('perforated.ops').shelve(require('perforated').workspace(), %q, nil, function(ok) _G.r = ok end)]]):format(
      cl
    )
  )
  wait('_G.r == true')
  wait(([[(function() local n = 0
    for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
      if l:find('Shelved (1)', 1, true) then n = n + 1 end end
    return n == 2 end)()]]):format(view_expr(root)))
  vim.uv.sleep(800)
  wait(('not (%s).loading'):format(view_expr(root)))
  -- (one `describe -S` is the shelve's own look at the shelf it may replace)
  H.eq(count_calls(SECTIONS), { ['changes -s pending'] = 1, ['describe -S'] = 2 })
  H.eq(count_calls({ 'fstat' }), {}) -- shelving leaves the opened files as they were
  H.eq(last_describe_cls(), { cl })
end

T['client view']['saving a description re-reads pending CLs, not shelves'] = function()
  open_view_quiet()
  goto_line('CL 2  Fix parser')
  child.type_keys('i')
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('ggA', ' (edited)', '<Esc>', ':w<CR>')
  wait([[vim.bo.filetype ~= 'perforated-description']])
  wait(
    ([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
    if l:find('Fix parser (edited)', 1, true) then return true end end end)()]]):format(
      view_expr(root)
    )
  )
  vim.uv.sleep(800)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(count_calls(SECTIONS), { ['changes -s pending'] = 1, ['fstat -Ro'] = 1 })
  H.eq(row_of('Shelved (1)') ~= nil, true)
end

T['client view']['a listed changelist without a shelf left drops its shelved files'] = function()
  open_view_quiet()
  H.eq(row_of('Shelved (1)') ~= nil, true)
  server:p4({ 'shelve', '-d', '-c', '2' }, { client = 'alice_ws', cwd = root })
  child.lua(
    [[require('perforated.checkout').changed(require('perforated').workspace(), { changes = { '2' } })]]
  )
  wait(
    ([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
    if l:find('Shelved (', 1, true) then return false end end return true end)()]]):format(
      view_expr(root)
    )
  )
end

T['client view']['diff tab: a shelf prints once per tab, also after leaving the tab and back'] = function()
  server:p4({ 'reopen', '-c', '2', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/b.txt', 'b2\n')
  server:p4({ 'shelve', '-f', '-c', '2' }, { client = 'alice_ws', cwd = root })
  open_view()
  goto_line('Shelved (2)')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'CL 2 (shelved)', 'a.txt@=2' })
  H.wait_idle(child)
  vim.uv.sleep(300) -- b.txt's prefetch
  H.wait_idle(child)
  track_calls()
  local function shelf_prints()
    return #vim.tbl_filter(function(c)
      return c:find('^print') and c:find('@=2', 1, true)
    end, child.lua_get('_G.CALLS'))
  end
  local function shown(file)
    wait(([[(function()
      local b = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(0)[3])
      return vim.fs.basename(vim.api.nvim_buf_get_name(b)) == %q
        and vim.b[b].perforated_loaded == true
    end)()]]):format(file))
    H.wait_idle(child)
  end
  child.type_keys('<Tab>') -- b.txt: prefetched
  shown('b.txt@=2')
  H.eq(shelf_prints(), 0)
  child.cmd('tabnew')
  child.cmd('tabprevious')
  child.type_keys('<S-Tab>') -- a.txt: shown before
  shown('a.txt@=2')
  child.type_keys('<Tab>')
  shown('b.txt@=2')
  H.eq(shelf_prints(), 0)
  H.eq(
    child.lua_get(
      [[vim.api.nvim_buf_get_lines(vim.fn.bufnr('perforated:////depot/b.txt@=2'), 0, -1, false)]]
    ),
    { 'b2' }
  )
  -- A new diff tab reads the shelf again.
  child.cmd('tabclose $') -- the other tab
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  print(vim.inspect(child.lua_get('#vim.api.nvim_list_tabpages()')), vim.inspect(lines()))
  goto_line('Shelved (2)')
  child.type_keys('D')
  vim.uv.sleep(1500)
  print(child.lua_get('#vim.api.nvim_list_tabpages()'), child.api.nvim_buf_get_name(0))
  shown('a.txt@=2')
  H.eq(shelf_prints() >= 1, true)
end

--- Shelve a.txt to d.txt in CL 2 (`sizes`: bytes of content for some of them).
local function four_file_shelf(sizes)
  server:p4(
    { 'reopen', '-c', '2', root .. '/b.txt', root .. '/c.txt' },
    { client = 'alice_ws', cwd = root }
  )
  server:p4({ 'edit', '-c', '2', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  for _, f in ipairs({ 'b', 'c', 'd' }) do
    local n = (sizes or {})[f]
    H.write(root .. '/' .. f .. '.txt', n and (('x'):rep(n - 1) .. '\n') or (f .. '2\n'))
  end
  server:p4({ 'shelve', '-f', '-c', '2' }, { client = 'alice_ws', cwd = root })
end

--- Lines of the revision buffer of `spec`, nil when there is none (`bufnr()` would read the
--- name as a pattern).
local function buf_lines(spec)
  local lines = child.lua_get(
    [[(function(name)
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_get_name(b) == name then
          return vim.api.nvim_buf_get_lines(b, 0, -1, false)
        end
      end
    end)(...)]],
    { 'perforated://' .. spec }
  )
  if lines ~= vim.NIL then
    return lines
  end
end

--- Record what `p4.print_batch` is asked for, in `_G.BATCHES`.
local function track_batches()
  child.lua([[_G.BATCHES = {}
    local p4 = require('perforated.p4')
    local batch = p4.print_batch
    if batch then
      p4.print_batch = function(ws, specs, ...)
        table.insert(_G.BATCHES, vim.deepcopy(specs))
        return batch(ws, specs, ...)
      end
    end]])
end

--- Open the diff tab of CL 2's shelf (cursor in the client view on it).
local function open_shelf_tab(n)
  goto_line(('Shelved (%d)'):format(n))
  child.type_keys('D')
  wait((DIFF_TAB:gsub('== 2', '== 3')))
end

local function shown_right(file)
  wait(([[(function()
    local b = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(0)[3])
    return vim.fs.basename(vim.api.nvim_buf_get_name(b)) == %q
      and vim.b[b].perforated_loaded == true
  end)()]]):format(file))
  H.wait_idle(child)
end

local function prints()
  return #vim.tbl_filter(function(c)
    return c:find('^print') ~= nil
  end, child.lua_get('_G.CALLS'))
end

T['client view']['diff tab: the next files print in one call; stepping to them prints nothing'] = function()
  four_file_shelf()
  open_view_quiet()
  track_batches()
  open_shelf_tab(4)
  shown_right('a.txt@=2')
  vim.uv.sleep(300)
  H.wait_idle(child)
  -- a.txt's two sides alone, then b to d (base and shelf) in one call.
  H.eq(child.lua_get('_G.BATCHES'), {
    {
      '//depot/b.txt#1',
      '//depot/b.txt@=2',
      '//depot/c.txt#1', -- alice has #1 (stale)
      '//depot/c.txt@=2',
      '//depot/d.txt@=2', -- (d.txt#1 is cached already: d.txt's buffer read its base)
    },
  })
  H.eq(prints(), 3)
  for _, f in ipairs({ 'b', 'c', 'd' }) do
    child.type_keys('<Tab>')
    shown_right(f .. '.txt@=2')
  end
  H.eq(prints(), 3)
  H.eq(buf_lines('//depot/c.txt@=2'), { 'c2' })
  H.eq(buf_lines('//depot/c.txt#1'), { 'c1' })
end

T['client view']['diff tab: a file over the size limit prints alone when shown'] = function()
  child.lua([[require('perforated.config').set({ diff = { prefetch = { file_max_kb = 1 } } })]])
  four_file_shelf({ c = 3000 })
  open_view_quiet()
  track_batches()
  open_shelf_tab(4)
  shown_right('a.txt@=2')
  vim.uv.sleep(300)
  H.wait_idle(child)
  H.eq(child.lua_get('_G.BATCHES'), {
    { '//depot/b.txt#1', '//depot/b.txt@=2', '//depot/d.txt@=2' },
  })
  child.type_keys('<Tab>')
  shown_right('b.txt@=2')
  local before = prints()
  child.type_keys('<Tab>')
  shown_right('c.txt@=2')
  H.eq(prints(), before + 2) -- c.txt's base and shelf
  H.eq(#buf_lines('//depot/c.txt@=2')[1], 2999)
end

T['client view']['diff tab: prefetch.files = 0 prints only the file shown'] = function()
  child.lua([[require('perforated.config').set({ diff = { prefetch = { files = 0 } } })]])
  four_file_shelf()
  open_view_quiet()
  track_batches()
  open_shelf_tab(4)
  shown_right('a.txt@=2')
  vim.uv.sleep(300)
  H.wait_idle(child)
  H.eq(child.lua_get('_G.BATCHES'), {})
  H.eq(prints(), 2)
end

T['client view']['diff tab: closing it frees its revision buffers and cached revisions'] = function()
  four_file_shelf()
  open_view_quiet()
  local key = child.lua_get([[require('perforated').workspace():server_key()]])
  local cached = ([[require('perforated.core.cache').content():has(%q .. '|' .. ...)]]):format(key)
  -- Loaded before the tab: it stays.
  child.lua(
    [[require('perforated.uri').buffer(require('perforated').workspace(), '//depot/b.txt#1')]]
  )
  wait([[(function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b) == 'perforated:////depot/b.txt#1' then
        return vim.b[b].perforated_loaded == true
      end
    end
  end)()]])
  open_shelf_tab(4)
  shown_right('a.txt@=2')
  vim.uv.sleep(300)
  H.wait_idle(child)
  child.type_keys('<Tab>')
  shown_right('b.txt@=2')
  H.eq(child.lua_get(cached, { '//depot/c.txt#1' }), true) -- prefetched
  child.type_keys('q')
  wait([[vim.bo.filetype == 'perforated']])
  vim.uv.sleep(100)
  H.eq(buf_lines('//depot/a.txt@=2'), nil)
  H.eq(buf_lines('//depot/a.txt#1'), nil)
  H.eq(buf_lines('//depot/b.txt@=2'), nil)
  H.eq(buf_lines('//depot/b.txt#1'), { 'b1' }) -- loaded before the tab
  H.eq(child.lua_get(cached, { '//depot/c.txt#1' }), false)
  H.eq(child.lua_get(cached, { '//depot/a.txt#1' }), false)
  H.eq(child.lua_get(cached, { '//depot/d.txt#1' }), true) -- cached before the tab
end

T['client view']['diff tab: <F5> reads a re-shelved file again, not its base revision'] = function()
  open_view_quiet()
  open_shelf_tab(1)
  shown_right('a.txt@=2')
  H.eq(buf_lines('//depot/a.txt@=2'), { 'a2' })
  local tab, wins = child.api.nvim_get_current_tabpage(), child.api.nvim_tabpage_list_wins(0)
  H.write(root .. '/a.txt', 'a3\n')
  server:p4({ 'shelve', '-f', '-c', '2' }, { client = 'alice_ws', cwd = root })
  track_calls()
  child.type_keys('<F5>')
  wait([[(function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b) == 'perforated:////depot/a.txt@=2' then
        return vim.api.nvim_buf_get_lines(b, 0, -1, false)[1] == 'a3'
      end
    end
  end)()]])
  H.wait_idle(child)
  local calls = child.lua_get('_G.CALLS')
  local function count(pat)
    return #vim.tbl_filter(function(c)
      return c:find(pat, 1, true) ~= nil
    end, calls)
  end
  H.eq(count('print -q //depot/a.txt@=2'), 1)
  H.eq(count('a.txt#1'), 0) -- the base: a numbered revision, kept
  H.eq(count('describe -S'), 1) -- the shelf's files
  -- The same tab and windows.
  H.eq(child.api.nvim_get_current_tabpage(), tab)
  H.eq(child.api.nvim_tabpage_list_wins(0), wins)
  H.eq(child.lua_get('#vim.api.nvim_list_tabpages()'), 3)
end

T['client view']['diff tab: <F5> lists files the changelist gained and moves off one it lost'] = function()
  open_view_quiet()
  goto_line('CL 2  Fix parser')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'CL 2', 'a.txt' })
  server:p4({ 'reopen', '-c', '2', root .. '/b.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/b.txt', 'b2\n')
  child.type_keys('<F5>')
  wait([[(function()
    for _, l in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
      if l:find('b.txt', 1, true) then return true end
    end
  end)()]])
  H.eq(right_file(), 'a.txt') -- still on the file shown
  server:p4({ 'revert', root .. '/a.txt' }, { client = 'alice_ws', cwd = root })
  child.type_keys('<F5>')
  wait(
    [[vim.fs.basename(vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(0)[3]))) == 'b.txt']]
  )
  H.eq(
    vim.tbl_filter(function(l)
      return l:find('a.txt', 1, true) ~= nil
    end, lines()),
    {}
  )
end

T['client view']['diff tab: <F5> shows a workspace file as it is on disk'] = function()
  open_view_quiet()
  goto_line('CL 2  Fix parser')
  child.type_keys('D')
  H.eq({ diff_tab_opened() }, { 'CL 2', 'a.txt' })
  local right =
    [[vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(0)[3]), 0, -1, false)]]
  H.eq(child.lua_get(right), { 'a2' })
  H.write(root .. '/a.txt', 'a-disk\n')
  -- (an older mtime would make Neovim miss it within the same second)
  vim.uv.fs_utime(root .. '/a.txt', os.time() + 5, os.time() + 5)
  child.type_keys('<F5>')
  wait(right .. "[1] == 'a-disk'")
end

T['client view']['diff tab: <F5> is in the footer and works from a diff side'] = function()
  open_view_quiet()
  open_shelf_tab(1)
  shown_right('a.txt@=2')
  wait(DIFF_FOOTER .. [[:find('<F5> refresh', 1, true) ~= nil]])
  H.write(root .. '/a.txt', 'a4\n')
  server:p4({ 'shelve', '-f', '-c', '2' }, { client = 'alice_ws', cwd = root })
  child.cmd('wincmd l') -- the left diff side
  child.type_keys('<F5>')
  wait([[(function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if vim.api.nvim_buf_get_name(b) == 'perforated:////depot/a.txt@=2' then
        return vim.api.nvim_buf_get_lines(b, 0, -1, false)[1] == 'a4'
      end
    end
  end)()]])
end

--- Wait until the diff tab's left side shows `file` (basename), loaded.
local function shown_left(file)
  wait(([[(function()
    local b = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_list_wins(0)[2])
    return vim.fs.basename(vim.api.nvim_buf_get_name(b)) == %q
      and vim.b[b].perforated_loaded == true
  end)()]]):format(file))
  H.wait_idle(child)
end

--- The shelf vs workspace tab of CL 2's four files, b.txt and d.txt changed locally.
local function shelf_vs_workspace_tab()
  four_file_shelf()
  H.write(root .. '/b.txt', 'b-local\n')
  H.write(root .. '/d.txt', 'd-local\n')
  open_view_quiet()
  track_batches()
  goto_line('Shelved (4)')
  child.type_keys('w')
  wait((DIFF_TAB:gsub('== 2', '== 3')))
  shown_left('b.txt@=2') -- a.txt and c.txt are identical
  vim.uv.sleep(300)
  H.wait_idle(child)
end

T['client view']['shelf vs workspace: the check is one diff -sl, no prints'] = function()
  shelf_vs_workspace_tab()
  H.neq(table.concat(lines(), '\n'):find('Identical (2)', 1, true), nil)
  local calls = child.lua_get('_G.CALLS')
  H.eq(#vim.tbl_filter(function(c)
    return c == 'diff -f -sl'
  end, calls), 1)
  -- Only the files shown print: a.txt (the first, while the check runs), b.txt (the first
  -- that differs) and, ahead of it, d.txt. (Loading the workspace files prints their bases
  -- for gutter signs: not the tab's.)
  H.eq(child.lua_get('_G.BATCHES'), { { '//depot/d.txt@=2' } })
  local prints = vim.tbl_filter(function(c)
    return c:find('^print') and not c:find('#%d+$')
  end, calls)
  table.sort(prints)
  H.eq(prints, { 'print -q', 'print -q //depot/a.txt@=2', 'print -q //depot/b.txt@=2' })
  child.type_keys('<Tab>')
  shown_left('d.txt@=2')
  H.eq(buf_lines('//depot/d.txt@=2'), { 'd2' })
end

--- The shelf vs workspace tab with all four files changed locally (a … d at rows 3 … 6),
--- the panel's moves debounced by `ms`; `_G.SHOWN` lists the shelved sides shown, in order.
local function four_file_tab(ms)
  four_file_shelf()
  for _, f in ipairs({ 'a', 'b', 'c', 'd' }) do
    H.write(root .. '/' .. f .. '.txt', f .. '-local\n')
  end
  open_view_quiet()
  child.lua(([[require('perforated.diff.tab').SELECT_MS = %d
    _G.SHOWN = {}
    local dv = require('perforated.diff.view')
    local side_buf = dv.side_buf
    dv.side_buf = function(ws, sd, ...)
      if sd.spec then
        table.insert(_G.SHOWN, vim.fs.basename(sd.spec))
      end
      return side_buf(ws, sd, ...)
    end]]):format(ms))
  goto_line('Shelved (4)')
  child.type_keys('w')
  wait((DIFF_TAB:gsub('== 2', '== 3')))
  shown_left('a.txt@=2')
  vim.uv.sleep(ms + 100) -- the panel has been still a while
  H.wait_idle(child)
end

--- Move the panel's cursor to each row in turn, as fast as a held key.
local MOVES = [[for _, row in ipairs({ ... }) do
    vim.api.nvim_win_set_cursor(0, { row, 0 })
    vim.api.nvim_exec_autocmds('CursorMoved', { buffer = 0 })
  end
  return _G.SHOWN]]

T['client view']['diff tab: a quick run of moves shows only the file it stops on'] = function()
  four_file_tab(200)
  -- The first move, after a pause, shows its file at once; the next ones only move the cursor.
  H.eq(child.lua(MOVES, { 4, 5, 6 }), { 'a.txt@=2', 'b.txt@=2' })
  shown_left('d.txt@=2')
  H.eq(child.lua_get('_G.SHOWN'), { 'a.txt@=2', 'b.txt@=2', 'd.txt@=2' })
  H.eq(buf_lines('//depot/c.txt@=2'), nil) -- passed over: never loaded
  -- <Tab> from a diff side steps from the file it is heading to, not the one shown.
  vim.uv.sleep(300)
  child.cmd('wincmd l')
  child.lua([[vim.api.nvim_input('<Tab><Tab>')]])
  shown_left('b.txt@=2')
  H.eq(child.lua_get('_G.SHOWN'), { 'a.txt@=2', 'b.txt@=2', 'd.txt@=2', 'a.txt@=2', 'b.txt@=2' })
end

T['client view']['diff tab: a single move after a pause shows its file at once'] = function()
  four_file_tab(200)
  H.eq(child.lua(MOVES, { 4 }), { 'a.txt@=2', 'b.txt@=2' })
  vim.uv.sleep(300)
  H.eq(child.lua(MOVES, { 5 }), { 'a.txt@=2', 'b.txt@=2', 'c.txt@=2' })
end

T['client view']['identical-files check: files diff -sl does not answer are compared by content'] = function()
  four_file_shelf()
  -- new.txt isn't in the depot (diff -sl says "not on client"); other.txt is a.txt's content
  -- under another name (its answer names a.txt, not other.txt).
  H.write(root .. '/other.txt', 'a2\n')
  child.lua(
    [[_G.CALLS = {}
    local ws = require('perforated').workspace(vim.fn.bufnr())
    local run = ws.run
    ws.run = function(self, args, ...)
      table.insert(_G.CALLS, table.concat(args, ' '))
      return run(self, args, ...)
    end
    require('perforated.same').check(ws, {
      { left = { spec = '//depot/b.txt@=2' }, right = { path = ... .. '/b.txt' } },
      { left = { spec = '//depot/a.txt@=2' }, right = { path = ... .. '/other.txt' } },
      { left = { spec = '//depot/a.txt@=2' }, right = { path = ... .. '/new.txt' } },
      { left = { spec = '//depot/c.txt#1' }, right = { path = ... .. '/c.txt' } },
    }, function(same) _G.SAME = same end)]],
    { root }
  )
  wait('_G.SAME ~= nil')
  H.eq(child.lua_get('_G.SAME'), { true, true, false, false })
  local calls = child.lua_get('_G.CALLS')
  H.eq(calls[1], 'diff -f -sl')
end

T['client view']['shelf vs workspace: an unsaved buffer is compared by content'] = function()
  four_file_shelf()
  child.cmd('edit ' .. root .. '/a.txt')
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'a-unsaved' })
  H.write(root .. '/c.txt', 'c-disk\n')
  child.cmd('edit ' .. root .. '/c.txt')
  child.api.nvim_buf_set_lines(0, 0, -1, false, { 'c2' }) -- as shelved, unsaved
  open_view_quiet()
  goto_line('Shelved (4)')
  child.type_keys('w')
  wait((DIFF_TAB:gsub('== 2', '== 3')))
  shown_left('a.txt@=2')
  -- a.txt differs only in its buffer; c.txt only on disk (its unsaved buffer is as shelved).
  local text = table.concat(lines(), '\n')
  H.neq(text:find('Identical (3)', 1, true), nil)
  H.eq(#vim.tbl_filter(function(l)
    return l:find('c.txt', 1, true) ~= nil
  end, lines()), 1)
end

--- The shelf vs workspace tab with a.txt and b.txt changed in unsaved buffers (compared by
--- content); how many times b.txt printed by itself, by the time it is shown.
local function unsaved_shelf_tab()
  four_file_shelf()
  for _, f in ipairs({ 'a', 'b' }) do
    child.cmd('edit ' .. root .. '/' .. f .. '.txt')
    child.api.nvim_buf_set_lines(0, 0, -1, false, { f .. '-unsaved' })
  end
  open_view_quiet()
  goto_line('Shelved (4)')
  child.type_keys('w')
  wait((DIFF_TAB:gsub('== 2', '== 3')))
  shown_left('a.txt@=2')
  H.neq(table.concat(lines(), '\n'):find('Identical (2)', 1, true), nil)
  child.type_keys('<Tab>')
  shown_left('b.txt@=2')
  return #vim.tbl_filter(function(c)
    return c == 'print -q //depot/b.txt@=2'
  end, child.lua_get('_G.CALLS'))
end

-- (No prefetch: b.txt's content can come only from the check.)
T['client view']['shelf vs workspace: content compared is kept, so showing it prints nothing'] = function()
  child.lua([[require('perforated.config').set({ diff = { prefetch = { files = 0 } } })]])
  H.eq(unsaved_shelf_tab(), 0)
end

T['client view']['shelf vs workspace: check content beyond prefetch.max_kb is not kept'] = function()
  child.lua(
    [[require('perforated.config').set({ diff = { prefetch = { files = 0, max_kb = 0 } } })]]
  )
  H.eq(unsaved_shelf_tab(), 1) -- b.txt wasn't kept: shown, it printed alone
end

T['client view']['diff tab: the first file prints while the identical-files check runs'] = function()
  open_view_quiet()
  child.lua([[_G.ORDER = {}
    local same, p4 = require('perforated.same'), require('perforated.p4')
    local check, print = same.check, p4.print
    same.check = function(ws, list, cb, ...)
      table.insert(_G.ORDER, 'check')
      return check(ws, list, function(r)
        table.insert(_G.ORDER, 'checked')
        cb(r)
      end, ...)
    end
    p4.print = function(ws, spec, ...)
      table.insert(_G.ORDER, 'print ' .. spec)
      return print(ws, spec, ...)
    end]])
  open_shelf_tab(1)
  shown_right('a.txt@=2')
  local order = child.lua_get('_G.ORDER')
  local function at(x)
    for i, o in ipairs(order) do
      if o == x then
        return i
      end
    end
  end
  H.neq(at('print //depot/a.txt@=2'), nil)
  H.eq(at('print //depot/a.txt@=2') < at('checked'), true)
end

T['p4.print_batch'] = MiniTest.new_set({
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

T['p4.print_batch']['matches answers to specs; a missing one prints alone and fails'] = function()
  child.lua([[
    local p4, ws = require('perforated.p4'), require('perforated').workspace()
    _G.res = {}
    p4.print_batch(ws, { '//depot/a.txt#1', '//depot/nope.txt#1', '//depot/a.txt@=2', '//depot/b.txt#head' }, {}, function(got)
      _G.res.got = got
    end)
    -- Asked for meanwhile: waits for the batch's answer.
    p4.print(ws, '//depot/a.txt@=2', {}, function(lines) _G.res.shelf = lines end)
    p4.print(ws, '//depot/nope.txt#1', {}, function(lines, err) _G.res.nope = { lines = lines, err = err } end)
  ]])
  wait([[_G.res.got and _G.res.shelf and _G.res.nope]])
  local res = child.lua_get('_G.res')
  H.eq(res.got, {
    ['//depot/a.txt#1'] = { 'a1' },
    ['//depot/a.txt@=2'] = { 'a2' },
    ['//depot/b.txt#head'] = { 'b1' },
  })
  H.eq(res.shelf, { 'a2' })
  H.eq(res.nope.lines, nil)
  H.neq(res.nope.err, nil)
  H.eq(#vim.tbl_filter(function(e)
    return e.argv[#e.argv] == '//depot/a.txt@=2'
  end, child.lua_get([[require('perforated.core.log').entries()]])), 0)
end

T['client view']['merged events ask for the shelves of every changelist they list'] = function()
  local merged = child.lua_get([[(function()
    local m = require('perforated.views.client')._merge_what
    return {
      m({ changes = { '2' } }, { changes = { '3' } }).changes,
      m({ changes = { '2' } }, { changes = true }).changes,
      m({ changes = {} }, { files = { 'x' } }).changes,
    }
  end)()]])
  H.eq(merged, { { '2', '3' }, true, {} })
  -- Markers are kept only when every merged event with files kept them.
  local keep = child.lua_get([[(function()
    local m = require('perforated.views.client')._merge_what
    return {
      m({ files = { 'a' }, keep_markers = true }, { files = { 'b' }, keep_markers = true }).keep_markers,
      m({ files = { 'a' }, keep_markers = true }, { files = { 'b' } }).keep_markers or false,
      m({ files = { 'a' }, keep_markers = true }, { changes = { '2' } }).keep_markers,
    }
  end)()]])
  H.eq(keep, { true, false, true })
end

--- Whether the view's row of `file` (`<name>  #`) shows the changed marker; nil: no row.
local function marked(file)
  local l = row_of(file .. '  #')
  return l and l:find('●', 1, true) ~= nil
end

T['client view']['after a revert the view re-checks no changed markers'] = function()
  H.write(root .. '/b.txt', 'b2\n') -- changed; c.txt isn't
  open_view_quiet()
  H.eq({ marked('a.txt'), marked('b.txt'), marked('c.txt') }, { true, true, false })
  track_calls()
  child.lua(
    ([[require('perforated.checkout').revert(require('perforated').workspace(), { %q }, false, function(ok) _G.r = ok end)]]):format(
      root .. '/c.txt'
    )
  )
  wait('_G.r == true')
  wait(
    ([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
    if l:find('c.txt  #', 1, true) then return false end end return true end)()]]):format(
      view_expr(root)
    )
  )
  vim.uv.sleep(800)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(count_calls(SECTIONS), { ['changes -s pending'] = 1 })
  H.eq(count_calls({ 'fstat -T' }), { ['fstat -T'] = 1 }) -- of c.txt
  H.eq({ marked('a.txt'), marked('b.txt'), marked('c.txt') }, { true, true, nil })
end

T['client view']['after revert -a the changed file it keeps keeps its marker'] = function()
  H.write(root .. '/b.txt', 'b2\n')
  open_view_quiet()
  track_calls()
  child.lua(
    ([[require('perforated.checkout').revert(require('perforated').workspace(), { %q, %q }, true, function(ok) _G.r = ok end)]]):format(
      root .. '/b.txt',
      root .. '/c.txt'
    )
  )
  wait('_G.r ~= nil')
  wait(
    ([[(function() for _, l in ipairs(vim.api.nvim_buf_get_lines(%s.buf, 0, -1, false)) do
    if l:find('c.txt  #', 1, true) then return false end end return true end)()]]):format(
      view_expr(root)
    )
  )
  vim.uv.sleep(800)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(count_calls(SECTIONS)['diff -sa'], nil)
  H.eq({ marked('b.txt'), marked('c.txt') }, { true, nil })
end

T['client view']['<F5> and events that name nothing re-run every section'] = function()
  open_view_quiet()
  child.type_keys('<F5>')
  vim.uv.sleep(300)
  wait(('not (%s).loading'):format(view_expr(root)))
  local all = {}
  for _, p in ipairs(SECTIONS) do
    all[p] = 1
  end
  H.eq(count_calls(SECTIONS), all)
  track_calls()
  child.lua([[require('perforated.checkout').changed(require('perforated').workspace())]])
  vim.uv.sleep(400)
  wait(('not (%s).loading'):format(view_expr(root)))
  -- (the changed markers from the workspace's cache: no file was touched since <F5>)
  all['diff -sa'] = nil
  H.eq(count_calls(SECTIONS), all)
end

--- The workspace's cached marker of `rel`: true/false, or nil when none.
local function cached_marker(rel)
  return child.lua_get(([[(function() local ws = require('perforated').workspace()
      local e = (ws.markers or {})[require('perforated.p4').key(ws, %q)]
      if e then return e.changed end
    end)()]]):format(root .. '/' .. rel))
end

--- The identical-files check of `rel` against its base: true = identical.
local function same_as_base(rel)
  child.lua(
    [[local path = ...
    local p4, ws = require('perforated.p4'), require('perforated').workspace()
    _G.same = nil
    for _, r in pairs(ws.opened or {}) do ws.fstat[p4.key(ws, r.clientFile)] = r end
    local rec = ws.fstat[p4.key(ws, path)]
    require('perforated.same').check(ws, { { left = { spec = p4.base_spec(rec) }, right = { path = path } } },
      function(r) _G.same = r[1] end)]],
    { root .. '/' .. rel }
  )
  wait('_G.same ~= nil')
  return child.lua_get('_G.same')
end

T['client view']['changed markers: a diff -sa slower than the runner timeout still answers'] = function()
  wrap_p4([[case "$*" in *"diff -sa"*) sleep 1;; esac]], { timeout = 300 })
  open_view_cached()
  H.eq({ marked('a.txt'), marked('b.txt'), marked('c.txt') }, { true, false, false })
  H.eq(cached_marker('a.txt'), true)
end

T['client view']['changed markers: a diff -sa that stops without an answer marks nothing'] = function()
  -- (A crash or a dropped connection: a failure p4 gave no message for.)
  wrap_p4([[case "$*" in *"diff -sa"*) exit 1;; esac]])
  open_view_quiet()
  -- Unknown: no marker, not "unchanged", and nothing remembered.
  H.eq(child.lua_get(view_expr(root) .. '.data.modified'), false)
  H.eq({ cached_marker('a.txt'), cached_marker('b.txt') }, { vim.NIL, vim.NIL })
  -- So the diff asks p4, which says a.txt differs.
  H.eq(same_as_base('a.txt'), false)
end

T['client view']['identical-files check: a cut-off diff -sr remembers only the files it names'] = function()
  open_view_quiet()
  child.lua([[require('perforated').workspace().markers = {}]])
  -- One record of the answer (b.txt's), then a failure without a message.
  wrap_p4(([[case "$*" in *"diff -sr"*) %s "$@" | head -n 1; exit 1;; esac]]):format(P.p4))
  child.lua(
    [[local paths = ...
      local p4, ws = require('perforated.p4'), require('perforated').workspace()
      local list = {}
      for _, r in pairs(ws.opened or {}) do ws.fstat[p4.key(ws, r.clientFile)] = r end
      for _, path in ipairs(paths) do
        local rec = ws.fstat[p4.key(ws, path)]
        list[#list + 1] = { left = { spec = p4.base_spec(rec) }, right = { path = path } }
      end
      _G.same = nil
      require('perforated.same').check(ws, list, function(r) _G.same = r end)]],
    { { root .. '/b.txt', root .. '/c.txt' } }
  )
  wait('_G.same ~= nil')
  -- b.txt is named identical; c.txt (also unchanged) is unknown: not cached as changed.
  H.eq({ cached_marker('b.txt'), cached_marker('c.txt') }, { false, vim.NIL })
end

T['client view']['a cut-off background check of the opened files changes nothing'] = function()
  open_view_quiet()
  local flag = wrap_p4([[case "$*" in *" opened") [ -e "$FLAG" ] && exit 1;; esac]])
  H.write(flag, '')
  track_calls()
  probe()
  vim.uv.sleep(300)
  H.wait_idle(child)
  -- Its empty answer isn't "every opened file was reverted elsewhere": no refresh follows.
  H.eq(count_calls({ 'fstat -Ro' }), {})
  H.eq(has_line('b.txt'), true)
end

T['change command'] = MiniTest.new_set({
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

T['change command'][':P4 change on a file in the default CL explains; :P4 change 2 edits'] = function()
  child.cmd('edit ' .. root .. '/b.txt')
  H.wait(child, [[(require('perforated.buffer').get() or {}).status == 'opened']])
  child.cmd('P4 change')
  H.eq(H.wait_message(child, 'default changelist has no description'), true)
  child.cmd('P4 change 2')
  wait([[vim.bo.filetype == 'perforated-description']])
  H.eq(child.api.nvim_buf_get_lines(0, 0, 1, false), { 'Fix parser' })
end

T['change command']['check-out "n" uses the description editor'] = function()
  child.cmd('edit ' .. root .. '/d.txt')
  child.type_keys('x')
  H.eq(
    vim.wait(10000, function()
      return child.lua_get([[require('perforated.ui.float').active ~= nil]])
    end, 20),
    true
  )
  child.type_keys('n')
  wait([[vim.bo.filetype == 'perforated-description']])
  child.type_keys('Line one', '<CR>', 'Line two', '<C-s>')
  wait(
    [[(require('perforated.buffer').get(vim.fn.bufnr(']]
      .. root
      .. [[/d.txt')) or {}).status == 'opened']]
  )
  local out = server:p4(
    { '-ztag', 'changes', '-s', 'pending', '-l' },
    { client = 'alice_ws', cwd = root }
  ).stdout
  H.expect.no_equality(out:find('Line one\nLine two', 1, true), nil)
end

T['cut-off answers'] = MiniTest.new_set({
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

--- Once the flag file exists, each `fstat -T` (buffers, the opened files a change named)
--- answers its first file only, then fails without a message.
local function first_fstat_only()
  return wrap_p4(
    ([[case "$*" in *"fstat -T"*) [ -e "$FLAG" ] && { %s "$@" | head -n 1; exit 1; };; esac]]):format(
      P.p4
    )
  )
end

T['cut-off answers']['print_batch keeps no file the answer stopped inside'] = function()
  local big = {}
  for i = 1, 20000 do
    big[i] = ('line %05d of a file p4 sends in several pieces'):format(i)
  end
  server:submit_files(
    'bob_ws',
    server.dir .. '/bob',
    { ['big.txt'] = table.concat(big, '\n') .. '\n', ['small.txt'] = 's1\n' },
    'big and small',
    'bob'
  )
  wrap_p4(([[case "$*" in *"print -q"*) %s "$@" | head -c 200000; exit 1;; esac]]):format(P.p4))
  child.lua(
    [[
    local p4, ws = require('perforated.p4'), require('perforated').workspace()
    _G.got = nil
    p4.print_batch(ws, { '//depot/small.txt#1', '//depot/big.txt#1' }, {}, function(got) _G.got = got end)]]
  )
  wait('_G.got ~= nil')
  H.eq(child.lua_get([[_G.got['//depot/small.txt#1'] ]]), { 's1' })
  H.eq(child.lua_get([[_G.got['//depot/big.txt#1'] ]]), vim.NIL)
  H.eq(
    child.lua_get([[require('perforated.core.cache').content():get(
      require('perforated').workspace():server_key() .. '|//depot/big.txt#1')]]),
    vim.NIL
  )
end

T['cut-off answers']['buffers a cut-off fstat did not get to keep their status'] = function()
  child.cmd('edit ' .. root .. '/b.txt')
  child.cmd('edit ' .. root .. '/c.txt')
  local status = ([[require('perforated.buffer').get(vim.fn.bufnr(%q)).status]]):format(
    root .. '/c.txt'
  )
  wait(status .. " == 'opened'")
  local flag = first_fstat_only()
  H.write(flag, '')
  child.lua(
    [[_G.r = nil
    require('perforated.buffer').refresh_all(require('perforated').workspace(), function(ok) _G.r = ok end)]]
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), false) -- (`:P4 refresh` says it failed)
  H.eq(child.lua_get(status), 'opened')
end

T['cut-off answers']['a cut-off fstat after a change drops no opened file it did not get to'] = function()
  child.lua([[require('perforated.poll').refresh(require('perforated').workspace())]])
  wait([[(require('perforated').workspace().opened or {})['//depot/c.txt'] ~= nil]])
  local flag = first_fstat_only()
  H.write(flag, '')
  child.lua(
    ([[_G.recs = nil
      require('perforated.checkout').changed(require('perforated').workspace(), { files = { %q, %q } })
      require('perforated.poll').settled(require('perforated').workspace(), function(recs) _G.recs = recs or false end)]]):format(
      root .. '/b.txt',
      root .. '/c.txt'
    )
  )
  wait('_G.recs ~= nil')
  H.eq(child.lua_get([[require('perforated').workspace().opened['//depot/c.txt'] ~= nil]]), true)
end

--- Once the flag file exists, the p4 commands matching `pattern` (a shell case pattern) fail
--- without a message (a dropped connection).
local function failing(pattern)
  return wrap_p4(([[case "$*" in %s) [ -e "$FLAG" ] && exit 1;; esac]]):format(pattern))
end

--- The newest pop-up's first line.
local function last_toast()
  return child.lua_get(
    [[(require('perforated.ui.toast').history()[#require('perforated.ui.toast').history()] or { lines = {} }).lines[1] ]]
  )
end

T['cut-off answers']['shelve does not replace a shelf it could not read'] = function()
  local flag, log = failing('*"describe -S -s"*')
  H.write(flag, '')
  child.lua(
    [[_G.r = nil
    require('perforated.ops').shelve(require('perforated').workspace(), '2', nil, function(ok) _G.r = ok end)]]
  )
  wait('_G.r ~= nil')
  H.eq(child.lua_get('_G.r'), false)
  H.neq(last_toast():find("can't shelve CL 2", 1, true), nil)
  H.eq(table.concat(vim.fn.readfile(log), '\n'):find(' shelve ', 1, true), nil)
end

T['cut-off answers'][':P4 change N whose status could not be checked opens no editor'] = function()
  local flag, log = failing('*"describe -s -m 1"*')
  H.write(flag, '')
  child.cmd('P4 change 1')
  wait([[(require('perforated.ui.toast').history()[1] or {}).lines ~= nil]])
  H.neq(last_toast():find('could not check CL 1', 1, true), nil)
  vim.uv.sleep(300)
  H.eq(table.concat(vim.fn.readfile(log), '\n'):find('change -o', 1, true), nil)
end

T['cut-off answers']['integrate of a changelist it could not read says so'] = function()
  local flag = failing('*"describe -s"*')
  H.write(flag, '')
  child.lua(
    [[_G.r = nil
    require('perforated.integrate').run(require('perforated').workspace(), '1', function(ok) _G.r = ok end)]]
  )
  wait('_G.r ~= nil')
  H.neq(last_toast():find('could not read CL 1', 1, true), nil)
end

T['cut-off answers']['a Swarm URL that could not be read is asked again'] = function()
  local flag = failing('*"property -l -n"*')
  H.write(flag, '')
  child.lua([[require('perforated.history').swarm(require('perforated').workspace(), '1')]])
  wait([[(require('perforated.ui.toast').history()[1] or {}).lines ~= nil]])
  H.neq(last_toast():find('could not read the Swarm URL', 1, true), nil)
  H.eq(child.lua_get([[require('perforated').workspace().swarm_url]]), vim.NIL)
end

T['cut-off answers']['a users list that could not be read says so'] = function()
  local flag = failing('*" users"')
  H.write(flag, '')
  -- (A stand-in picker: an empty real one waits for input, which would stall the test.)
  child.lua([[_G.picked = nil
    require('perforated.picker').pick = function(spec) _G.picked = spec end
    require('perforated.picker.sources').users(require('perforated').workspace())]])
  wait([[_G.picked ~= nil or (require('perforated.ui.toast').history()[1] or {}).lines ~= nil]])
  H.eq(child.lua_get('_G.picked'), vim.NIL)
  H.neq(last_toast():find('could not list users', 1, true), nil)
end

T['typed ahead'] = MiniTest.new_set({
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

--- The text of the single-key menus on screen (they never take the cursor).
local MENU_TEXT = [[(function()
  local out = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    local c = vim.api.nvim_win_get_config(w)
    if c.relative ~= '' and c.focusable == false then
      vim.list_extend(out, vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(w), 0, -1, false))
    end
  end
  return table.concat(out, '\n')
end)()]]

local MENU_OPEN = [[require('perforated.ui.float').active ~= nil]]

local function toasts()
  return table.concat(
    child.lua_get([[vim.tbl_map(function(t) return table.concat(t.lines, ' ') end,
      require('perforated.ui.toast').history())]]),
    '\n'
  )
end

T['typed ahead']['a key typed while s checks the shelf runs nothing'] = function()
  local flag, log = wrap_p4([[case "$*" in *"describe -S -s"*) [ -e "$FLAG" ] && sleep 1.5;; esac]])
  open_view()
  -- (Asked from p4's callback, a real question would hold off the test's own requests.)
  child.lua([[_G.asked = nil
    require('perforated.ui.prompt').confirm = function(msg)
      _G.asked = { msg = msg, held = require('perforated.ui.prompt').held() }
      return 1
    end]])
  goto_line('CL 2  Fix parser')
  H.write(flag, '')
  -- `r` (meant for "Replace") before the question is up: on this line it is Revert.
  child.type_keys('s', 'r')
  H.eq(child.lua_get([[require('perforated.ui.prompt').held()]]), "CL 2's shelf")
  wait('_G.asked ~= nil')
  H.neq(child.lua_get('_G.asked.msg'):find('already has 1 shelved file', 1, true), nil)
  H.eq(child.lua_get('_G.asked.held'), vim.NIL) -- (released before asking)
  H.neq(toasts():find("Revert not run: a question about CL 2's shelf is on its way", 1, true), nil)
  H.eq(
    vim.wait(5000, function()
      return table.concat(vim.fn.readfile(log), '\n'):find('shelve %-f') ~= nil
    end, 50),
    true
  )
  H.eq(table.concat(vim.fn.readfile(log), '\n'):find('revert', 1, true), nil)
  H.neq(opened()['//depot/a.txt'], nil)
  -- Once it has asked, keys run actions again.
  goto_line('b.txt')
  child.type_keys('r')
  wait([[_G.asked.msg:find('Revert', 1, true) ~= nil]])
end

T['typed ahead']['a confirmation does not take keys pressed as it appears'] = function()
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { toast = { confirm_grace = 400 } })
    require('perforated.config').reload()
    _G.c = nil]]
  )
  child.lua_notify([[_G.c = require('perforated.ui.prompt').confirm('Go on?', '&Yes\n&No', 2)]])
  wait(MENU_OPEN)
  child.type_keys('y') -- typed ahead: not an answer
  H.eq(child.lua_get('_G.c'), vim.NIL)
  H.eq(child.lua_get(MENU_OPEN), true)
  vim.uv.sleep(500)
  child.type_keys('y')
  wait('_G.c ~= nil')
  H.eq(child.lua_get('_G.c'), 1)
end

T['typed ahead']['r twice does not revert: the question answers to y'] = function()
  open_view()
  goto_line('b.txt')
  child.type_keys('r')
  wait(MENU_OPEN)
  local text = child.lua_get(MENU_TEXT)
  H.neq(text:find('y      Revert', 1, true), nil)
  child.type_keys('r') -- the reflex: no answer
  vim.uv.sleep(200)
  H.eq(child.lua_get(MENU_OPEN), true)
  H.neq(opened()['//depot/b.txt'], nil)
  child.type_keys('y')
  wait(
    [[not table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n'):find('b.txt', 1, true)]]
  )
  H.eq(opened()['//depot/b.txt'], nil)
end

T['typed ahead']['only a question of the action keeps off its key (Neovim confirm too)'] = function()
  child.lua([[_G.given = {}
    vim.fn.confirm = function(_, choices) table.insert(_G.given, choices); return 0 end
    vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated, { toast = { backend = 'notify' } })
    require('perforated.config').reload()
    local prompt = require('perforated.ui.prompt')
    local finish = prompt.begin('r')
    prompt.confirm('Revert?', '&Revert\n&Cancel', 2)
    prompt.confirm('Remove?', '&Remove\n&Yes\nC&ancel', 3)
    finish()
    prompt.confirm('Revert?', '&Revert\n&Cancel', 2)]])
  H.eq(child.lua_get('_G.given'), {
    'Revert (&y)\n&Cancel',
    'R&emove\n&Yes\nC&ancel',
    '&Revert\n&Cancel',
  })
end

--- Whether the view's opened record of `rel` is unresolved.
local function unresolved(rel)
  return child.lua_get(([[vim.iter((%s).data.opened or {}):any(function(f)
      return f.unresolved ~= nil and vim.fs.basename(f.clientFile) == %q
    end)]]):format(view_expr(root), rel))
end

T['client view']['a sync elsewhere shows the opened file unresolved and changed at the next check'] = function()
  -- c.txt: opened, unedited, stale (bob submitted #2). Unchanged against #1, and remembered so.
  open_view_cached()
  probe()
  H.eq(marked('c.txt'), false)
  H.eq(same_as_base('c.txt'), true)
  -- Synced from a terminal: its have revision moves to #2 and a resolve is scheduled; the local
  -- file (#1's content) now differs from its base.
  server:p4({ 'sync', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  probe()
  wait(('(%s).data.opened ~= nil'):format(view_expr(root)))
  H.eq(unresolved('c.txt'), true)
  H.eq(marked('c.txt'), true)
  H.eq(same_as_base('c.txt'), false)
end

T['client view']['a resolve elsewhere clears unresolved at the next check'] = function()
  server:p4({ 'sync', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  open_view()
  probe()
  H.eq(unresolved('c.txt'), true)
  -- Resolved from a terminal: nothing `opened` shows changes.
  server:p4({ 'resolve', '-ay', root .. '/c.txt' }, { client = 'alice_ws', cwd = root })
  probe()
  H.eq(unresolved('c.txt'), false)
  -- With nothing unresolved, the check doesn't ask about resolves.
  track_calls()
  probe()
  H.eq(count_calls({ 'resolve' }), {})
end

T['client view']['a file opened elsewhere during a change of the plugin still gets its marker'] = function()
  open_view()
  probe()
  -- The plugin's change names b.txt; its follow-up waits, so the check's refresh comes first.
  child.lua([[require('perforated.poll_follow').FOLLOW_FILES_MS = 1500]])
  server:p4({ 'edit', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/d.txt', 'd-changed\n')
  child.lua(([[local ws = require('perforated').workspace()
    require('perforated.checkout').changed(ws, { files = { %q } })
    require('perforated.poll').probe(ws)]]):format(root .. '/b.txt'))
  vim.uv.sleep(2000)
  H.wait_idle(child)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(row_of('d.txt  #') ~= nil, true, view_text())
  H.eq(marked('d.txt'), true, view_text())
end

T['client view']['a full refresh asks markers of the files it finds newly opened'] = function()
  open_view()
  probe()
  -- (No news from the refresh's own fstat: the view must be right by itself.)
  child.lua([[require('perforated.poll_news').opened = function() end]])
  server:p4({ 'edit', root .. '/d.txt' }, { client = 'alice_ws', cwd = root })
  H.write(root .. '/d.txt', 'd-changed\n')
  child.cmd('P4')
  vim.uv.sleep(300)
  H.wait_idle(child)
  wait(('not (%s).loading'):format(view_expr(root)))
  H.eq(row_of('d.txt  #') ~= nil, true, view_text())
  H.eq(marked('d.txt'), true, view_text())
end

return T
