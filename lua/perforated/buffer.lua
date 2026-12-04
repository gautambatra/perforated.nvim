--- Per-buffer state and the attach pipeline.
---
---   attach → (30 ms coalescing window) → one batched `fstat -x -` for all queued buffers of the
---   workspace → status → (opened) base text via `p4 print` (cached, immutable) → in-process
---   diff → signs + statusline. Edits re-diff locally (debounced), never calling p4.
---
--- Only buffer-specific data lives here; fstat records are shared on the Workspace.

local p4 = require('perforated.p4')
local engine = require('perforated.diff.engine')
local config = require('perforated.config')
local dbg = require('perforated.core.debug')

local M = {}

---@alias perforated.BufStatus 'pending'|'unmanaged'|'new'|'clean'|'opened'|'binary'

---@class perforated.BufState
---@field buf integer
---@field ws perforated.Workspace
---@field path string
---@field key string          case-normalised path (workspace cache key)
---@field status perforated.BufStatus
---@field rec table?          fstat record (shared object from ws.fstat)
---@field base string[]?      base lines (nil = none loaded; {} = empty base)
---@field base_text string?   base joined for the diff engine (cached: the base never changes)
---@field diffing boolean?     a worker diff is running (one at a time)
---@field dirty boolean?       changed while it ran: diff again when it's back
---@field base_spec string|false|nil
---@field hunks perforated.Hunk[]
---@field gen integer         diff generation (drops stale async results)
---@field timer uv.uv_timer_t?
---@field status_sig string? what the statusline last showed (status.lua skips no-op updates)
---@field disk { sec: integer, nsec: integer, size: integer }? the file's mtime and size when last
---  read or written (checkout.lua: tells a permission-only change from a real one)
---@field seen { sig: string|false, t: integer }? the file's `disk_sig` taken just before its
---  last fstat, and when (vim.uv.now): BufEnter asks again only once it moved (bufenter.lua)
---@field loading boolean?    the base is being printed
---@field ready_cbs fun()[]? waiting for the file to show opened with its base (`when_ready`)

local states = {} ---@type table<integer, perforated.BufState>
local warned = {} ---@type table<string, true>  messages shown once per session
-- Buffers with a live nvim_buf_attach. It outlives detach(): the attachment only ends on the
-- next change (on_lines returns true) or unload, so a quick detach + attach (`:P4 move`) must
-- not add a second one.
local lines_attached = {} ---@type table<integer, true>
local group ---@type integer

---@param buf integer
---@return perforated.BufState?
function M.get(buf)
  if buf == nil or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  return states[buf]
end

-- ---------------------------------------------------------------------------------------------
-- fstat batching (per workspace)
-- ---------------------------------------------------------------------------------------------

local batches = {} ---@type table<string, { paths: table<string, true>, timer: boolean }>

M.BATCH_MS = 30

--- A file's mtime and size (`st.disk`'s shape) as one string; false when it's missing.
---@param d { sec: integer, nsec: integer, size: integer }?
---@return string|false
function M.disk_sig(d)
  return d and ('%d.%09d:%d'):format(d.sec, d.nsec, d.size) or false
end

---@param ws perforated.Workspace
---@param cb fun(ok: boolean)?  after the results are applied (false: p4 couldn't answer)
local function flush(ws, cb)
  local b = batches[ws.key]
  batches[ws.key] = nil
  if not b then
    return cb and cb(true)
  end
  local paths = vim.tbl_keys(b.paths)
  table.sort(paths)
  dbg.debug('buffer', 'fstat batch of %d path(s) for %s', #paths, ws.key)
  local stamp, sigs = p4.stamp(ws), {}
  for _, path in ipairs(paths) do -- (before p4 answers: an edit meanwhile is news)
    local s = vim.uv.fs_stat(path)
    sigs[path] = M.disk_sig(s and { sec = s.mtime.sec, nsec = s.mtime.nsec, size = s.size })
  end
  p4.fstat(ws, paths, { priority = 2 }, function(r)
    if not r.res.ok and next(r.files) == nil and next(r.missing) == nil then
      return cb and cb(false) -- connection trouble; conn state/statusline already reflect it
    end
    -- Cut off (timed out, killed): the files it didn't get to are unknown, not "not in the
    -- depot". They keep their status until the next check.
    local cut = require('perforated.core.runner').cut(r.res)
    for i, path in ipairs(paths) do
      local k = p4.key(ws, path)
      local pos = r.by_index[i] or {}
      local rec = r.files[k] or pos.rec
      local missing = r.missing[k] or pos.missing
      if rec or missing or not cut then
        local shown = false
        for buf, st in pairs(states) do
          if st.ws == ws and st.key == k then
            M.apply(buf, rec, missing)
            st.seen = { sig = sigs[path], t = stamp.t }
            shown = true
          end
        end
        -- Cache only what's still needed: files shown in a buffer, or opened in Perforce (a
        -- buffer wiped while its fstat was in flight must not leave an entry behind).
        if shown or (rec and rec.action) then
          ws.fstat[k], ws.fstat_at[k] = rec, rec and stamp or nil
        else
          ws.fstat[k], ws.fstat_at[k] = nil, nil
        end
      end
    end
    if cb then
      cb(not cut)
    end
  end)
end

--- Queue a (re-)fstat of a buffer's file.
---@param buf integer
function M.refresh(buf)
  local st = states[buf]
  if not st then
    return
  end
  local b = batches[st.ws.key]
  if not b then
    b = { paths = {} }
    batches[st.ws.key] = b
    local ws = st.ws
    vim.defer_fn(function()
      flush(ws)
    end, M.BATCH_MS)
  end
  b.paths[st.path] = true
end

-- ---------------------------------------------------------------------------------------------
-- Status transitions
-- ---------------------------------------------------------------------------------------------

---@param st perforated.BufState
local function status_changed(st)
  require('perforated.status').update(st.buf)
end

--- Does the buffer show its file opened, with the base for its signs loaded (or given up on)?
---@param st perforated.BufState
---@return boolean
local function ready(st)
  return st.status == 'binary' or (st.status == 'opened' and st.base_spec ~= nil and not st.loading)
end

--- Run the callbacks waiting for the buffer to be ready (`when_ready`), once it is.
---@param st perforated.BufState
local function serve_ready(st)
  local cbs = st.ready_cbs
  if cbs and (ready(st) or states[st.buf] ~= st) then
    st.ready_cbs = nil
    for _, cb in ipairs(cbs) do
      cb()
    end
  end
end

--- Call `cb` once the buffer shows its file opened, with the base for its signs loaded (or
--- failed to load): at once (scheduled) when it already does, and also when the buffer is
--- detached first. Callers bound the wait themselves (an fstat that never answers).
---@param buf integer
---@param cb fun()
function M.when_ready(buf, cb)
  local st = states[buf]
  if not st or ready(st) then
    return vim.schedule(cb)
  end
  st.ready_cbs = st.ready_cbs or {}
  table.insert(st.ready_cbs, cb)
end

--- Apply a fresh fstat result to a buffer.
---@param buf integer
---@param rec table?
---@param missing string?
function M.apply(buf, rec, missing)
  local st = states[buf]
  if not st then
    return
  end
  st.rec = rec
  local prev = st.status
  if rec then
    if rec.action then
      st.status = p4.is_text(rec) and 'opened' or 'binary'
    else
      st.status = 'clean'
    end
  elseif missing == 'nosuch' then
    st.status = 'new' -- inside the client view but not in the depot: candidate for add
  else
    st.status = 'unmanaged' -- not in the client view (or unknown): stay out of the way
  end

  if dbg.enabled then
    dbg.debug(
      'buffer',
      'buf %d %s: %s -> %s (action=%s change=%s have=%s head=%s type=%s missing=%s)',
      buf,
      st.path,
      prev,
      st.status,
      tostring(rec and rec.action),
      tostring(rec and rec.change),
      tostring(rec and rec.haveRev),
      tostring(rec and rec.headRev),
      tostring(rec and (rec.type or rec.headType)),
      tostring(missing)
    )
  end
  if st.status == 'opened' then
    M.load_base(buf)
  else
    st.base, st.base_text, st.base_spec, st.hunks = nil, nil, nil, {}
    st.loading = nil
    require('perforated.signs').render(buf, {})
  end

  local co = require('perforated.checkout')
  co.on_status(buf, prev, st.status)
  status_changed(st)
  serve_ready(st)
end

--- Fetch the base text for an opened buffer (cached per immutable revision).
---@param buf integer
function M.load_base(buf)
  local st = states[buf]
  if not st or not st.rec then
    return
  end
  local spec = p4.base_spec(st.rec) or false
  if st.base and st.base_spec == spec then
    return M.update(buf)
  end
  st.base_spec = spec
  if not spec then
    st.base, st.base_text = {}, ''
    return M.update(buf)
  end
  st.loading = true
  p4.print(st.ws, spec, { priority = 2 }, function(lines, err)
    local cur = states[buf]
    if not cur or cur.base_spec ~= spec then
      return
    end
    cur.loading = nil
    if not lines then
      cur.base = nil
      serve_ready(cur)
      dbg.error('buffer', 'buf %d: base %s failed: %s', buf, spec, tostring(err))
      local msg = 'could not load base for diff: ' .. tostring(err)
      if not warned[msg] then -- once per reason, like vim.notify_once
        warned[msg] = true
        require('perforated.ui.toast').notify(msg, vim.log.levels.WARN, { place = 'background' })
      end
      return
    end
    dbg.debug('buffer', 'buf %d: base %s loaded (%d lines)', buf, spec, #lines)
    cur.base = lines
    cur.base_text = engine.join(lines)
    M.update(buf)
    serve_ready(cur)
  end)
end

--- Re-diff the buffer against its base and render. Cheap for normal files; large files are
--- diffed on a worker thread; files beyond `signs.hard_max` get no signs.
---@param buf integer
function M.update(buf)
  local st = states[buf]
  if not st or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local cfg = config.get().signs
  if not st.base or not cfg.enabled then
    st.hunks = {}
    require('perforated.signs').render(buf, {})
    return status_changed(st)
  end
  local n = vim.api.nvim_buf_line_count(buf)
  if n > cfg.hard_max then
    st.hunks = {}
    require('perforated.signs').render(buf, {})
    return status_changed(st)
  end
  st.gen = st.gen + 1
  local gen = st.gen
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local t0 = dbg.enabled and vim.uv.hrtime()
  local function done(hunks)
    local cur = states[buf]
    if not cur or cur.gen ~= gen then
      return
    end
    if t0 and dbg.on('trace') then
      dbg.trace(
        'buffer',
        'buf %d: diff %d lines -> %d hunks in %.2fms%s',
        buf,
        n,
        #hunks,
        (vim.uv.hrtime() - t0) / 1e6,
        n > cfg.max_lines and ' (worker)' or ''
      )
    end
    cur.hunks = hunks
    require('perforated.signs').render(buf, hunks)
    status_changed(cur)
  end
  local base = st.base_text or st.base
  if n > cfg.max_lines or #st.base > cfg.max_lines then
    -- One worker diff at a time: a big diff can outlast the pause, and overlapping ones only
    -- waste the thread pool (stale results are dropped anyway). A change meanwhile is diffed
    -- once this one is back.
    if st.diffing then
      st.dirty = true
      return
    end
    st.diffing, st.dirty = true, false
    engine.hunks_async(base, lines, function(hunks)
      st.diffing = false
      if st.dirty and states[buf] == st then
        st.dirty = false
        M.schedule_update(buf)
      end
      done(hunks)
    end)
  else
    done(engine.hunks(base, lines))
  end
end

M.DEBOUNCE_MS = 100 -- the pause before a re-diff, up to DEBOUNCE_LINES lines
M.DEBOUNCE_LINES = 50000
M.DEBOUNCE_MAX_MS = 500 -- reached at 500k lines (signs.hard_max)

--- The pause before a re-diff: longer for bigger files, whose diff costs more.
---@param lines integer
---@return integer ms
function M.debounce_ms(lines)
  if lines <= M.DEBOUNCE_LINES then
    return M.DEBOUNCE_MS
  end
  local span = M.DEBOUNCE_MAX_MS - M.DEBOUNCE_MS
  local extra = math.floor((lines - M.DEBOUNCE_LINES) * span / (500000 - M.DEBOUNCE_LINES))
  return math.min(M.DEBOUNCE_MAX_MS, M.DEBOUNCE_MS + extra)
end

---@param buf integer
function M.schedule_update(buf)
  local st = states[buf]
  if not st or not st.base then
    return
  end
  if not st.timer then
    st.timer = vim.uv.new_timer()
  end
  st.timer:stop()
  st.timer:start(M.debounce_ms(vim.api.nvim_buf_line_count(buf)), 0, function()
    vim.schedule(function()
      M.update(buf)
    end)
  end)
end
local schedule_update = M.schedule_update

-- Shared by every attached buffer (callbacks receive the buffer number): no closures per buffer.
local ATTACH_CALLBACKS = {
  on_lines = function(_, buf)
    if not states[buf] then
      return true -- detach
    end
    schedule_update(buf)
  end,
  on_reload = function(_, buf)
    schedule_update(buf)
  end,
  on_detach = function(_, buf)
    lines_attached[buf] = nil
  end,
}

-- ---------------------------------------------------------------------------------------------
-- Attach / detach
-- ---------------------------------------------------------------------------------------------

local function ensure_group()
  if group then
    return
  end
  require('perforated.hl').setup()
  group = vim.api.nvim_create_augroup('perforated.buffer', { clear = true })
  vim.api.nvim_create_autocmd({ 'BufWipeout', 'BufDelete' }, {
    group = group,
    callback = function(ev)
      M.detach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd('BufEnter', {
    group = group,
    callback = function(ev)
      if states[ev.buf] then
        require('perforated.status').on_enter(ev.buf)
      end
    end,
  })
  -- Renamed (`:saveas`, `:file`): the state belongs to the old path. Start over for the new one.
  vim.api.nvim_create_autocmd('BufFilePost', {
    group = group,
    callback = function(ev)
      local st = states[ev.buf]
      if st and vim.api.nvim_buf_get_name(ev.buf) ~= st.path then
        M.detach(ev.buf)
        require('perforated.core.workspace').detach(ev.buf)
        vim.b[ev.buf].perforated_ws = nil
        require('perforated.gate').on_buf({ buf = ev.buf })
      end
    end,
  })
end

---@param ws perforated.Workspace
---@param buf integer
function M.attach(ws, buf)
  if states[buf] then
    return
  end
  ensure_group()
  local path = vim.api.nvim_buf_get_name(buf)
  states[buf] = {
    buf = buf,
    ws = ws,
    path = path,
    key = p4.key(ws, path),
    status = 'pending',
    hunks = {},
    gen = 0,
  }
  if not lines_attached[buf] then
    lines_attached[buf] = vim.api.nvim_buf_attach(buf, false, ATTACH_CALLBACKS) or nil
  end
  require('perforated.checkout').attach(buf)
  if config.get().keymaps == 'default' then
    require('perforated.keymaps').attach(buf)
  end
  if config.get().blame_line.enabled then
    require('perforated.blame').setup()
  end
  if config.get().lsp.enabled then
    require('perforated.lsp').attach(buf, ws) -- experimental: code actions
  end
  if M.reuse(buf) then
    return
  end
  M.refresh(buf)
end

--- Take the buffer's state from its file's `fstat` record when that was fetched moments ago
--- (`p4.fresh`: a refresh, another buffer of it), instead of asking again.
---@param buf integer
---@return boolean  reused
function M.reuse(buf)
  local st = states[buf]
  local rec = st and st.ws.fstat[st.key]
  if not (rec and p4.fresh(st.ws, st.ws.fstat_at[st.key])) then
    return false
  end
  dbg.debug('buffer', 'buf %d %s: fstat record fetched moments ago, reused', buf, st.path)
  vim.schedule(function()
    if states[buf] == st and st.status == 'pending' then
      M.apply(buf, rec)
    end
  end)
  return true
end

---@param buf integer
function M.detach(buf)
  local st = states[buf]
  if not st then
    return
  end
  states[buf] = nil
  serve_ready(st)
  if st.timer then
    st.timer:stop()
    st.timer:close()
  end
  pcall(require('perforated.signs').render, buf, {})
  -- Drop the cached fstat of a file that's no longer shown and isn't opened in Perforce.
  local cached = st.ws.fstat and st.ws.fstat[st.key]
  if cached and not cached.action then
    for _, other in pairs(states) do
      if other.ws == st.ws and other.key == st.key then
        return
      end
    end
    st.ws.fstat[st.key], st.ws.fstat_at[st.key] = nil, nil
  end
end

--- Recompute cache keys after the workspace learned its case handling.
---@param ws perforated.Workspace
function M.rekey(ws)
  for _, st in pairs(states) do
    if st.ws == ws then
      st.key = p4.key(ws, st.path)
    end
  end
end

--- The buffer whose name is exactly `path`. Unlike `vim.fn.bufnr(path)`, which treats its
--- argument as a pattern (`/ws/a.c` matches `/ws/a.cpp`), this never returns another file.
---@param path string absolute path
---@return integer? buf
function M.find(path)
  path = vim.fs.normalize(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == path then
      return b
    end
  end
end

--- Ask again for the buffers whose first fstat was refused: the connection is back, and nothing
--- else would until the user re-enters them.
---@param ws perforated.Workspace
function M.retry_pending(ws)
  for buf, st in pairs(states) do
    if st.ws == ws and st.status == 'pending' then
      M.refresh(buf)
    end
  end
end

--- Re-check every buffer of a workspace now, in one batch (`:P4 refresh`).
---@param ws perforated.Workspace
---@param cb fun(ok: boolean, n: integer)  n = buffers checked
function M.refresh_all(ws, cb)
  local n = 0
  for buf, st in pairs(states) do
    if st.ws == ws then
      M.refresh(buf)
      n = n + 1
    end
  end
  flush(ws, function(ok)
    cb(ok, n)
  end)
end

--- All states (for workspace-wide operations such as polling).
---@return table<integer, perforated.BufState>
function M.all()
  return states
end

function M._reset()
  for buf in pairs(states) do
    M.detach(buf)
  end
  batches = {}
end

return M
