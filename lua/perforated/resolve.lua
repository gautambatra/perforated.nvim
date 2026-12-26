--- Resolve (`R`, `:P4 resolve`), the way `p4 resolve` does it — no merge logic here:
---
---   1. `resolve -am`: p4 accepts every clean merge.
---   2. For each remaining content conflict: base and theirs are printed to temp files named
---      for what they are (`<tmp>/theirs #7/server/main/src/file.cpp`), and the merge tool
---      ($P4MERGE or `merge.tool`) runs asynchronously as `tool base theirs yours merged`
---      (p4's convention); p4merge also gets pane titles (`-nb -nl -nr -nm`: depot paths,
---      revisions, source/target in an integrate).
---   3. Exit 0 with a changed result: accepted as an edited merge, the way p4's own resolve
---      does after its merge tool (`ae`): `resolve -af` ("edit from"), then the result is
---      written over the workspace file (through its buffer when loaded), made writable first
---      — p4 leaves an integrated file read-only. Accepting yours (`-ay`) after writing it
---      would record "ignored", and submit refuses an integrated file changed after that
---      ("tampered with after resolve"). Anything else leaves the file unresolved.
---
--- Files still unresolved at the end (tool cancelled, non-content resolves, no tool) go to
--- quickfix, where `R` on an entry resumes.
---
--- It runs as a job (`:P4 jobs`, `:P4 cancel`): `resolve -am` merges on this machine after
--- fetching each file's revisions, which can take far longer than the usual call timeout on a
--- real server. While p4 works a centred busy pop-up says so (closed while the merge tool
--- runs, so it doesn't cover it); at the end a centred pop-up that waits for a key says what
--- happened: the files merged automatically, with the merge tool, and left unresolved with
--- their reasons (six per section, then how many more).

local M = {}

---@param file string
---@param rev string?
---@return string?
local function spec_of(file, rev)
  if not file or not rev or rev == 'none' or rev == '' then
    return nil
  end
  if rev:match('^[#@]') then
    return file .. rev
  end
  return file .. '#' .. rev
end

--- Current content of the workspace file (its buffer when loaded).
---@param path string
---@return string[]
local function yours(path)
  local b = require('perforated.buffer').find(path)
  if b and vim.api.nvim_buf_is_loaded(b) then
    return vim.api.nvim_buf_get_lines(b, 0, -1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and lines or {}
end

--- Write the merge result to the workspace file (through its buffer when loaded), making it
--- writable first: p4 leaves an integrated file read-only, even once resolved.
---@param path string
---@param lines string[]
---@return string? err
local function write_result(path, lines)
  local perm = vim.fn.getfperm(path)
  if perm ~= '' and perm:sub(2, 2) ~= 'w' then
    vim.fn.setfperm(path, 'rw' .. perm:sub(3))
  end
  local b = require('perforated.buffer').find(path)
  if b and vim.api.nvim_buf_is_loaded(b) then
    vim.bo[b].modifiable = true
    vim.bo[b].readonly = false
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    local ok, err = pcall(vim.api.nvim_buf_call, b, function()
      vim.cmd('write!')
    end)
    return not ok and tostring(err) or nil
  end
  local ok, err = pcall(vim.fn.writefile, lines, path)
  return not ok and tostring(err) or nil
end

--- A revision as p4 writes it after a path: `7` → `#7`; `#7`, `@123` as they are.
---@param rev string
---@return string
local function rev_text(rev)
  return rev:match('^[#@]') and rev or ('#' .. rev)
end

--- Where a depot revision goes for the merge tool: a folder saying what it is, then the depot
--- path (`<dir>/theirs #7/server/main/src/file.cpp`). Tools show paths: the stream, the file
--- and the revision show; the file keeps its name (and extension, for highlighting).
---@param dir string
---@param role string  'base' | 'theirs'
---@param file string?  depot path
---@param rev string?
---@param name string  the file's name, when there is no depot path (no base)
---@return string
function M._merge_path(dir, role, file, rev, name)
  if not file or not rev or rev == '' or rev == 'none' then
    return ('%s/%s (none)/%s'):format(dir, role, name)
  end
  local folder = (role .. ' ' .. rev_text(rev)):gsub('/', '_')
  return ('%s/%s/%s'):format(dir, folder, file:gsub('^//', ''))
end

--- Pane titles for a tool that takes them (p4merge: `-nb -nl -nr -nm`, before the files), as
--- p4 names the sides. In an integrate (theirs is another file) they say which is the source
--- and which the target. `target`: the workspace file's depot path and have revision (fstat),
--- nil when unknown.
---@param tool string
---@param rec table  a `resolve -n -o` record
---@param target { depotFile: string?, haveRev: string? }?
---@return string[]
function M._titles(tool, rec, target)
  local exe = require('perforated.tools').exe(tool)
  if exe ~= 'p4merge' then
    return {}
  end
  local depot = target and target.depotFile
  local integ = depot ~= nil and rec.fromFile ~= nil and rec.fromFile ~= depot
  local base = spec_of(rec.baseFile, rec.baseRev and rev_text(rec.baseRev))
  local theirs = spec_of(rec.fromFile, rec.endFromRev and rev_text(rec.endFromRev))
  local mine = depot
      and (depot .. (target.haveRev and target.haveRev ~= '' and rev_text(target.haveRev) or ''))
    or rec.clientFile
  return {
    '-nb',
    'base: ' .. (base or 'none'),
    '-nl',
    (integ and 'theirs (source): ' or 'theirs: ') .. (theirs or '?'),
    '-nr',
    (integ and 'yours (target): ' or 'yours: ') .. tostring(mine) .. ' (workspace)',
    '-nm',
    'merged → ' .. tostring(depot or rec.clientFile),
  }
end

--- Merge one conflict with the tool.
---@param ws perforated.Workspace
---@param rec table  a `resolve -n -o` record
---@param tool string
---@param cb fun(ok: boolean, reason: string?)
local function merge_one(ws, rec, tool, cb)
  local path = rec.clientFile
  local base_spec = spec_of(rec.baseFile, rec.baseRev)
  local theirs_spec = spec_of(rec.fromFile, rec.endFromRev)
  if not theirs_spec then
    return cb(false, 'no "theirs" revision')
  end
  local p4 = require('perforated.p4')
  local got, base, theirs, err, target = 0, nil, nil, nil, nil
  local function fetched()
    got = got + 1
    if got < 3 then
      return
    end
    if not base or not theirs then
      return cb(false, 'could not fetch revisions: ' .. tostring(err))
    end
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    local name = vim.fs.basename(path)
    local f = {
      base = M._merge_path(dir, 'base', rec.baseFile, rec.baseRev, name),
      theirs = M._merge_path(dir, 'theirs', rec.fromFile, rec.endFromRev, name),
      merged = dir .. '/merged/' .. name,
    }
    for _, file in pairs(f) do
      vim.fn.mkdir(vim.fs.dirname(file), 'p')
    end
    local mine = yours(path)
    vim.fn.writefile(base, f.base)
    vim.fn.writefile(theirs, f.theirs)
    vim.fn.writefile(mine, f.merged)
    local before = table.concat(mine, '\n')
    require('perforated.core.debug').log('info', 'resolve', 'merge tool for %s: %s', path, tool)
    local tools = require('perforated.tools')
    local argv = vim.list_extend(M._titles(tool, rec, target), { f.base, f.theirs, path, f.merged })
    tools.run(ws, tool, argv, function(code, terr)
      local result = vim.fn.readfile(f.merged)
      vim.fn.delete(dir, 'rf')
      if code ~= 0 then
        -- Say why when the tool said (e.g. "could not connect to display").
        local reason = code == -1 and terr
          or ('merge tool exited with %d'):format(code) .. (terr and (': ' .. terr) or '')
        return cb(false, reason)
      end
      if table.concat(result, '\n') == before then
        return cb(false, 'merge result unchanged (merge cancelled?)')
      end
      local args = { 'resolve', '-af', p4.escape(path) }
      local opts = {
        busy = ('Saving the merge of %s…'):format(name),
        delay = 500,
        effect = 'resolved',
        single = true,
      }
      require('perforated.jobs').run(ws, 'resolve ' .. name, args, opts, function(res)
        if res.stopped then
          return cb(false, 'merge not saved: resolve cancelled')
        end
        if #res.errors > 0 then
          return cb(false, res.errors[1])
        end
        local werr = write_result(path, result)
        if werr then
          -- resolved, but holding p4's merge with conflict markers
          return cb(false, 'could not write the merge result: ' .. werr)
        end
        cb(true)
      end)
    end)
  end
  if base_spec then
    p4.print(ws, base_spec, {}, function(l, e)
      base, err = l, err or e
      fetched()
    end)
  else
    base = {}
    fetched()
  end
  p4.print(ws, theirs_spec, {}, function(l, e)
    theirs, err = l, err or e
    fetched()
  end)
  -- The workspace file's depot path and revision, for the tool's titles (none: its path).
  ws:run({ 'fstat', '-T', 'depotFile,haveRev', p4.escape(path) }, {}, function(res)
    target = res.records and res.records[1] or nil
    fetched()
  end)
end

--- The result, centred, waiting for a key (vim.notify with `toast.backend = 'notify'`).
---@param lines string[]
---@param has_list boolean  files left in quickfix: offer to open it
---@param level integer
local function report(lines, has_list, level)
  if require('perforated.config').get().toast.backend == 'notify' then
    return vim.notify('[perforated] ' .. table.concat(lines, '\n'), level)
  end
  local items = { { key = '<CR>', label = 'OK', value = 'ok', aliases = { 'o' } } }
  if has_list then
    items[#items + 1] = { key = 'c', label = 'Open the quickfix list', value = 'list' }
  end
  local choice = require('perforated.ui.float').menu({
    title = 'Resolve',
    header = lines,
    header_hl = false,
    items = items,
    relative = 'editor',
  })
  if choice and choice.value == 'list' then
    vim.cmd('copen')
  end
end
M._report = report

--- Resolve files (nil = every file that needs it).
---@param ws perforated.Workspace
---@param paths string[]?
---@param cb fun(resolved: integer, left: integer, unknown: boolean?)?  `unknown`: cancelled or
---  failed, so what's left can't be said
function M.run(ws, paths, cb)
  cb = cb or function() end
  local opts = paths
      and { globals = { '-x', '-' }, stdin = require('perforated.p4').escape_all(paths) }
    or {}
  local co = require('perforated.checkout')
  local jobs = require('perforated.jobs')
  local what = paths and #paths == 1 and vim.fn.fnamemodify(paths[1], ':t')
    or paths and ('%d files'):format(#paths)
    or 'workspace'
  local job, run_opts =
    jobs.start(ws, 'resolve ' .. what, { quiet = true, total = paths and #paths })
  local toast = require('perforated.ui.toast')
  local unbusy = toast.busy(
    paths and ('Resolving %s…'):format(#paths == 1 and what or (#paths .. ' file(s)'))
      or 'Resolving every file that needs it…',
    {
      cancel = function()
        jobs.cancel(job)
      end,
    }
  )
  local function rel(path)
    if ws.root and path:sub(1, #ws.root + 1) == ws.root .. '/' then
      return path:sub(#ws.root + 2)
    end
    return path
  end
  ws:run({ 'resolve', '-am' }, vim.tbl_extend('force', opts, run_opts), function(res)
    if res.cancelled then
      unbusy()
      local msg = 'resolve cancelled: some files may already be resolved'
      jobs.finish(job, msg, 'warn')
      toast.notify('[perforated] ' .. msg, vim.log.levels.WARN)
      co.changed(ws, paths and { files = paths } or nil)
      return cb(0, 0, true)
    end
    if not res.ok and #res.records == 0 and #res.errors > 0 then
      unbusy()
      jobs.finish(job, 'resolve failed: ' .. res.errors[1], true)
      report({ 'Resolve failed:', '  ' .. vim.trim(res.errors[1]) }, false, vim.log.levels.ERROR)
      return cb(0, 0, true)
    end
    local attempted = {}
    for _, r in ipairs(res.records) do
      if r.clientFile then
        attempted[r.clientFile] = true
      end
    end
    ws:run(
      { 'resolve', '-n', '-o' },
      vim.tbl_extend('force', opts, { timeout = 0 }),
      function(pending)
        if not pending.ok or pending.stopped then
          -- Without the list, nothing can be said about which files -am resolved.
          unbusy()
          local why = pending.errors[1] or vim.trim(pending.stderr or '')
          jobs.finish(job, "resolve: checking what's left failed: " .. why, true)
          co.changed(ws, paths and { files = paths } or nil)
          require('perforated.ops').reload(ws, vim.tbl_keys(attempted))
          for _, b in ipairs(co.bufs_for(ws, vim.tbl_keys(attempted))) do
            require('perforated.buffer').refresh(b)
          end
          report({
            "resolve -am ran, but checking what's left failed:",
            '  ' .. why,
            ':P4 status shows the files still unresolved.',
          }, false, vim.log.levels.ERROR)
          return cb(0, 0, true)
        end
        local conflicts = {}
        for _, r in ipairs(pending.records) do
          if r.clientFile then
            conflicts[#conflicts + 1] = r
          end
        end
        local conflicted = {}
        for _, r in ipairs(conflicts) do
          conflicted[r.clientFile] = true
        end
        local auto_paths = {} ---@type string[]
        for path in pairs(attempted) do
          if not conflicted[path] then
            auto_paths[#auto_paths + 1] = path
          end
        end
        local auto = #auto_paths
        local left = {} ---@type { path: string, reason: string, rec: table }[]
        local merged_paths = {} ---@type string[]
        local merged = 0
        local cancelled = false
        local function finish()
          unbusy()
          local parts = {}
          if auto + merged > 0 then
            parts[#parts + 1] = ('resolved %d file(s)%s'):format(
              auto + merged,
              merged > 0 and (' (%d with the merge tool)'):format(merged) or ''
            )
          end
          if #left > 0 then
            parts[#parts + 1] = ('%d file(s) left unresolved (quickfix): %s'):format(
              #left,
              left[1].reason
            )
          end
          jobs.finish(
            job,
            #parts > 0 and table.concat(parts, '; ') or 'nothing to resolve',
            #left > 0 and 'warn' or nil
          )
          -- The result, centred: never silent (the quickfix list is easy to miss).
          -- Each section lists its files, at most six, sorted, relative to the workspace root.
          local lines = {}
          local function list(entries)
            for k = 1, math.min(#entries, 6) do
              lines[#lines + 1] = '  ' .. entries[k]
            end
            if #entries > 6 then
              lines[#lines + 1] = ('  … and %d more'):format(#entries - 6)
            end
          end
          local function sorted_rel(ps)
            local out = {}
            for _, p in ipairs(ps) do
              out[#out + 1] = rel(p)
            end
            table.sort(out)
            return out
          end
          if auto > 0 then
            lines[#lines + 1] = ('%d file(s) merged automatically:'):format(auto)
            list(sorted_rel(auto_paths))
          end
          if merged > 0 then
            lines[#lines + 1] = ('%d file(s) merged with your merge tool:'):format(merged)
            list(sorted_rel(merged_paths))
          end
          if cancelled then
            lines[#lines + 1] = 'Resolve cancelled.'
          end
          if #left > 0 then
            lines[#lines + 1] = ('%d file(s) left unresolved:'):format(#left)
            local entries = {}
            for _, l in ipairs(left) do
              entries[#entries + 1] = ('%s  (%s)'):format(rel(l.path), l.reason)
            end
            table.sort(entries)
            list(entries)
            lines[#lines + 1] = ''
            lines[#lines + 1] = 'They are in the quickfix list: R there resumes.'
          end
          if #lines == 0 then
            lines[1] = 'Nothing to resolve.'
          end
          if #left > 0 then
            local qf = require('perforated.ui.qf')
            local items = {}
            for _, l in ipairs(left) do
              items[#items + 1] = qf.item(l.path, 'unresolved: ' .. l.reason, {
                depotFile = l.rec.fromFile,
                kind = 'unresolved',
              })
            end
            qf.set({
              title = ('P4 resolve · %d file(s) left unresolved (R resumes)'):format(#left),
              kind = 'unresolved',
              items = items,
            })
          end
          co.changed(ws, paths and { files = paths } or nil)
          -- p4 wrote merged content into the files: reload their (unmodified) buffers.
          require('perforated.ops').reload(ws, vim.tbl_keys(attempted))
          for _, b in ipairs(co.bufs_for(ws, vim.tbl_keys(attempted))) do
            require('perforated.buffer').refresh(b)
          end
          report(lines, #left > 0, #left > 0 and vim.log.levels.WARN or vim.log.levels.INFO)
          cb(auto + merged, #left)
        end
        if #conflicts == 0 then
          return finish()
        end
        unbusy() -- the merge tool needs the screen
        require('perforated.tools').merge_tool(ws, function(tool)
          local i = 0
          local function step()
            i = i + 1
            local rec = conflicts[i]
            if not rec then
              return finish()
            end
            -- `:P4 cancel` stops the loop between files (a tool already open isn't killed:
            -- the user may be mid-merge); the rest stay unresolved, for `R` to resume.
            if job.cancel_requested then
              cancelled = true
              for k = i, #conflicts do
                left[#left + 1] = {
                  path = conflicts[k].clientFile,
                  reason = 'resolve cancelled',
                  rec = conflicts[k],
                }
              end
              return finish()
            end
            if rec.resolveType ~= 'content' then
              left[#left + 1] = {
                path = rec.clientFile,
                reason = (rec.resolveType or '?') .. ' resolve: use p4 resolve',
                rec = rec,
              }
              return step()
            end
            if not tool then
              left[#left + 1] = {
                path = rec.clientFile,
                reason = 'conflict; no merge tool (set P4MERGE or merge.tool)',
                rec = rec,
              }
              return step()
            end
            merge_one(ws, rec, tool, function(ok, reason)
              if ok then
                merged = merged + 1
                merged_paths[#merged_paths + 1] = rec.clientFile
              else
                left[#left + 1] = { path = rec.clientFile, reason = reason or '?', rec = rec }
              end
              step()
            end)
          end
          step()
        end)
      end
    )
  end)
end

return M
