--- Integrate / cherry-pick (`:P4 integrate [CL]`, `I` on a submitted changelist).
---
---   1. The source is the common directory of the changelist's files (`describe -s`).
---   2. The target is a path (`//depot/rel/...`) or a branch spec (`-b name`); the last
---      answer is remembered for the session. The first time, the client's stream is offered,
---      where its files are (a virtual stream's are its parent's: `default_target`).
---      Relative paths line up: the source is cut to the target's depth (`source_root`).
---   3. Preview (`integrate -n`) → confirmation → `integrate -c <target CL>` → resolve (clean
---      merges are accepted; conflicts go to the merge tool).
---
--- Without a changelist, you're asked for a source path and pick one of its submitted
--- changelists.

local M = {}

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

--- Longest common directory of depot paths (without the trailing slash).
---@param files string[]
---@return string?
function M.common_dir(files)
  local dir
  for _, f in ipairs(files) do
    local d = f:match('^(.*)/[^/]*$')
    if not dir then
      dir = d
    else
      while dir and d:sub(1, #dir + 1) ~= dir .. '/' and d ~= dir do
        dir = dir:match('^(.*)/[^/]*$')
      end
    end
  end
  if dir == '/' or dir == '' then
    return nil
  end
  return dir
end

--- Arguments for the integrate itself (target changelist and `-n` added by the caller). A
--- path target gets `-F`: in a stream client p4 otherwise insists on a stream view ("Must use
--- a stream view to merge into //s2") for any integrate between streams; `-F` allows the
--- view given, and is ignored outside streams.
---@param src string  source directory
---@param change string
---@param target string  a path, or '-b <branch>'
---@return string[]
local function integ_args(src, change, target)
  local branch = target:match('^%-b%s+(%S+)')
  if branch then
    return { '-b', branch, '-s', src .. '/...@=' .. change }
  end
  local tgt = target:gsub('/%.%.%.$', ''):gsub('/$', '')
  return { '-F', M.source_root(src, tgt) .. '/...@=' .. change, tgt .. '/...' }
end

--- The source directory matching a target path: the source cut to the target's depth, so
--- relative paths line up — files under `//stream1/app/src` integrated into `//stream2/...`
--- come from `//stream1/...` (`@=CL` keeps it to that changelist's files) and land in
--- `//stream2/app/src/…`, not at the top of `//stream2`. A target as deep as the source (or
--- deeper) takes the source as it is.
---@param src string  source directory (no trailing slash)
---@param tgt string  target directory (no trailing slash or `...`)
---@return string
function M.source_root(src, tgt)
  local depth = #vim.split(tgt:sub(3), '/', { plain = true })
  local parts = vim.split(src:sub(3), '/', { plain = true })
  if #parts <= depth then
    return src
  end
  return '//' .. table.concat(parts, '/', 1, depth)
end
M._integ_args = integ_args

--- Where this workspace keeps the files of its stream, from `where` rows of a path in the
--- client: each row's depot path less its client-relative tail (`//s/b2/src/... //c/src/...`
--- → `//s/b2`). A virtual stream's files are its parent's (any number of levels up), under
--- another name than the stream's; one `where` finds them.
---@param rows table[]  `where` records
---@param client string
---@return string?
function M.mapped_root(rows, client)
  local prefix = '//' .. client .. '/'
  for _, r in ipairs(rows) do
    local cf, df = r.clientFile, r.depotFile
    if not r.unmap and cf and df and cf:sub(1, #prefix) == prefix then
      local tail = cf:sub(#prefix) -- '/src/...'
      if df:sub(-#tail) == tail and #df > #tail then
        return df:sub(1, #df - #tail)
      end
    end
  end
end

--- The target offered first: the last answer this session, else the client's stream
--- (`//stream2/...`; relative paths are matched, see `source_root`) where the workspace keeps
--- its files: the source's directory looked up in the client (one `where`), so a virtual
--- stream's target is its files' (its parent's) path. The stream's name when the lookup maps
--- nothing. Nothing when the client isn't a stream client or the source is in its stream.
---@param ws perforated.Workspace
---@param src string  source directory
---@param cb fun(target: string)
function M.default_target(ws, src, cb)
  if ws.integrate_target then
    return cb(ws.integrate_target)
  end
  local stream = ws.info and ws.info.clientStream
  local client = ws:client()
  if not stream or stream == '' or not client then
    return cb('')
  end
  local root = M.source_root(src, stream)
  local rel = src:sub(#root + 2) -- the source's directory inside its stream
  local path = '//' .. client .. '/' .. (rel ~= '' and (rel .. '/') or '') .. '...'
  ws:run({ 'where', path }, {}, function(res)
    local target = M.mapped_root(res.records or {}, client) or stream
    cb(M.source_root(src, target) == target and '' or (target .. '/...'))
  end)
end

--- The integrate's target files that are behind their head revision (one `fstat` of the
--- preview's targets). p4 brings one that isn't opened up to date as part of the integrate
--- (`sync/integrate`); one opened at an older revision stays there, and submitting it will
--- need a sync and a second resolve.
---@param ws perforated.Workspace
---@param recs table[]  the preview's records
---@param cb fun(stale: { depotFile: string, clientFile: string?, have: integer, head: integer, opened: boolean }[])
function M._stale(ws, recs, cb)
  local files = {}
  for _, r in ipairs(recs) do
    if r.depotFile then
      files[#files + 1] = r.depotFile
    end
  end
  if #files == 0 then
    return cb({})
  end
  ws:run({ 'fstat', '-T', 'depotFile,clientFile,haveRev,headRev,action' }, {
    globals = { '-x', '-' },
    stdin = files,
  }, function(res)
    local out = {}
    for _, f in ipairs(res.records or {}) do
      local have, head = tonumber(f.haveRev), tonumber(f.headRev)
      if f.depotFile and have and head and have < head then
        out[#out + 1] = {
          depotFile = f.depotFile,
          clientFile = f.clientFile,
          have = have,
          head = head,
          opened = f.action ~= nil,
        }
      end
    end
    table.sort(out, function(a, b)
      return a.depotFile < b.depotFile
    end)
    cb(out)
  end)
end

--- The confirmation, saying which target files are behind head and what that means; with one
--- opened behind head: sync them (or the workspace) first, integrate anyway, or cancel.
---@param ws perforated.Workspace
---@param question string
---@param stale table[]  (`_stale`)
---@return 'integrate'|'sync_files'|'sync_workspace'|nil
function M._ask(ws, question, stale)
  local confirm = require('perforated.ui.prompt').confirm
  if #stale == 0 then
    return confirm(question, '&Integrate\n&Cancel', 2) == 1 and 'integrate' or nil
  end
  local function name(f)
    local path = f.clientFile or f.depotFile
    if ws.root and path:sub(1, #ws.root + 1) == ws.root .. '/' then
      return path:sub(#ws.root + 2)
    end
    return path
  end
  local opened = 0
  local lines = { question, '', 'Not at the latest revision:' }
  for i, f in ipairs(stale) do
    if i > 8 then
      lines[#lines + 1] = ('  … and %d more'):format(#stale - 8)
      break
    end
    lines[#lines + 1] = ('  %s  you have #%d, head #%d%s'):format(
      name(f),
      f.have,
      f.head,
      f.opened and ' (checked out)' or ''
    )
  end
  for _, f in ipairs(stale) do
    opened = opened + (f.opened and 1 or 0)
  end
  if opened < #stale then
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'p4 brings the files not checked out to the latest revision for the merge.'
  end
  if opened == 0 then
    return confirm(table.concat(lines, '\n'), '&Integrate\n&Cancel', 2) == 1 and 'integrate' or nil
  end
  lines[#lines + 1] = ''
  lines[#lines + 1] = 'A checked-out file stays at its revision: submitting it will need a sync and'
  lines[#lines + 1] = 'a second resolve. Sync first (your edits are resolved against the latest'
  lines[#lines + 1] = 'revision, then the integrate is previewed again)?'
  local choice = confirm(
    table.concat(lines, '\n'),
    ('&Sync the %d stale file(s), then integrate\nSync the &whole workspace, then integrate\n&Integrate without syncing\n&Cancel'):format(
      #stale
    ),
    4
  )
  return ({ 'sync_files', 'sync_workspace', 'integrate' })[choice]
end

--- Sync first: the stale files (or the whole workspace) without the sync's own question, then
--- resolve the integrate's files the sync left unresolved (clean merges taken, conflicts to the
--- merge tool). `cb(false)` (the integrate stops, saying why) if p4 couldn't update one of
--- them, the sync failed, or one is still unresolved.
---@param ws perforated.Workspace
---@param stale table[]  (`_stale`)
---@param whole boolean  the whole workspace
---@param cb fun(ok: boolean)
local function sync_first(ws, stale, whole, cb)
  local p4 = require('perforated.p4')
  local ours = {}
  local args = {}
  for _, f in ipairs(stale) do
    ours[f.depotFile] = true
    if f.clientFile then
      ours[vim.fs.normalize(f.clientFile)] = true
    end
    if not whole then
      args[#args + 1] = p4.escape(f.clientFile or f.depotFile)
    end
  end
  local shown = #args == 1 and vim.fn.fnamemodify(stale[1].clientFile or '', ':t')
    or (#args .. ' files')
  local synced = true
  require('perforated.ops')._run_sync(ws, args, shown, nil, false, function(ok)
    synced = ok
  end, function(left)
    local problems = left and left.problems or { clobbered = {}, errors = {} }
    for _, path in ipairs(problems.clobbered or {}) do
      if ours[vim.fs.normalize(path)] then
        notify(
          ("integrate stopped: p4 couldn't update %s (writable, not checked out)"):format(path),
          vim.log.levels.ERROR
        )
        return cb(false)
      end
    end
    if not synced then
      notify('integrate stopped: the sync failed or was stopped (:P4 jobs)', vim.log.levels.ERROR)
      return cb(false)
    end
    local mine, others = {}, 0
    for _, r in ipairs(left and left.unresolved or {}) do
      if ours[r.depotFile] or (r.clientFile and ours[vim.fs.normalize(r.clientFile)]) then
        mine[#mine + 1] = r.clientFile
      else
        others = others + 1
      end
    end
    if others > 0 then
      notify(
        ('%d other file(s) need resolving after the sync: in the quickfix list'):format(others),
        vim.log.levels.WARN
      )
    end
    if #mine == 0 then
      return cb(true)
    end
    require('perforated.resolve').run(ws, mine, function(_, unresolved)
      if (unresolved or 0) > 0 then
        notify(
          ('integrate stopped: %d file(s) still need resolving after the sync (R in the quickfix list, then I again)'):format(
            unresolved
          ),
          vim.log.levels.WARN
        )
        return cb(false)
      end
      cb(true)
    end)
  end)
end

--- Preview, confirm, integrate, resolve.
---@param ws perforated.Workspace
---@param change string
---@param src string
---@param target string
---@param into string  target changelist
---@param cb fun(ok: boolean)
local function go(ws, change, src, target, into, cb)
  local qf = require('perforated.ui.qf')
  local args = integ_args(src, change, target)
  local cl_args = into == 'default' and {} or { '-c', into }
  local jobs = require('perforated.jobs')
  local preview = {
    busy = 'Checking what to integrate…',
    delay = 500,
    verb = 'integrate preview',
  }
  local title = ('integrate preview CL %s'):format(change)
  local cmd = vim.list_extend(vim.list_extend({ 'integrate', '-n' }, cl_args), args)
  jobs.run(ws, title, cmd, preview, function(res)
    if res.stopped then
      return cb(false)
    end
    local items = {}
    for _, r in ipairs(res.records) do
      if r.depotFile then
        items[#items + 1] = qf.item(
          r.clientFile or r.depotFile,
          ('%s ← %s'):format(r.action or '?', r.fromFile or '?'),
          {
            depotFile = r.depotFile,
            action = r.action,
            kind = 'integrate_preview',
          }
        )
      end
    end
    if #items == 0 then
      if res.errors[1] then
        notify('integrate failed: ' .. res.errors[1], vim.log.levels.ERROR)
      else
        notify('nothing to integrate: ' .. (res.warnings[1] or 'no files'), vim.log.levels.WARN)
      end
      return cb(false)
    end
    local preview_list = qf.set({
      title = ('P4 integrate CL %s preview'):format(change),
      kind = 'integrate_preview',
      items = items,
    })
    local question = ('Integrate CL %s (%d file(s)) from %s into %s?'):format(
      change,
      #items,
      target:match('^%-b') and (src .. '/...') or (args[2]:gsub('@=.*$', '')),
      target
    )
    local function integrate_now()
      local opts = { busy = ('Merging CL %s…'):format(change), effect = 'opened for integrate' }
      title = ('integrate CL %s'):format(change)
      cmd = vim.list_extend(vim.list_extend({ 'integrate' }, cl_args), args)
      jobs.run(ws, title, cmd, opts, function(done)
        if done.stopped then
          require('perforated.checkout').changed(ws)
          return cb(false)
        end
        local targets = {}
        for _, r in ipairs(done.records) do
          if r.clientFile then
            targets[#targets + 1] = r.clientFile
          end
        end
        if #done.errors > 0 and #targets == 0 then
          notify('integrate failed: ' .. done.errors[1], vim.log.levels.ERROR)
          return cb(false)
        end
        notify(('integrated %d file(s) from CL %s; resolving…'):format(#targets, change))
        require('perforated.checkout').changed(ws)
        require('perforated.resolve').run(ws, targets, function(_, left, unknown)
          -- Every file resolved: the preview has done its job (one left: resolve's own list).
          if left == 0 and not unknown then
            qf.done(preview_list, ' · integrated')
          end
          cb(true)
        end)
      end)
    end
    M._stale(ws, res.records, function(stale)
      local choice = M._ask(ws, question, stale)
      if choice == 'integrate' then
        return integrate_now()
      elseif choice == 'sync_files' or choice == 'sync_workspace' then
        return sync_first(ws, stale, choice == 'sync_workspace', function(ok)
          if not ok then
            return cb(false)
          end
          -- Again from the preview: the sync can change what the integrate does; the
          -- confirmation comes again.
          go(ws, change, src, target, into, cb)
        end)
      end
      cb(false)
    end)
  end)
end

--- Cherry-pick a submitted changelist into this workspace.
---@param ws perforated.Workspace
---@param change string?  nil = pick from a source path's submitted changelists
---@param cb fun(ok: boolean)?
function M.run(ws, change, cb)
  cb = cb or function() end
  if not change then
    return require('perforated.ui.prompt').input(
      { prompt = 'Integrate from (source path): ', default = ws.integrate_src or '' },
      function(src)
        if not src or vim.trim(src) == '' then
          return cb(false)
        end
        src = vim.trim(src):gsub('/%.%.%.$', ''):gsub('/$', '')
        ws.integrate_src = src .. '/...'
        require('perforated.changelists').submitted_changes(
          ws,
          { path = src .. '/...', max = 100 },
          function(changes, err)
            if not changes then
              notify(tostring(err), vim.log.levels.ERROR)
              return cb(false)
            end
            require('perforated.picker').pick({
              title = 'Integrate which changelist? · ' .. src,
              items = changes,
              format = function(c)
                return ('%-8s %-12s %s'):format(
                  c.change,
                  c.user or '',
                  vim.trim((c.desc or ''):match('[^\n]*') or '')
                )
              end,
              preview_buf = require('perforated.views.change_info').previewer(ws), -- the `K` popup
              on_choice = function(chosen)
                if chosen then
                  M.run(ws, chosen[1].change, cb)
                else
                  cb(false)
                end
              end,
            })
          end
        )
      end
    )
  end
  require('perforated.changelists').describe(ws, { change }, {}, function(by, err)
    local d = by[change]
    if not d and err then
      notify(('could not read CL %s: %s'):format(change, err), vim.log.levels.ERROR)
      return cb(false)
    end
    if not d or d.rec.status ~= 'submitted' then
      notify(('CL %s is not a submitted changelist'):format(change), vim.log.levels.ERROR)
      return cb(false)
    end
    local src = M.common_dir(vim.tbl_map(function(f)
      return f.depotFile
    end, d.files))
    if not src then
      notify('could not find a common source directory for CL ' .. change, vim.log.levels.ERROR)
      return cb(false)
    end
    local function ask(default)
      require('perforated.ui.prompt').input({
        prompt = ('Integrate CL %s from %s/... into (path or -b branch): '):format(change, src),
        default = default,
      }, function(target)
        if not target or vim.trim(target) == '' then
          return cb(false)
        end
        target = vim.trim(target)
        ws.integrate_target = target
        require('perforated.checkout_prompt').pick_change(ws, function(into, _, created)
          if not into then
            return cb(false)
          end
          go(ws, change, src, target, into, function(ok)
            if not ok and created then
              -- Made for this integrate, which didn't happen (cancelled at the preview, nothing
              -- to integrate, failed): don't leave an empty changelist behind.
              ws:run({ 'change', '-d', into }, {}, function()
                require('perforated.checkout').changed(ws)
                cb(false)
              end)
              return
            end
            cb(ok)
          end)
        end, {
          title = 'Open the integrated files in',
          copy_desc = { change = change, desc = d.rec.desc or '' },
        })
      end)
    end
    M.default_target(ws, src, ask)
  end)
end

return M
