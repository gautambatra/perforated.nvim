--- M4 operations: shelve / unshelve / delete shelved files, submit, sync, delete, move.
--- No UI beyond confirmations and results; views call these and refresh on `User
--- PerforatedChanged`. Problems that concern files go to quickfix with p4's reason as text.

local p4 = require('perforated.p4')
local co = require('perforated.checkout')
local cls = require('perforated.changelists')

local M = {}

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

--- All messages of a result (errors first).
---@param res perforated.RunResult
---@return string[]
local function messages(res)
  return vim.list_extend(vim.list_extend({}, res.errors), res.warnings)
end

--- "<file> - <reason>" messages matching `pattern` (nil = any) as quickfix items.
---@param ws perforated.Workspace
---@param texts string[]
---@param pattern string?
---@param kind string
---@return table[]
local function file_items(ws, texts, pattern, kind)
  local qf = require('perforated.ui.qf')
  local items = {}
  for _, t in ipairs(texts) do
    -- Paths can hold spaces and " - ", and "must resolve" repeats the path after the reason, so
    -- the separator is the one before the reason we want; failing that, the one after the
    -- revision, else the last. Only a path counts: p4's sentences stay out of the list.
    local path, reason
    if pattern then
      path, reason = t:match('^(/.-) %- (' .. pattern .. '.*)$')
    else
      path, reason = t:match('^(/.-#%d+) %- (.+)$')
      if not path then
        path, reason = t:match('^(/.+) %- (.+)$')
      end
    end
    if path then
      local depot = path:gsub('#.*$', '')
      local local_path = depot
      if depot:match('^//') and ws.root then
        -- //client/... → workspace path; //depot/... is resolved when the entry is used
        local client = ws:client()
        if client and depot:sub(1, #client + 3) == '//' .. client .. '/' then
          local_path = ws.root .. depot:sub(#client + 3)
        end
      end
      items[#items + 1] = qf.item(local_path, reason, { depotFile = depot, kind = kind })
    end
  end
  return items
end
M._file_items = file_items

--- Local paths from p4's "Can't clobber writable file <path>" messages (sync, unshelve). They
--- have no " - " separator, so `file_items` doesn't see them.
---@param texts string[]
---@return string[]
local function clobbered(texts)
  local out = {}
  for _, t in ipairs(texts) do
    local path = t:match("^[Cc]an't clobber writable file (.+)$")
    if path then
      out[#out + 1] = vim.trim(path)
    end
  end
  return out
end

--- Quickfix items for the files a sync couldn't overwrite.
---@param texts string[]
---@return table[]
local function clobber_items(texts)
  local qf = require('perforated.ui.qf')
  return vim.tbl_map(function(path)
    return qf.item(path, "can't clobber writable file (not opened)", { kind = 'sync_attention' })
  end, clobbered(texts))
end
M._clobbered = clobbered

--- Refresh the state of workspace buffers (all of them, or the files given).
---@param ws perforated.Workspace
---@param paths string[]?
local function refresh(ws, paths)
  local buffer = require('perforated.buffer')
  if paths then
    for _, b in ipairs(co.bufs_for(ws, paths)) do
      buffer.refresh(b)
    end
    return
  end
  for b, st in pairs(buffer.all()) do
    if st.ws == ws then
      buffer.refresh(b)
    end
  end
end

--- Refresh the buffers of depot files: those whose record names one, and those without a
--- record (a file unshelved for add had none).
---@param ws perforated.Workspace
---@param depot_files string[]
local function refresh_depot(ws, depot_files)
  local want = {}
  for _, f in ipairs(depot_files) do
    want[f] = true
  end
  local buffer = require('perforated.buffer')
  for b, st in pairs(buffer.all()) do
    if st.ws == ws and (not st.rec or want[st.rec.depotFile]) then
      buffer.refresh(b)
    end
  end
end

local function confirm(msg, choices, default)
  return require('perforated.ui.prompt').confirm(msg, choices or '&Yes\n&No', default or 2) == 1
end

-- ---------------------------------------------------------------------------------------------
-- Shelve
-- ---------------------------------------------------------------------------------------------

--- p4 can't shelve the default changelist: offer to move its files (all, or `paths`) to a new
--- changelist (the description float; one `change -i` with the files) and shelve that.
---@param ws perforated.Workspace
---@param paths string[]?  nil = every file opened in the default changelist
---@param cb fun(ok: boolean)
function M.shelve_default(ws, paths, cb)
  local release = require('perforated.ui.prompt').hold("the default changelist's files")
  cls.fstat_change(ws, 'default', function(recs, res)
    release()
    if not recs then
      notify("can't shelve: " .. (res.errors[1] or vim.trim(res.stderr or '')), vim.log.levels.WARN)
      return cb(false)
    end
    local want
    if paths then
      want = {}
      for _, path in ipairs(paths) do
        want[p4.key(ws, path)] = true
      end
    end
    local depot, local_paths = {}, {}
    for _, r in ipairs(recs) do
      if
        not want
        or (r.clientFile and want[p4.key(ws, r.clientFile)])
        or want[p4.key(ws, r.depotFile)]
      then
        depot[#depot + 1] = r.depotFile
        local_paths[#local_paths + 1] = r.clientFile or r.depotFile
      end
    end
    if #depot == 0 then
      notify('nothing to shelve in the default changelist', vim.log.levels.WARN)
      return cb(false)
    end
    local all = #depot == #recs
    local msg = ("Files in the default changelist can't be shelved. Move %s to a new changelist and shelve that?"):format(
      all and ('its %d file(s)'):format(#depot) or ('%d of its %d file(s)'):format(#depot, #recs)
    )
    if not confirm(msg, '&Shelve in a new changelist\n&Cancel', 1) then
      return cb(false)
    end
    require('perforated.views.change_editor').new(ws, {
      title = ('New changelist for %d file(s) to shelve'):format(#depot),
      files = depot,
      on_done = function(cl)
        if not cl then
          return cb(false)
        end
        co.changed(ws, { files = local_paths, changes = { 'default', cl } })
        M.shelve(ws, cl, nil, cb)
      end,
    })
  end)
end

--- Shelve a changelist's opened files (or some of them), replacing shelved versions after a
--- confirmation. Shelving a whole changelist whose shelf also holds files no longer opened in
--- it offers a third choice, "replace all" (`shelve -r`): the shelf becomes exactly the opened
--- files, those others removed (`-f` alone would keep them).
---@param ws perforated.Workspace
---@param change string
---@param paths string[]?  nil = every file opened in the changelist
---@param cb fun(ok: boolean)?
function M.shelve(ws, change, paths, cb)
  cb = cb or function() end
  if change == 'default' then
    return M.shelve_default(ws, paths, cb)
  end
  -- From the command on, while the shelf is checked too (hidden while a question is up).
  local task = require('perforated.ui.toast').task(
    paths and ('Shelving %d file(s) in CL %s…'):format(#paths, change)
      or ('Shelving CL %s…'):format(change)
  )
  local cfg = require('perforated.config').get().shelve or {}
  local leave = cfg.unchanged == 'leave'
  --- `existing`: the shelf's files before (an unchanged file's older version stays with `-f`).
  local function run(replace_all, existing)
    local args = { 'shelve', replace_all and '-r' or '-f' }
    if leave then
      vim.list_extend(args, { '-a', 'leaveunchanged' })
    end
    if (cfg.parallel or 0) > 0 then
      args[#args + 1] = ('--parallel=threads=%d'):format(cfg.parallel)
    end
    vim.list_extend(args, { '-c', change })
    -- A job: shelving uploads every file's content.
    local opts = { task = task, effect = 'shelved' }
    if paths then
      opts.globals, opts.stdin = { '-x', '-' }, p4.escape_all(paths)
    end
    local title = ('shelve CL %s'):format(change)
    require('perforated.jobs').run(ws, title, args, opts, function(res)
      task.done()
      -- p4 names every file, then those `-a leaveunchanged` left out ("unchanged, not shelved").
      local named, unchanged = {}, {}
      for _, r in ipairs(res.records) do
        local f = r.depotFile or r.clientFile
        if f then
          (r.action == 'unchanged, not shelved' and unchanged or named)[f] = true
        end
      end
      local n, nun, kept = 0, 0, 0
      for f in pairs(named) do
        n = n + (unchanged[f] and 0 or 1)
      end
      for f in pairs(unchanged) do
        nun = nun + 1
        for _, e in ipairs(not replace_all and existing or {}) do
          kept = kept + (e.depotFile == f and 1 or 0)
        end
      end
      local extra = nun > 0
          and (' (%d unchanged, not shelved%s)'):format(
            nun,
            kept > 0 and ('; %d kept an older shelved version'):format(kept) or ''
          )
        or nil
      co.report('shelve', res, n, extra)
      co.changed(ws, { changes = { change } })
      cb(#res.errors == 0 and #res.records > 0 and not res.stopped)
    end)
  end

  --- Ask before replacing an existing shelf. `extra`: shelved files no longer opened in the
  --- changelist (whole-changelist shelves only).
  local function ask(existing, extra)
    local what = paths and (#paths .. ' file(s)') or 'the shelf'
    local msg = ('CL %s already has %d shelved file(s). Replace %s with your workspace versions?'):format(
      change,
      #existing,
      what
    )
    task.pause()
    if not extra or #extra == 0 then
      if not confirm(msg, '&Replace\n&Cancel') then
        return cb(false)
      end
      return run(false, existing)
    end
    local names = vim.tbl_map(function(f)
      return '  ' .. f
    end, vim.list_slice(extra, 1, 8))
    if #extra > 8 then
      names[#names + 1] = ('  … and %d more'):format(#extra - 8)
    end
    msg = msg
      .. ('\n\n%d shelved file(s) are no longer opened in CL %s:\n'):format(#extra, change)
      .. table.concat(names, '\n')
      .. '\n\nReplace keeps them in the shelf; Replace all removes them.'
      .. (leave and ' Replace all also drops unchanged files from the shelf.' or '')
    local choice =
      require('perforated.ui.prompt').confirm(msg, '&Replace\nReplace &all\n&Cancel', 3)
    if choice == 1 or choice == 2 then
      return run(choice == 2, existing)
    end
    cb(false)
  end

  -- At once: the shelf, and (a whole changelist) the files opened in it, for "replace all".
  local asks = {
    function(done)
      cls.shelved_files(ws, { change }, done)
    end,
  }
  if not paths then
    asks[2] = function(done)
      ws:run({ 'opened', '-c', change }, {}, done)
    end
  end
  local release = require('perforated.ui.prompt').hold(("CL %s's shelf"):format(change))
  cls.all(asks, function(r)
    release()
    if r[1][2] then
      -- Unknown is not "no shelf": `shelve -f` would replace one without asking.
      task.done()
      notify(
        ("can't shelve CL %s: reading its shelf failed: %s"):format(change, r[1][2]),
        vim.log.levels.ERROR
      )
      return cb(false)
    end
    local existing = r[1][1][change] or {}
    if #existing == 0 then
      return run(false)
    end
    if paths then
      return ask(existing, nil) -- `-r` acts on the whole shelf: not offered for some files
    end
    local open = {}
    for _, rec in ipairs(r[2][1].records) do
      open[rec.depotFile or ''] = true
    end
    local extra = {}
    for _, f in ipairs(existing) do
      if f.depotFile and not open[f.depotFile] then
        extra[#extra + 1] = f.depotFile
      end
    end
    table.sort(extra)
    ask(existing, extra)
  end)
end

--- Delete shelved files (all of a changelist's, or some).
---@param ws perforated.Workspace
---@param change string
---@param depot_files string[]?
---@param cb fun(ok: boolean)?
function M.delete_shelved(ws, change, depot_files, cb)
  cb = cb or function() end
  local what = depot_files and (#depot_files == 1 and depot_files[1] or (#depot_files .. ' files'))
    or ('every shelved file of CL ' .. change)
  if not confirm(('Delete %s from the shelf?'):format(what), '&Delete\n&Cancel') then
    return cb(false)
  end
  local args = vim.list_extend({ 'shelve', '-d', '-c', change }, depot_files or {})
  local opts = {
    busy = ('Deleting shelved files of CL %s…'):format(change),
    effect = 'deleted from the shelf',
    single = depot_files and #depot_files == 1,
  }
  local title = ('delete shelved CL %s'):format(change)
  require('perforated.jobs').run(ws, title, args, opts, function(res)
    if res.stopped then
      co.changed(ws, { changes = { change } })
      return cb(false)
    end
    if #res.errors > 0 then
      notify('delete shelved failed: ' .. res.errors[1], vim.log.levels.ERROR)
    else
      notify(('deleted shelved files of CL %s'):format(change))
    end
    co.changed(ws, { changes = { change } })
    cb(#res.errors == 0)
  end)
end

--- Unshelve into a changelist. Files that need a resolve (already opened) are listed in
--- quickfix; writable unopened files are only clobbered after a confirmation (`-f`).
---@param ws perforated.Workspace
---@param shelf string
---@param depot_files string[]?  nil = every shelved file
---@param target string?  nil = the shelf's own changelist when it is ours, else a picked one
---@param cb fun(ok: boolean)?
function M.unshelve(ws, shelf, depot_files, target, cb)
  cb = cb or function() end
  -- From the command on, while the target is found too (hidden while a question is up).
  local task = require('perforated.ui.toast').task(('Unshelving CL %s…'):format(shelf))
  --- `force` (`-f`): the retry of the files p4 refused (`files`, local paths) after a
  --- confirmation; `first` is what the first run did: its count, messages and depot files.
  local function run(into, force, files, first)
    local args = { 'unshelve', '-s', shelf, '-c', into }
    if force then
      table.insert(args, 2, '-f')
    end
    vim.list_extend(args, files and p4.escape_all(files) or depot_files or {})
    -- A job: unshelving downloads every file's content.
    local opts = { task = task, effect = 'unshelved' }
    require('perforated.jobs').run(ws, 'unshelve CL ' .. shelf, args, opts, function(res)
      task.done()
      local texts = messages(res)
      local refused = clobbered(res.errors)
      local unshelved = 0
      for _, t in ipairs(texts) do
        if t:find(' %- unshelved') then
          unshelved = unshelved + 1
        end
      end
      -- A refused file has a record too: it isn't unshelved.
      unshelved = math.max(unshelved, #res.records) - #refused
      local depot = {}
      for _, r in ipairs(res.records) do
        depot[#depot + 1] = r.depotFile -- (nil for a message: not added)
      end
      if res.stopped then
        unshelved = 0
      end
      if first then
        unshelved = unshelved + first.unshelved
        texts = vim.list_extend(vim.list_extend({}, first.texts), texts)
        depot = vim.list_extend(vim.list_extend({}, first.depot), depot)
      end
      if #refused > 0 and not force and not res.stopped then
        if
          confirm(
            'Some workspace files are writable but not opened. Overwrite them with the shelved versions?',
            '&Overwrite\n&Cancel'
          )
        then
          -- Only those: the others are unshelved already (again would download them twice).
          local done = {
            unshelved = unshelved,
            texts = vim.tbl_filter(function(t)
              return not t:match("^[Cc]an't clobber writable file ")
            end, texts),
            depot = depot,
          }
          return run(into, true, refused, done)
        end
      end
      local resolve = file_items(ws, texts, 'must resolve', 'unresolved')
      if res.stopped then
        if first then
          notify(('unshelved %d file(s) from CL %s, then stopped'):format(first.unshelved, shelf))
        end
      elseif #res.errors > 0 and unshelved == 0 then
        notify('unshelve failed: ' .. res.errors[1], vim.log.levels.ERROR)
      else
        notify(
          ('unshelved %d file(s) from CL %s into %s'):format(
            unshelved,
            shelf,
            into == 'default' and 'the default changelist' or ('CL ' .. into)
          )
        )
      end
      if #resolve > 0 then
        require('perforated.ui.qf').set({
          title = 'P4 unshelve · must resolve (R resolves)',
          kind = 'unresolved',
          items = resolve,
        })
      end
      -- Only the unshelved files and the changelists changed: not the have list or the
      -- other opened files (a full refresh re-reads both, slow on a large workspace).
      co.changed(ws, { files = depot })
      if not require('perforated.poll').following(ws) then
        refresh_depot(ws, depot) -- (else the poll's follow-up to the change does)
      end
      cb(unshelved > 0)
    end)
  end
  if target then
    return run(target)
  end
  p4.pending_changes(ws, function(changes)
    for _, c in ipairs(changes or {}) do
      if c.change == shelf then
        return run(shelf) -- our own pending changelist in this client
      end
    end
    task.pause()
    co.pick_change(ws, function(cl)
      if cl then
        run(cl)
      else
        cb(false)
      end
    end)
  end, nil, { reuse = true })
end

--- Delete a pending changelist. p4 only deletes an empty one, so after a single confirmation
--- its opened files are moved to the default changelist (or reverted) and its shelved files are
--- deleted first. Changelists of other clients need `change.allow_force` (`change -d -f`).
---@param ws perforated.Workspace
---@param change string
---@param cb fun(ok: boolean)?
function M.delete_change(ws, change, cb)
  cb = cb or function() end
  if change == 'default' then
    notify('the default changelist cannot be deleted', vim.log.levels.WARN)
    return cb(false)
  end
  -- From the command on, while the changelist is looked at too (hidden while asking).
  local task = require('perforated.ui.toast').task(('Deleting CL %s…'):format(change))
  local release = require('perforated.ui.prompt').hold('CL ' .. change)
  local outer = cb
  cb = function(ok)
    release()
    task.done()
    outer(ok)
  end
  -- At once: the changelist and its shelf (`describe -S -s`), and its opened files here.
  cls.all({
    function(done)
      cls.shelf(ws, change, done)
    end,
    function(done)
      cls.fstat_change(ws, change, done)
    end,
  }, function(r)
    local rec, shelved, recs = r[1][1], r[1][2], r[2][1]
    if r[1][3] then
      notify(('could not read CL %s: %s'):format(change, r[1][3]), vim.log.levels.ERROR)
      return cb(false)
    end
    if not rec or rec.status ~= 'pending' then
      notify(('CL %s is not a pending changelist'):format(change), vim.log.levels.ERROR)
      return cb(false)
    end
    local force = rec.client ~= ws:client()
    if force and not require('perforated.config').get().change.allow_force then
      notify(
        ('CL %s belongs to client %s: deleting it needs change.allow_force (p4 change -d -f)'):format(
          change,
          rec.client or '?'
        ),
        vim.log.levels.WARN
      )
      return cb(false)
    end
    -- Another client's changelist: only `describe` sees the files opened there.
    local function others(k)
      if not force then
        return k(0)
      end
      cls.describe(ws, { change }, {}, function(by)
        k(#((by[change] or {}).files or {}))
      end)
    end
    others(function(nothers)
      if nothers > 0 then
        -- Their opened files belong to the other client: they can't be moved or reverted from
        -- here, and p4 refuses to delete a changelist that still has them.
        notify(
          ('CL %s has %d file(s) opened in client %s: revert or move them there first'):format(
            change,
            nothers,
            rec.client or '?'
          ),
          vim.log.levels.WARN
        )
        return cb(false)
      end
      local paths = {}
      for _, f in ipairs(recs or {}) do
        if f.clientFile then
          paths[#paths + 1] = f.clientFile
        end
      end
      local nshelved = #shelved
      local what = {}
      if #paths > 0 then
        what[#what + 1] = ('%d opened file(s)'):format(#paths)
      end
      if nshelved > 0 then
        what[#what + 1] = ('%d shelved file(s), which will be deleted'):format(nshelved)
      end
      local title = ('Delete CL %s (%s)?'):format(
        change,
        vim.trim((rec.desc or ''):match('[^\n]*') or '')
      )
      local msg = #what > 0 and (title .. '\nIt has ' .. table.concat(what, ' and ') .. '.')
        or title
      local mode
      release()
      task.pause()
      if #paths > 0 then
        local choice = require('perforated.ui.prompt').confirm(
          msg .. '\nIts opened files:',
          '&Move them to the default changelist\n&Revert them (edits are lost)\n&Cancel',
          3
        )
        mode = ({ 'move', 'revert' })[choice]
      else
        mode = confirm(msg, '&Delete\n&Cancel') and 'delete' or nil
      end
      if not mode then
        return cb(false)
      end
      task.resume() -- p4 runs several commands (shelf, files, the changelist itself)
      local function delete()
        local args = force and { 'change', '-d', '-f', change } or { 'change', '-d', change }
        ws:run(args, {}, function(res)
          -- "Change N has … open file(s) … and can't be deleted." is not an error message.
          local refusal = vim.iter(res.warnings):find(function(t)
            return t:find("can't be deleted", 1, true) ~= nil
          end)
          local ok = #res.errors == 0 and not refusal
          if ok then
            notify(('deleted CL %s'):format(change))
            if ws.sticky_cl == change then
              ws.sticky_cl, ws.sticky_desc = nil, nil
            end
          else
            notify(
              ('could not delete CL %s: %s'):format(change, vim.trim(res.errors[1] or refusal)),
              vim.log.levels.ERROR
            )
          end
          -- Files moved to the default changelist are announced here (reverted ones were).
          local moved = mode == 'move' and #paths > 0 and paths or nil
          co.changed(ws, { files = moved, changes = { change } })
          cb(ok)
        end)
      end
      local function empty_files()
        if #paths == 0 then
          return delete()
        end
        if mode == 'revert' then
          return co.revert(ws, paths, false, function()
            delete()
          end)
        end
        cls.reopen(ws, paths, 'default', function(res)
          if #res.errors > 0 then
            notify('could not move the files: ' .. res.errors[1], vim.log.levels.ERROR)
            co.changed(ws, { files = paths, changes = { change } })
            return cb(false)
          end
          co.refresh_bufs(ws, co.bufs_for(ws, paths))
          if res.stopped then
            co.changed(ws, { files = paths, changes = { change } })
            return cb(false)
          end
          delete()
        end, { quiet = true })
      end
      if nshelved == 0 then
        return empty_files()
      end
      local args = force and { 'shelve', '-d', '-f', '-c', change }
        or { 'shelve', '-d', '-c', change }
      -- No Ctrl+c: the busy pop-up outlives this step (`:P4 cancel` stops it).
      local opts = { effect = 'deleted from the shelf' }
      local job = ('delete shelved CL %s'):format(change)
      require('perforated.jobs').run(ws, job, args, opts, function(res)
        if res.stopped then
          co.changed(ws, { changes = { change } })
          return cb(false)
        end
        if #res.errors > 0 then
          notify('could not delete the shelf: ' .. res.errors[1], vim.log.levels.ERROR)
          co.changed(ws, { changes = { change } })
          return cb(false)
        end
        empty_files()
      end)
    end)
  end)
end

-- ---------------------------------------------------------------------------------------------
-- Submit
-- ---------------------------------------------------------------------------------------------

local function submitting(change)
  return change == 'default' and 'Submitting the default changelist…'
    or ('Submitting CL %s…'):format(change)
end

--- Run the submit itself.
---@param ws perforated.Workspace
---@param change string
---@param desc string?  required for the default changelist
---@param cb fun(ok: boolean, submitted: string?)
---@param files table[]?  its opened files' fstat records, when already fetched
---@param task table?  the busy pop-up `submit` showed (`toast.task`)
function M.run_submit(ws, change, desc, cb, files, task)
  local args = change == 'default' and { 'submit', '-d', desc or '' } or { 'submit', '-c', change }
  local label = change == 'default' and 'the default changelist' or ('CL ' .. change)
  local jobs = require('perforated.jobs')
  task = task or require('perforated.ui.toast').task(submitting(change))
  task.resume()
  local function go(before)
    local paths = {}
    for _, r in ipairs(before or {}) do
      if (r.change or 'default') == change and r.clientFile then
        paths[#paths + 1] = r.clientFile
      end
    end
    -- A job (`:P4 jobs`, `:P4 cancel`) without its own pop-ups: the busy one says it's running.
    local job, run_opts = jobs.start(ws, 'submit ' .. label, { quiet = true })
    task.resume(function()
      jobs.cancel(job)
    end)
    ws:run(args, run_opts, function(res)
      task.done()
      local submitted
      for _, r in ipairs(res.records) do
        submitted = submitted or r.submittedChange
      end
      local texts = messages(res)
      if submitted then
        local msg = ('submitted %s as CL %s (%d file(s))'):format(label, submitted, #paths)
        jobs.finish(job, msg)
        notify(msg)
        if ws.sticky_cl == change then
          ws.sticky_cl, ws.sticky_desc = nil, nil
        end
      else
        local renumbered
        for _, t in ipairs(texts) do
          renumbered = renumbered or t:match('p4 submit %-c (%d+)')
        end
        local first = res.errors[1] or texts[1] or 'submit failed'
        local msg = res.cancelled
            and ('submit cancelled: it may still have gone through, check %s'):format(label)
          or ('submit failed: ' .. first)
        jobs.finish(job, msg, res.cancelled and 'warn' or true)
        notify(msg, res.cancelled and vim.log.levels.WARN or vim.log.levels.ERROR)
        local items = file_items(ws, texts, nil, 'submit_error')
        if #items > 0 then
          require('perforated.ui.qf').set({
            title = 'P4 submit '
              .. label
              .. ' · failed'
              .. (renumbered and (' (now CL ' .. renumbered .. ')') or ''),
            kind = 'submit_error',
            items = items,
          })
        end
      end
      co.changed(ws)
      refresh(ws, paths)
      cb(submitted ~= nil, submitted)
    end)
  end
  -- The files (to refresh afterwards) are known when the confirmation already fetched them.
  if files then
    return go(files)
  end
  p4.fstat_opened(ws, {}, go)
end

--- `P` / `:P4 submit [CL]`: a confirmation float (files, description, warnings about stale,
--- unresolved or shelved files), then submit.
---@param ws perforated.Workspace
---@param change string
---@param cb fun(ok: boolean)?
function M.submit(ws, change, cb)
  cb = cb or function() end
  local status = require('perforated.status')
  -- From the command on, while the files are checked too (hidden while asking).
  local task = require('perforated.ui.toast').task(submitting(change))
  local function show(desc, files, shelved)
    task.pause()
    if #files == 0 then
      notify(
        ('nothing to submit in %s'):format(
          change == 'default' and 'the default changelist' or ('CL ' .. change)
        ),
        vim.log.levels.WARN
      )
      return cb(false)
    end
    local header = {}
    for _, l in ipairs(vim.split(vim.trim(desc or ''), '\n', { plain = true })) do
      if #header < 6 then
        header[#header + 1] = '  ' .. l
      end
    end
    if change == 'default' then
      header = { '  (the default changelist: the description editor opens next)' }
    end
    header[#header + 1] = ''
    local nstale, nunres = 0, 0
    for _, f in ipairs(files) do
      if status.is_stale(f) then
        nstale = nstale + 1
      end
      if f.unresolved then
        nunres = nunres + 1
      end
    end
    header[#header + 1] = ('  %d file(s)'):format(#files)
    if nstale > 0 then
      header[#header + 1] = ('  ⚠ %d file(s) out of date: submit will fail until you sync and resolve'):format(
        nstale
      )
    end
    if nunres > 0 then
      header[#header + 1] = ('  ⚠ %d file(s) need resolving'):format(nunres)
    end
    if shelved > 0 then
      header[#header + 1] = ('  ⚠ %d shelved file(s): p4 refuses to submit until the shelf is deleted (z)'):format(
        shelved
      )
    end
    local items = {
      { key = 's', label = 'Submit', value = 'submit' },
      { key = 'c', label = 'Cancel', value = 'cancel' },
    }
    if change ~= 'default' then
      table.insert(items, 2, { key = 'e', label = 'Edit the description first', value = 'edit' })
    end
    local choice = require('perforated.ui.float').menu({
      title = change == 'default' and 'Submit the default changelist' or ('Submit CL ' .. change),
      header = header,
      items = items,
      relative = 'editor',
      grace = require('perforated.config').get().toast.confirm_grace, -- (keys dropped)
    })
    local v = choice and choice.value
    if v == 'edit' then
      return require('perforated.views.change_editor').edit(ws, change, {
        on_done = function(saved)
          if saved ~= nil then
            M.submit(ws, change, cb)
          else
            cb(false)
          end
        end,
      })
    elseif v ~= 'submit' then
      return cb(false)
    end
    if change == 'default' then
      return require('perforated.views.change_editor').compose(ws, {
        title = 'Submit the default changelist',
        on_done = function(text)
          if not text then
            return cb(false)
          end
          M.run_submit(ws, change, text, cb, files, task)
        end,
      })
    end
    M.run_submit(ws, change, nil, cb, files, task)
  end
  -- Fresh state for the warnings (stale / unresolved): `fstat -Ro` of the changelist's files,
  -- and at the same time its description and shelf (one `describe -S -s`).
  local asks = {
    function(done)
      cls.fstat_change(ws, change, done)
    end,
  }
  if change ~= 'default' then
    asks[2] = function(done)
      cls.shelf(ws, change, done)
    end
  end
  local release = require('perforated.ui.prompt').hold(
    change == 'default' and "the default changelist's files" or ("CL %s's files"):format(change)
  )
  cls.all(asks, function(r)
    release()
    local files, res = r[1][1], r[1][2]
    if not files then
      -- Offline, logged out…: not the same as an empty changelist.
      task.done()
      notify("can't submit: " .. (res.errors[1] or vim.trim(res.stderr or '')), vim.log.levels.WARN)
      return cb(false)
    end
    local rec, shelved = unpack(r[2] or {})
    show(rec and rec.desc, files, #(shelved or {}))
  end)
end

-- ---------------------------------------------------------------------------------------------
-- Sync
-- ---------------------------------------------------------------------------------------------

--- Reload unmodified buffers whose files changed on disk (no "file changed" prompts).
---@param ws perforated.Workspace
---@param paths string[]
function M.reload(ws, paths)
  for _, b in ipairs(co.bufs_for(ws, paths)) do
    if vim.api.nvim_buf_is_loaded(b) and not vim.bo[b].modified then
      local views = {}
      for _, w in ipairs(vim.fn.win_findbuf(b)) do
        views[w] = vim.api.nvim_win_call(w, vim.fn.winsaveview)
      end
      vim.api.nvim_buf_call(b, function()
        vim.cmd('silent! edit')
      end)
      for w, v in pairs(views) do
        pcall(vim.api.nvim_win_call, w, function()
          vim.fn.winrestview(v)
        end)
      end
    end
  end
end

--- `:P4 sync [args]` / `gy`: sync (no args = the whole workspace). Reloads affected buffers;
--- files that need attention (can't clobber, must resolve) go to quickfix.
---@param ws perforated.Workspace
---@param args string[]?  paths and revisions (`file#head`, `//...@123`, …)
---@param cb fun(ok: boolean)?
---@param note string?  something more the confirmation should say
function M.sync(ws, args, cb, note)
  cb = cb or function() end
  -- Every sync is confirmed, however it was started. With paths it's "get latest revision";
  -- without, a sync of the whole workspace.
  local shown = args and #args == 1 and vim.fn.fnamemodify(args[1], ':~:.')
    or (#(args or {}) .. ' files')
  -- Workspace files (`icon@2x.png`) need p4's wildcards escaped; arguments that carry a
  -- revision were escaped by the caller.
  args = vim.tbl_map(function(a)
    return vim.uv.fs_stat(a) and p4.escape(a) or a
  end, args or {})
  -- `//client/...@123` (from `:P4 sync @123`): the whole workspace to a revision.
  local ws_rev = #args == 1
    and ws:client()
    and args[1]:match('^//' .. vim.pesc(ws:client()) .. '/%.%.%.([@#].+)$')
  local question = #args == 0 and 'Sync the whole workspace?'
    or (ws_rev and ('Sync the whole workspace to %s?'):format(ws_rev))
    or (#args == 1 and (args[1]:match('[@#]') and ('Sync %s?'):format(shown) or ('Get the latest revision of %s?'):format(
      shown
    )))
    or ('Get the latest revisions of %s?'):format(shown)
  if note then
    question = question .. '\n\n' .. note
  end
  local sync_like = #args == 0 or ws_rev or (#args == 1 and args[1]:match('[@#]'))
  local verb = sync_like and '&Sync' or '&Get latest'
  local function start()
    M._run_sync(ws, args, shown, ws_rev, sync_like, cb)
  end
  -- Preview on request: `p4 sync -n`, then the same question with the counts.
  local choice = require('perforated.ui.prompt').confirm(question, verb .. '\n&Preview\n&Cancel', 3)
  if choice == 2 then
    return M.preview_sync(ws, args, function(summary)
      if summary and confirm(question .. '\n\n' .. summary, verb .. '\n&Cancel') then
        start()
      else
        cb(false)
      end
    end)
  elseif choice ~= 1 then
    return cb(false)
  end
  start()
end

--- Sync the whole workspace to a changelist (with the usual confirmation / preview).
---@param ws perforated.Workspace
---@param change string|integer
---@param cb fun(ok: boolean)?
function M.sync_to_change(ws, change, cb)
  M.sync(ws, { ('//%s/...@%s'):format(ws:client(), change) }, cb)
end

--- `:P4 sync @`: pick one of the recent submitted changelists in the client view, then sync
--- the workspace to it.
---@param ws perforated.Workspace
function M.pick_sync_change(ws)
  cls.submitted_changes(ws, { max = 100 }, function(changes, err)
    if not changes then
      return notify(tostring(err), vim.log.levels.ERROR)
    end
    require('perforated.picker').pick({
      title = 'Sync the workspace to…',
      items = changes,
      format = function(c)
        local t = tonumber(c.time)
        return ('%-8s %s %-12s %s'):format(
          c.change,
          t and os.date('%Y-%m-%d', t) or '',
          c.user or '',
          vim.trim((c.desc or ''):match('[^\n]*') or '')
        )
      end,
      preview_buf = require('perforated.views.change_info').previewer(ws), -- the `K` popup
      on_choice = function(chosen)
        if chosen then
          M.sync_to_change(ws, chosen[1].change)
        end
      end,
    })
  end)
end

--- A file's record for `sync_to_revision` / `pick_revision`: `p4 fstat`, so its have and
--- opened revisions are current. nil (with a message) when it isn't a file of the workspace.
---@param ws perforated.Workspace
---@param path string  depot or local path
---@param cb fun(rec: table?)
local function file_record(ws, path, cb)
  local release = require('perforated.ui.prompt').hold(vim.fs.basename(path))
  ws:run(
    { 'fstat', '-T', 'depotFile,clientFile,haveRev,workRev,action', p4.escape(path) },
    {},
    function(res)
      release()
      local rec = res.records[1]
      if rec and rec.clientFile then
        return cb(rec)
      end
      notify(
        not rec and res.errors[1] or (vim.fs.basename(path) .. ' is not in this workspace'),
        vim.log.levels.WARN
      )
      cb(nil)
    end
  )
end

--- Sync one file to one of its revisions (confirmed). p4 can't take a file opened for edit
--- back to an older revision: it leaves the file as it is but records the older one as the
--- have revision, so that other people's changes since would show as the user's own. There the
--- choice is to revert it first.
---@param ws perforated.Workspace
---@param path string  depot or local path
---@param rev { rev: string, action: string? }
---@param cb fun(ok: boolean)?
function M.sync_to_revision(ws, path, rev, cb)
  cb = cb or function() end
  file_record(ws, path, function(rec)
    if not rec then
      return cb(false)
    end
    local args = { p4.escape(rec.clientFile) .. '#' .. rev.rev }
    local note = require('perforated.history').deleted(rev.action)
        and 'The file is deleted at this revision: your local copy will be removed.'
      or nil
    local work = rec.action and tonumber(rec.workRev)
    if not (work and tonumber(rev.rev) and tonumber(rev.rev) < work) then
      return M.sync(ws, args, cb, note)
    end
    local name = vim.fs.basename(rec.clientFile)
    if rec.action:match('^move/') then
      notify(('%s is being moved: revert that first'):format(name), vim.log.levels.WARN)
      return cb(false)
    end
    local question = ("%s is checked out at #%s: p4 can't take it back to #%s while it's open.\n\n"):format(
      name,
      rec.workRev,
      rev.rev
    ) .. ('Revert it and sync to #%s? Your changes to it are lost.'):format(rev.rev)
    if note then
      question = question .. '\n' .. note
    end
    if not confirm(question, '&Revert and sync\n&Cancel') then
      return cb(false)
    end
    co.revert(ws, { rec.clientFile }, false, function(ok)
      if not ok then
        return cb(false)
      end
      local shown = vim.fn.fnamemodify(rec.clientFile, ':~:.') .. '#' .. rev.rev
      M._run_sync(ws, args, shown, nil, true, cb)
    end)
  end)
end

--- Pick one of a file's revisions, then sync the file to it (`:P4 sync %#`, `g@` on a file).
---@param ws perforated.Workspace
---@param path string  depot or local path
function M.pick_revision(ws, path)
  file_record(ws, path, function(rec)
    if not rec then
      return
    end
    require('perforated.picker.sources').revision(
      ws,
      rec,
      ('Sync %s to'):format(vim.fs.basename(rec.clientFile)),
      function(r)
        M.sync_to_revision(ws, r.depotFile, r)
      end
    )
  end)
end

--- What a sync would do (`p4 sync -n`), as a short summary for the confirmation.
---@param ws perforated.Workspace
---@param args string[]
---@param cb fun(summary: string?)  nil when stopped or failed
function M.preview_sync(ws, args, cb)
  local jobs = require('perforated.jobs')
  local job, run_opts = jobs.start(ws, 'sync preview')
  ws:run(vim.list_extend({ 'sync', '-n' }, args), run_opts, function(res)
    if res.cancelled then
      jobs.finish(job, 'sync preview cancelled', 'warn')
      return cb(nil)
    end
    local counts, order = {}, {}
    for _, r in ipairs(res.records) do
      local a = r.action or 'changed'
      if not counts[a] then
        counts[a] = 0
        order[#order + 1] = a
      end
      counts[a] = counts[a] + 1
    end
    local opened, clobber = 0, 0
    for _, t in ipairs(messages(res)) do
      if t:find('is opened', 1, true) then
        opened = opened + 1
      end
    end
    clobber = #clobbered(messages(res))
    local parts = {}
    for _, a in ipairs(order) do
      parts[#parts + 1] = ('%d %s'):format(counts[a], a)
    end
    if #res.errors > 0 and #parts == 0 and opened == 0 then
      jobs.finish(job, 'preview failed: ' .. res.errors[1], true)
      return cb('Preview failed: ' .. res.errors[1])
    end
    local summary = #parts > 0 and ('Preview: ' .. table.concat(parts, ', '))
      or 'Preview: nothing to do (up to date)'
    if opened > 0 then
      summary = summary .. ('\n%d opened file(s) will not be changed'):format(opened)
    end
    if clobber > 0 then
      summary = summary .. ("\n%d writable file(s) can't be overwritten"):format(clobber)
    end
    jobs.finish(job, (summary:gsub('\n', ' · ')))
    cb(summary)
  end)
end

---@param ws perforated.Workspace
---@param args string[]
---@param after fun(left: { unresolved: table[], problems: table })?  instead of the pop-up
--- (quickfix still set): what is left once the opened files' state is fresh (the integrate's
--- "sync first" goes on to resolve its own files)
function M._run_sync(ws, args, shown, ws_rev, sync_like, cb, after)
  local what = #args == 0 and 'workspace' or shown
  local jobs = require('perforated.jobs')
  local job, run_opts = jobs.start(
    ws,
    #args == 0 and 'sync workspace'
      or (ws_rev and ('sync workspace to ' .. ws_rev))
      or ((sync_like and 'sync ' or 'get latest ') .. what)
  )
  -- A sync of 100k files would keep 100k records until it ends: only each file's path and
  -- action are kept, as the records stream in (after the job's own progress count).
  local paths, actions, count = {}, {}, 0 ---@type string[], string[], integer
  local is_message = require('perforated.core.parse').is_message
  local progress = run_opts.on_record
  run_opts.keep_records = false
  run_opts.on_record = function(rec) -- fast context: plain Lua only
    if progress then
      progress(rec)
    end
    local path = rec.clientFile
    if path and not is_message(rec) then
      count = count + 1
      paths[count], actions[count] = path, rec.action or '?'
    end
  end
  ws:run(vim.list_extend({ 'sync' }, args), run_opts, function(res)
    local texts = messages(res)
    -- p4 still reports a record ("updated") for a file it couldn't clobber: it didn't change.
    -- p4 names a file the same way in its record and its message, so an exact lookup finds it.
    -- Only if one isn't found is every path normalised (most of a second at 100k files).
    local skipped, norm = {}, nil
    for _, path in ipairs(clobbered(texts)) do
      skipped[path] = true
    end
    if next(skipped) then
      local left = vim.deepcopy(skipped)
      for i = 1, count do
        left[paths[i]] = nil
      end
      if next(left) then
        norm = {}
        for path in pairs(skipped) do
          norm[vim.fs.normalize(path)] = true
        end
      end
    end
    local function was_skipped(path)
      return skipped[path] or (norm and norm[vim.fs.normalize(path)])
    end
    local changed_paths, counts = {}, {}
    for i = 1, count do
      local path = paths[i]
      if not was_skipped(path) then
        local action = actions[i]
        changed_paths[#changed_paths + 1] = path
        counts[action] = (counts[action] or 0) + 1
      end
    end
    paths, actions = nil, nil -- free them before the reload and the refreshes
    local attention = clobber_items(texts)
    local to_resolve = file_items(ws, texts, 'must resolve', 'unresolved')
    vim.list_extend(attention, to_resolve)
    -- What didn't go as asked: files p4 wouldn't overwrite, and any other error (expected
    -- ones — "must resolve", "up-to-date" — aside).
    local problems = { clobbered = clobbered(texts), errors = {} }
    for _, e in ipairs(res.errors) do
      if
        not e:match("^[Cc]an't clobber writable file")
        and not e:find('must resolve', 1, true)
        and not e:find('up%-to%-date')
      then
        problems.errors[#problems.errors + 1] = vim.trim(e)
      end
    end
    local parts = {}
    for action, n in pairs(counts) do
      parts[#parts + 1] = ('%d %s'):format(n, action)
    end
    table.sort(parts)
    local failed = #res.errors > 0 and #changed_paths == 0 and #attention == 0
    local summary = #parts > 0 and table.concat(parts, ', ')
      or (texts[1] and texts[1]:find('up%-to%-date') and 'up to date')
      or (failed and res.errors[1])
      or 'nothing to sync'
    if res.cancelled then
      summary = ('sync cancelled after %d file(s)'):format(#changed_paths)
    end
    local notes = {}
    if #problems.clobbered > 0 then
      notes[#notes + 1] = ('%d not updated (writable, not opened)'):format(#problems.clobbered)
    end
    if #to_resolve > 0 then
      notes[#notes + 1] = ('%d to resolve'):format(#to_resolve)
    end
    if #problems.errors > 0 and not failed then
      notes[#notes + 1] = ('%d error(s)'):format(#problems.errors)
    end
    jobs.finish(
      job,
      summary .. (#notes > 0 and (' · ' .. table.concat(notes, ' · ')) or ''),
      failed or (res.cancelled and 'warn')
    )
    M.reload(ws, changed_paths)
    co.changed(ws)
    refresh(ws)
    -- Fresh state of every opened file: the list covers *all* unresolved files, not just the
    -- ones this sync reported. With the interactive timeout, as the client view asks for it:
    -- the view's refresh after this change shares the call.
    local timeout = require('perforated.config').get().runner.timeout
    require('perforated.poll').refresh(ws, { timeout = timeout }, function()
      local left = M.after_sync(ws, texts, attention, problems, after ~= nil)
      cb(not failed and not res.cancelled)
      if after then
        after(left)
      end
    end)
  end)
end

--- After a sync: quickfix of files that need attention (can't clobber, files named by other
--- errors, every unresolved file in the workspace), and — whenever something didn't go as
--- asked, or files need resolving — a centred pop-up saying what, which also offers to
--- resolve now (`sync.resolve_prompt`).
---@param ws perforated.Workspace
---@param texts string[]  the sync's messages
---@param reported table[]  quickfix items from those messages
---@param problems { clobbered: string[], errors: string[] }?
---@param quiet boolean?  no pop-up: return what is left instead
---@return { unresolved: table[], problems: table }?
function M.after_sync(ws, texts, reported, problems, quiet)
  problems = problems or { clobbered = clobbered(texts), errors = {} }
  local qf = require('perforated.ui.qf')
  local items = clobber_items(texts)
  vim.list_extend(items, file_items(ws, problems.errors, nil, 'sync_attention'))
  local unresolved = {}
  if ws.opened then
    for _, r in pairs(ws.opened) do
      if r.unresolved and r.clientFile then
        unresolved[#unresolved + 1] = r
      end
    end
    table.sort(unresolved, function(a, b)
      return a.clientFile < b.clientFile
    end)
    for _, r in ipairs(unresolved) do
      items[#items + 1] = qf.item(
        r.clientFile,
        ('must resolve (#%s, head #%s)'):format(r.haveRev or '?', r.headRev or '?'),
        { depotFile = r.depotFile, change = r.change, action = r.action, kind = 'unresolved' }
      )
    end
  else
    items = reported -- no fresh state: what the sync itself reported
  end
  if #items > 0 then
    qf.set({
      title = ('P4 sync · %d file(s) need attention (R resolves)'):format(#items),
      kind = 'sync_attention',
      items = items,
    })
  end
  if quiet then
    return { unresolved = unresolved, problems = problems }
  end
  local offer = #unresolved > 0 and require('perforated.config').get().sync.resolve_prompt ~= false
  local unexpected = #problems.clobbered > 0 or #problems.errors > 0
  if not offer and not unexpected then
    return
  end
  -- The pop-up: what happened, then the choices.
  local function rel(path)
    if ws.root and path:sub(1, #ws.root + 1) == ws.root .. '/' then
      return path:sub(#ws.root + 2)
    end
    return path
  end
  local function some(list, fmt)
    local out = {}
    for i = 1, math.min(#list, 6) do
      out[#out + 1] = (fmt or '  %s'):format(list[i])
    end
    if #list > 6 then
      out[#out + 1] = ('  … and %d more'):format(#list - 6)
    end
    return out
  end
  local header = {}
  if #problems.clobbered > 0 then
    header[#header + 1] = ("%d file(s) were NOT updated: writable but not opened, so p4 won't overwrite them:"):format(
      #problems.clobbered
    )
    vim.list_extend(header, some(vim.tbl_map(rel, problems.clobbered)))
  end
  if #problems.errors > 0 then
    if #header > 0 then
      header[#header + 1] = ''
    end
    header[#header + 1] = ('p4 reported %d error(s):'):format(#problems.errors)
    vim.list_extend(header, some(problems.errors))
  end
  if #unresolved > 0 then
    if #header > 0 then
      header[#header + 1] = ''
    end
    header[#header + 1] = ('%d file(s) need resolving.'):format(#unresolved)
  end
  if #items > 0 then
    header[#header + 1] = ''
    header[#header + 1] = 'All of them are in the quickfix list.'
  end
  local choices = {}
  if offer then
    choices[#choices + 1] =
      { key = 'r', label = 'Resolve now (auto-merge, then your merge tool)', value = 'resolve' }
    choices[#choices + 1] = { key = 'l', label = 'Later (R in the quickfix list)', value = 'later' }
  else
    choices[#choices + 1] = { key = '<CR>', label = 'OK', value = 'ok', aliases = { 'o' } }
  end
  if #items > 0 then
    choices[#choices + 1] = { key = 'c', label = 'Open the quickfix list', value = 'list' }
  end
  local float = require('perforated.ui.float')
  local choice, replay = float.menu({
    title = unexpected and 'Sync: not everything went through' or 'Sync',
    header = header,
    header_hl = false,
    items = choices,
    relative = 'editor',
    grace = require('perforated.config').get().checkout.prompt_grace,
  })
  if replay ~= '' then
    float.replay(replay)
  end
  if choice and choice.value == 'resolve' then
    require('perforated.resolve').run(
      ws,
      vim.tbl_map(function(r)
        return r.clientFile
      end, unresolved)
    )
  elseif choice and choice.value == 'list' then
    vim.cmd('copen')
  end
end

-- ---------------------------------------------------------------------------------------------
-- Delete / move
-- ---------------------------------------------------------------------------------------------

--- `:P4 delete [file…]`: open files for delete (after a confirmation). p4 removes them from
--- disk; their unmodified buffers are wiped.
---@param ws perforated.Workspace
---@param paths string[]
---@param cb fun(ok: boolean)?
function M.delete(ws, paths, cb)
  cb = cb or function() end
  local what = #paths == 1 and vim.fn.fnamemodify(paths[1], ':~:.') or (#paths .. ' files')
  if
    not confirm(
      ('Open %s for delete? It is removed from your workspace.'):format(what),
      '&Delete\n&Cancel'
    )
  then
    return cb(false)
  end
  local bufs = co.bufs_for(ws, paths)
  local opts = {
    globals = { '-x', '-' },
    stdin = p4.escape_all(paths),
    busy = ('Opening %d file(s) for delete…'):format(#paths),
    delay = 500,
    effect = 'opened for delete',
    single = #paths == 1,
  }
  local title = ('delete %d file(s)'):format(#paths)
  require('perforated.jobs').run(ws, title, { 'delete' }, opts, function(res)
    local deleted = {}
    for _, r in ipairs(res.records) do
      if r.clientFile and r.action == 'delete' then
        deleted[p4.key(ws, r.clientFile)] = true
      end
    end
    local problems = {}
    for _, t in ipairs(messages(res)) do
      if t:find("can't delete", 1, true) or t:find('not on client', 1, true) then
        problems[#problems + 1] = t
      end
    end
    if next(deleted) and not res.stopped then
      notify(('opened %d file(s) for delete'):format(vim.tbl_count(deleted)))
    end
    if #problems > 0 then
      notify(problems[1], vim.log.levels.WARN)
    end
    for _, b in ipairs(bufs) do
      local st = require('perforated.buffer').get(b)
      if st and deleted[st.key] then
        if vim.bo[b].modified then
          require('perforated.buffer').refresh(b)
        else
          pcall(vim.api.nvim_buf_delete, b, { force = true })
        end
      end
    end
    co.changed(ws, { files = paths })
    cb(next(deleted) ~= nil)
  end)
end

--- `:P4 move {new}`: rename the current file in Perforce (opening it for edit first if
--- needed), then rename its buffer and keep editing.
---@param buf integer
---@param new string
---@param cb fun(ok: boolean)?
function M.move(buf, new, cb)
  cb = cb or function() end
  local buffer = require('perforated.buffer')
  local st = buffer.get(buf)
  if not st or not st.rec then
    notify('not a Perforce depot file', vim.log.levels.WARN)
    return cb(false)
  end
  local ws, old = st.ws, st.path
  new = vim.fn.fnamemodify(vim.fn.expand(new), ':p')
  if vim.fn.isdirectory(new) == 1 then
    new = new:gsub('/$', '') .. '/' .. vim.fs.basename(old)
  end
  if vim.uv.fs_stat(new) then
    notify(new .. ' already exists', vim.log.levels.ERROR)
    return cb(false)
  end
  local function move()
    local args = { 'move', p4.escape(old), p4.escape(new) }
    local opts = {
      busy = ('Moving %s…'):format(vim.fs.basename(old)),
      delay = 500,
      effect = 'moved',
      single = true,
    }
    local title = 'move ' .. vim.fs.basename(old)
    require('perforated.jobs').run(ws, title, args, opts, function(res)
      -- A file opened for add comes back as action "add", not "move/add".
      local ok = #res.errors == 0 and #res.records > 0
      if not ok and res.stopped then
        co.changed(ws, { files = { old, new } })
        return cb(false)
      end
      if not ok then
        notify('move failed: ' .. (res.errors[1] or res.warnings[1] or '?'), vim.log.levels.ERROR)
        return cb(false)
      end
      -- p4 moved the file on disk: follow it with the buffer (unsaved edits are kept and
      -- written to the new path).
      buffer.detach(buf)
      local oldbuf_name = vim.api.nvim_buf_get_name(buf)
      vim.api.nvim_buf_set_name(buf, new)
      vim.api.nvim_buf_call(buf, function()
        vim.cmd('silent! write!')
      end)
      local alt = buffer.find(oldbuf_name)
      if alt and alt ~= buf and not vim.api.nvim_buf_is_loaded(alt) then
        pcall(vim.api.nvim_buf_delete, alt, { force = true })
      end
      require('perforated.core.activation').attach(
        buf,
        new,
        require('perforated.gate').lookup(vim.fs.dirname(new))
      )
      notify(('moved to %s'):format(vim.fn.fnamemodify(new, ':~:.')))
      co.changed(ws, { files = { old, new } })
      cb(true)
    end)
  end
  if st.rec.action then
    return move()
  end
  co.edit(ws, { old }, ws.sticky_cl, function(ok)
    if ok then
      move()
    else
      cb(false)
    end
  end)
end

return M
