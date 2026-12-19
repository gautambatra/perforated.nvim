local H = require('tests.helpers')
local T = MiniTest.new_set()

local child, root

local CONNECT_FAIL = {
  stderr = 'Perforce client error:\n\tConnect to server failed; check $P4PORT.\n\tTCP connect to x:1666 failed.\n',
  code = 1,
}

local function setup(rules)
  root = H.tmp()
  H.write(root .. '/.p4config', 'P4CLIENT=ws1\n')
  H.write(root .. '/a.c', 'x')
  child = H.child({ fake = { rules = rules }, env = { P4CONFIG = '.p4config' } })
  child.lua(([[
    _G.ws = require('perforated.core.activation').for_dir(%q)
    _G.run = function(args)
      _G.res = nil
      _G.ws:run(args, {}, function(r) _G.res = r end)
    end
  ]]):format(root))
end

local function run(args)
  child.lua('_G.run(...)', { args })
  H.eq(H.wait(child, '_G.res ~= nil', 10000), true)
  return child.lua_get('_G.res')
end

T['offline'] = MiniTest.new_set({ hooks = {
  post_case = function()
    child.stop()
  end,
} })

T['offline']['connection failure → offline, fail fast, probe recovers'] = function()
  setup({ vim.tbl_extend('force', { match = '.' }, CONNECT_FAIL) })
  local r = run({ 'opened' })
  H.eq(r.ok, false)
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline')
  H.eq(child.lua_get('_G.ws.conn.timer ~= nil'), true)

  -- Further calls are refused without spawning p4.
  local before = #H.calls(child.fake.log)
  r = run({ 'fstat', 'x' })
  H.eq(r.refused, true)
  H.eq(#H.calls(child.fake.log), before)

  -- Server comes back; a probe flips us online and later calls go through.
  H.rules(child.fake.rules, { { match = '.', records = { { serverVersion = 'x' } } } })
  child.lua('_G.probed = nil; _G.ws.conn:probe(function(ok) _G.probed = ok end)')
  H.eq(H.wait(child, '_G.probed ~= nil'), true)
  H.eq(child.lua_get('_G.probed'), true)
  H.eq(child.lua_get('_G.ws.conn.state'), 'online')
  r = run({ 'fstat', 'x' })
  H.eq(r.ok, true)
end

--- p4 answering normally: every file exists in the depot, `opened` is empty.
local function server_up()
  return {
    { match = '^fstat', records = { { depotFile = '//d/f', headRev = '1', haveRev = '1' } } },
    { match = '.', records = { { serverVersion = 'x' } } },
  }
end

local function open(name)
  H.write(root .. '/' .. name, 'x')
  child.cmd('edit ' .. root .. '/' .. name)
end

local function status(name)
  return child.lua_get(
    ([[require('perforated.buffer').get(vim.fn.bufnr(%q)).status]]):format(root .. '/' .. name)
  )
end

local function fstats()
  return #H.calls_matching(child.fake.log, 'fstat')
end

T['offline']['files opened while offline recover in one batch when the server returns'] = function()
  setup(server_up())
  open('a.c')
  H.eq(H.wait(child, [[(require('perforated.buffer').get() or {}).status == 'clean']]), true)
  H.wait_idle(child)
  H.rules(child.fake.rules, { vim.tbl_extend('force', { match = '.' }, CONNECT_FAIL) })
  run({ 'opened' })
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline')

  open('b.c')
  open('c.c')
  H.wait_idle(child)
  H.eq(status('b.c'), 'pending')
  H.eq(status('c.c'), 'pending')

  H.rules(child.fake.rules, server_up())
  local before = fstats()
  child.lua('_G.ws.conn:probe(function() end)')
  H.eq(H.wait(child, [[_G.ws.conn.state == 'online']]), true)
  H.wait_idle(child)
  H.neq(status('b.c'), 'pending')
  H.neq(status('c.c'), 'pending')
  H.eq(status('a.c'), 'clean')
  H.eq(fstats() - before, 1)
end

T['offline']['a file opened while logged out recovers after the login'] = function()
  setup(server_up())
  open('a.c')
  H.eq(H.wait(child, [[(require('perforated.buffer').get() or {}).status == 'clean']]), true)
  H.wait_idle(child) -- a late success would set the state back to online
  child.lua([[_G.ws.conn:_set('offline_auth', 'login cancelled')]])
  open('b.c')
  H.wait_idle(child)
  H.eq(status('b.c'), 'pending')
  child.lua([[
    vim.fn.inputsecret = function() return 's3cret' end
    _G.ws.conn:login(function(ok) _G.logged_in = ok end)
  ]])
  H.eq(H.wait(child, '_G.logged_in == true'), true)
  H.wait_idle(child)
  H.neq(status('b.c'), 'pending')
end

T['offline']['coming online asks nothing when no buffer is waiting'] = function()
  setup(server_up())
  open('a.c')
  H.eq(H.wait(child, [[(require('perforated.buffer').get() or {}).status == 'clean']]), true)
  H.wait_idle(child)
  H.eq(fstats(), 1) -- the first connection (`unknown` → online) retries nothing
  child.lua([[_G.ws.conn:_set('offline', 'gone'); _G.ws.conn:_set('online')]])
  H.wait_idle(child)
  H.eq(fstats(), 1)
end

T['offline']['a slow command that times out probes first: online if the server answers'] = function()
  root = H.tmp()
  H.write(root .. '/.p4config', 'P4CLIENT=ws1\n')
  child = H.child({
    fake = {
      rules = {
        { match = '^opened', sleep = 1.5 }, -- slow, not disconnected
        { match = 'info %-s', records = { { serverVersion = 'x' } } },
        { match = '.', records = { { serverVersion = 'x' } } },
      },
    },
    env = { P4CONFIG = '.p4config' },
    config = { p4 = H.fake_p4, runner = { timeout = 300 } },
  })
  child.lua(([[
    _G.ws = require('perforated.core.activation').for_dir(%q)
    _G.ws.conn:_set('online')
    _G.res = nil
    _G.ws:run({ 'opened' }, {}, function(r) _G.res = r end)
  ]]):format(root))
  H.eq(H.wait(child, '_G.res ~= nil', 10000), true)
  H.eq(child.lua_get('_G.res.timed_out'), true)
  -- The probe (p4 info -s) answers: still online, nothing refused.
  H.eq(H.wait(child, [[not _G.ws.conn.checking]], 5000), true)
  H.eq(child.lua_get('_G.ws.conn.state'), 'online')
  local calls = vim.tbl_map(function(c)
    return table.concat(c.argv, ' ')
  end, H.calls(child.fake.log))
  H.eq(
    vim.tbl_contains(
      vim.tbl_map(function(c)
        return c:find('info %-s') ~= nil
      end, calls),
      true
    ),
    true
  )

  -- When the probe fails too, the workspace goes offline.
  H.rules(child.fake.rules, {
    { match = '^opened', sleep = 1.5 },
    vim.tbl_extend('force', { match = 'info %-s' }, CONNECT_FAIL),
  })
  child.lua([[_G.res = nil; _G.ws:run({ 'opened' }, {}, function(r) _G.res = r end)]])
  H.eq(H.wait(child, '_G.res ~= nil', 10000), true)
  H.eq(H.wait(child, [[_G.ws.conn.state == 'offline']], 5000), true)
end

T['offline']['resolve runs as a job: a slow resolve -am is not cut off by the call timeout'] = function()
  root = H.tmp()
  H.write(root .. '/.p4config', 'P4CLIENT=ws1\n')
  child = H.child({
    fake = {
      rules = {
        { match = '^resolve %-am', sleep = 1, records = { { clientFile = root .. '/a.c' } } },
        { match = '.', records = {} },
      },
    },
    env = { P4CONFIG = '.p4config' },
    config = { p4 = H.fake_p4, runner = { timeout = 300 } },
  })
  H.stub_menu(child) -- the result pop-up
  child.lua(([[
    _G.ws = require('perforated.core.activation').for_dir(%q)
    _G.ws.conn:_set('online')
    require('perforated.resolve').run(_G.ws, nil, function(n, left) _G.r = { n, left } end)
  ]]):format(root))
  H.eq(H.wait(child, '_G.r ~= nil', 10000), true)
  -- No call was cut off: resolve -am ran without the call timeout.
  H.eq(
    child.lua_get([[vim.tbl_map(function(e) return e.err or 'ok' end,
      require('perforated.core.log').entries())]]),
    { 'ok', 'ok' }
  )
  H.eq(child.lua_get('_G.r'), { 1, 0 })
  H.eq(child.lua_get('_G.ws.conn.state'), 'online')
end

T['offline']['server-side errors do not mark the connection offline'] = function()
  setup({ { match = '.', records = { { data = 'no such file(s).', generic = 17, severity = 3 } } } })
  local r = run({ 'fstat', 'x' })
  H.eq(r.ok, false)
  H.eq(child.lua_get('_G.ws.conn.state'), 'online')
end

T['auth'] = MiniTest.new_set({ hooks = {
  post_case = function()
    child.stop()
  end,
} })

local AUTH_ERR =
  { { data = 'Your session has expired, please login again.\n', generic = 36, severity = 3 } }

T['auth']['expired ticket → one prompt → login via stdin → original call retried'] = function()
  local marker = H.tmp() .. '/logged-in'
  setup({
    { match = '^login', touch = marker, records = { { User = 'alice' } } },
    { match = '^opened', unless = marker, records = AUTH_ERR },
    { match = '^opened', records = { { depotFile = '//depot/a.c' } } },
  })
  child.lua([[
    _G.prompts = 0
    vim.fn.inputsecret = function() _G.prompts = _G.prompts + 1; return 's3cret' end
  ]])
  -- Two concurrent calls hit the auth error; only one prompt must appear.
  child.lua([[
    _G.r1, _G.r2 = nil, nil
    _G.ws:run({ 'opened' }, {}, function(r) _G.r1 = r end)
    _G.ws:run({ 'opened', '-a' }, {}, function(r) _G.r2 = r end)
  ]])
  H.eq(H.wait(child, '_G.r1 ~= nil and _G.r2 ~= nil', 10000), true)
  H.eq(child.lua_get('_G.prompts'), 1)
  H.eq(child.lua_get('_G.r1.ok'), true)
  H.eq(child.lua_get('_G.r2.ok'), true)
  H.eq(child.lua_get('_G.ws.conn.state'), 'online')
  local login = H.calls_matching(child.fake.log, 'login')
  H.eq(#login, 1)
  H.eq(login[1].stdin, 's3cret')
  H.eq(child.lua_get([[require('perforated.core.queue').global().paused[_G.ws.key] ]]), vim.NIL)
end

T['auth']['a call that started before the login succeeded is retried without a second prompt'] = function()
  local marker = H.tmp() .. '/logged-in'
  setup({
    { match = '^login', touch = marker, records = { { User = 'alice' } } },
    -- Slow call: starts before the login, fails with the (now stale) auth error after it.
    { match = '^opened', unless = marker, sleep = 1.5, records = AUTH_ERR },
    { match = '^opened', records = { { depotFile = '//depot/a.c' } } },
    { match = '^fstat', unless = marker, records = AUTH_ERR },
    { match = '^fstat', records = { { depotFile = '//depot/a.c' } } },
  })
  child.lua([[
    _G.prompts = 0
    vim.fn.inputsecret = function() _G.prompts = _G.prompts + 1; return 'pw' end
    _G.r1, _G.r2 = nil, nil
    _G.ws:run({ 'opened' }, {}, function(r) _G.r1 = r end)
    _G.ws:run({ 'fstat', 'x' }, {}, function(r) _G.r2 = r end)
  ]])
  H.eq(H.wait(child, '_G.r1 ~= nil and _G.r2 ~= nil', 15000), true)
  H.eq(child.lua_get('_G.prompts'), 1)
  H.eq(child.lua_get('_G.r1.ok'), true)
  H.eq(child.lua_get('_G.r2.ok'), true)
end

T['auth']['a call succeeding during the login does not cause a second prompt'] = function()
  local marker = H.tmp() .. '/logged-in'
  setup({
    { match = '^login', sleep = 1.0, touch = marker, records = { { User = 'alice' } } },
    { match = '^fstat', unless = marker, records = AUTH_ERR }, -- fails first: triggers the login
    { match = '^fstat', records = { { depotFile = '//depot/a.c' } } },
    { match = '^info', sleep = 0.3, records = { { userName = 'alice' } } }, -- no auth needed
    { match = '^opened', unless = marker, sleep = 0.6, records = AUTH_ERR }, -- fails mid-login
    { match = '^opened', records = { { depotFile = '//depot/a.c' } } },
  })
  child.lua([[
    _G.prompts = 0
    vim.fn.inputsecret = function() _G.prompts = _G.prompts + 1; return 'pw' end
    _G.r1, _G.r2, _G.r3 = nil, nil, nil
    _G.ws:run({ 'fstat', 'x' }, {}, function(r) _G.r1 = r end)
    _G.ws:run({ 'info' }, {}, function(r) _G.r2 = r end)
    _G.ws:run({ 'opened' }, {}, function(r) _G.r3 = r end)
  ]])
  H.eq(H.wait(child, '_G.r1 ~= nil and _G.r2 ~= nil and _G.r3 ~= nil', 15000), true)
  H.eq(child.lua_get('_G.prompts'), 1)
  H.eq(child.lua_get('_G.r1.ok'), true)
  H.eq(child.lua_get('_G.r3.ok'), true)
  H.eq(#H.calls_matching(child.fake.log, 'login'), 1)
end

T['auth']['cancelled prompt → offline_auth, calls fail fast with a hint'] = function()
  setup({ { match = '^opened', records = AUTH_ERR } })
  child.lua([[vim.fn.inputsecret = function() return '' end]])
  local r = run({ 'opened' })
  H.eq(r.ok, false)
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline_auth')
  r = run({ 'opened' })
  H.eq(r.refused, true)
  H.expect.no_equality(r.errors[1]:find(':P4 login', 1, true), nil)
end

T['auth']['calls queued behind a cancelled prompt do not prompt again'] = function()
  setup({ { match = '^opened', records = AUTH_ERR } })
  child.lua([[
    _G.prompts = 0
    vim.fn.inputsecret = function() _G.prompts = _G.prompts + 1; return '' end
    _G.done = 0
    for _ = 1, 6 do -- more than the concurrency cap: some are still queued at the prompt
      _G.ws:run({ 'opened' }, {}, function() _G.done = _G.done + 1 end)
    end
  ]])
  H.eq(H.wait(child, '_G.done == 6', 10000), true)
  H.eq(child.lua_get('_G.prompts'), 1)
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline_auth')
end

--- Set config values in the child.
local function config(over)
  child.lua(
    [[vim.g.perforated = vim.tbl_deep_extend('force', vim.g.perforated or {}, ...)
    require('perforated.config').reload()]],
    { over }
  )
end

--- Record busy pop-ups (`_G.busy`: their messages; `_G.cancel`: the last one's Ctrl+c).
local function track_busy()
  child.lua([[_G.busy = {}
    local toast = require('perforated.ui.toast')
    local busy = toast.busy
    toast.busy = function(msg, opts)
      table.insert(_G.busy, msg)
      _G.cancel = opts and opts.cancel
      return busy(msg, opts)
    end]])
end

T['auth']['a login that waits for a browser sign-in is not cut off'] = function()
  local marker = H.tmp() .. '/logged-in'
  setup({
    { match = '^login', sleep = 2.5, touch = marker, records = { { User = 'alice' } } },
    { match = '^opened', unless = marker, records = AUTH_ERR },
    { match = '^opened', records = { { depotFile = '//depot/a.c' } } },
  })
  -- Far shorter than the sign-in, and still enough for the plain `opened` calls on a loaded
  -- machine (300 ms timed them out: the fake p4 took that long to start).
  config({ runner = { timeout = 1000 } })
  track_busy()
  child.lua([[vim.fn.inputsecret = function() return 's3cret' end]])
  local r = run({ 'opened' })
  H.eq(r.ok, true)
  H.eq(child.lua_get('_G.ws.conn.state'), 'online')
  H.eq(child.lua_get('_G.busy'), { 'Waiting for the sign-in to finish…' })
end

T['auth']['Ctrl+c while waiting for the sign-in cancels the login'] = function()
  setup({
    { match = '^login', hang = true },
    { match = '^opened', records = AUTH_ERR },
  })
  track_busy()
  child.lua([[vim.fn.inputsecret = function() return 's3cret' end]])
  child.lua('_G.run(...)', { { 'opened' } })
  H.eq(H.wait(child, '_G.cancel ~= nil', 5000), true)
  child.lua('_G.cancel()')
  H.eq(H.wait(child, '_G.res ~= nil', 10000), true)
  H.eq(child.lua_get('_G.res.ok'), false)
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline_auth')
  H.eq(child.lua_get('_G.ws.conn.last_error'), 'login cancelled')
end

T['auth']['a quick login shows no busy pop-up'] = function()
  setup({
    { match = '^login', records = { { User = 'alice' } } },
    { match = '^opened', records = { { depotFile = '//depot/a.c' } } },
  })
  track_busy()
  child.lua([[vim.fn.inputsecret = function() return 's3cret' end
    _G.ok = nil
    _G.ws.conn:login(function(ok) _G.ok = ok end)]])
  H.eq(H.wait(child, '_G.ok ~= nil', 5000), true)
  vim.uv.sleep(700)
  H.eq(child.lua_get('_G.busy'), {})
end

T['auth']['logged out: a ticket got elsewhere brings it back online on focus'] = function()
  local marker = H.tmp() .. '/ticket'
  setup({
    {
      match = '^login %-s',
      unless = marker,
      records = {
        { data = 'Perforce password (P4PASSWD) invalid or unset.\n', generic = 36, severity = 3 },
      },
    },
    { match = '^login %-s', records = { { User = 'alice', TicketExpiration = '43200' } } },
    { match = '^opened', records = AUTH_ERR },
  })
  config({ poll = { focus_throttle = 0.2 } })
  child.lua([[_G.prompts = 0
    vim.fn.inputsecret = function() _G.prompts = _G.prompts + 1; return '' end]])
  run({ 'opened' }) -- (the prompt is cancelled: offline_auth)
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline_auth')
  child.cmd('doautocmd FocusGained')
  vim.uv.sleep(400)
  H.eq(child.lua_get('_G.ws.conn.state'), 'offline_auth')
  -- Signed in from a terminal (or the browser sign-in finished): the next return checks.
  H.write(marker, '')
  child.cmd('doautocmd FocusGained')
  H.eq(H.wait(child, [[_G.ws.conn.state == 'online']], 5000), true)
  H.eq(#H.calls_matching(child.fake.log, 'login -s'), 2)
  H.eq(child.lua_get('_G.prompts'), 1)
end

T['auth']['a failed login says what p4 printed'] = function()
  setup({
    {
      match = '^login',
      code = 1,
      records = { { data = 'SSO helper: access denied\n', generic = 0, severity = 2 } },
    },
    { match = '^opened', records = AUTH_ERR },
  })
  child.lua([[vim.fn.inputsecret = function() return 's3cret' end
    _G.notes = {}
    local toast = require('perforated.ui.toast')
    local notify = toast.notify
    toast.notify = function(msg, ...) table.insert(_G.notes, msg); return notify(msg, ...) end]])
  run({ 'opened' })
  H.eq(child.lua_get('_G.ws.conn.last_error'), 'SSO helper: access denied')
  H.eq(child.lua_get('_G.notes'), { '[perforated] login failed: SSO helper: access denied' })
end

return T
