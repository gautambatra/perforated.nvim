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
    qf.set({
      title = ('P4 integrate CL %s preview'):format(change),
      kind = 'integrate_preview',
      items = items,
    })
    local ok = require('perforated.ui.prompt').confirm(
      ('Integrate CL %s (%d file(s)) from %s into %s?'):format(
        change,
        #items,
        target:match('^%-b') and (src .. '/...') or (args[2]:gsub('@=.*$', '')),
        target
      ),
      '&Integrate\n&Cancel',
      2
    ) == 1
    if not ok then
      return cb(false)
    end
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
      require('perforated.resolve').run(ws, targets, function()
        cb(true)
      end)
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
