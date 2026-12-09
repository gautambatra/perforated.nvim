--- Check-out / add prompt and changelist choice (loaded on first use).
---
--- Split from checkout.lua so the activation path doesn't carry the prompt UI.

local p4 = require('perforated.p4')
local config = require('perforated.config')
local dbg = require('perforated.core.debug')
local co = require('perforated.checkout')

local M = {}

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

---@param ws perforated.Workspace
---@return string label for the sticky/default target
local function target_label(ws)
  if ws.sticky_cl and ws.sticky_cl ~= 'default' then
    local desc = ws.sticky_desc and vim.trim(ws.sticky_desc:match('[^\n]*') or '') or ''
    return ('CL %s%s'):format(ws.sticky_cl, desc ~= '' and (' "' .. desc .. '"') or '')
  end
  return 'default changelist'
end

---@param ws perforated.Workspace
---@param cl string?
---@param desc string?
local function set_sticky(ws, cl, desc)
  if config.get().checkout.sticky then
    ws.sticky_cl = cl
    ws.sticky_desc = desc
  end
end

--- Pick a pending changelist (default included), or create a new one (any installed picker).
---@param ws perforated.Workspace
---@param cb fun(cl: string?, desc: string?, created: boolean?)  created: a new changelist made here
---@param opts { title: string?, exclude: table<string, boolean>?, copy_desc: { change: string, desc: string }? }?
---  exclude: changes not to offer; copy_desc: also offer a new changelist with that changelist's
---  description, pre-filled in the editor (integrate)
function M.pick_change(ws, cb, opts)
  opts = opts or {}
  local exclude = opts.exclude or {}
  p4.pending_changes(ws, function(changes, err)
    if not changes then
      notify('could not list changelists: ' .. tostring(err), vim.log.levels.ERROR)
      return cb(nil)
    end
    local items = {}
    for _, c in ipairs(vim.list_extend({ { change = 'default', desc = '' } }, changes)) do
      if not exclude[c.change] then
        items[#items + 1] = c
      end
    end
    items[#items + 1] = { change = 'new', desc = '' }
    if opts.copy_desc then
      items[#items + 1] = { change = 'new_copy', desc = opts.copy_desc.desc }
    end
    require('perforated.picker').pick({
      title = opts.title or 'Changelist',
      items = items,
      format = function(c)
        if c.change == 'default' then
          return 'default'
        elseif c.change == 'new' then
          return '+ new changelist…'
        elseif c.change == 'new_copy' then
          return ("+ new changelist with CL %s's description…"):format(opts.copy_desc.change)
        end
        return ('%-8s %s'):format(c.change, vim.trim((c.desc or ''):match('[^\n]*') or ''))
      end,
      preview_buf = require('perforated.views.change_info').previewer(ws), -- the `K` popup
      on_choice = function(chosen)
        local choice = chosen and chosen[1]
        if not choice then
          return cb(nil)
        end
        local function created(cl, desc)
          cb(cl, desc, cl ~= nil)
        end
        if choice.change == 'new' then
          return M.new_change(ws, created)
        elseif choice.change == 'new_copy' then
          return require('perforated.views.change_editor').new(
            ws,
            { on_done = created, desc = choice.desc }
          )
        end
        cb(choice.change, choice.desc)
      end,
    })
  end, nil, { reuse = true })
end

--- Create a new changelist from a description entered in the editor float.
---@param ws perforated.Workspace
---@param cb fun(cl: string?, desc: string?)
function M.new_change(ws, cb)
  -- Multi-line description editor (float); cancelling calls cb(nil).
  require('perforated.views.change_editor').new(ws, { on_done = cb })
end

--- `:w other.c` to a new file in a workspace: offer to add *that* file (the buffer is still
--- the one it was).
---@param path string
function M.add_other(path)
  local ws = require('perforated.core.activation').for_dir(vim.fs.dirname(path))
  local session = co._session
  if not ws or session.never or co._skipped(ws, path) or not co._allowed(path) then
    return
  end
  local mode = config.get().checkout.add_on_write
  if mode == false or mode == 'never' then
    return
  end
  p4.fstat(ws, { path }, { priority = 1 }, function(r)
    local k = p4.key(ws, path)
    local missing = r.missing[k] or ((r.by_index or {})[1] or {}).missing
    if r.files[k] or missing ~= 'nosuch' then
      return -- in the depot already, or outside the client view
    end
    if mode == 'auto' then
      return co.add(ws, { path }, ws.sticky_cl)
    end
    M.prompt(nil, 'add', { ws = ws, path = path })
  end)
end

-- Prompts open for files that aren't a buffer's own (`:w other.c`), by key.
local prompting_paths = {}

--- Show the check-out/add menu for a buffer and act on the choice. `target` asks about another
--- file instead (`:w other.c` wrote a new file the buffer isn't showing): `buf` is then nil.
---@param buf integer?
---@param verb 'edit'|'add'
---@param target { ws: perforated.Workspace, path: string, rec: table? }?
---@param on_done fun(result: 'added'|'failed'|'declined')?  once the answer is carried out:
---  checked out / added, p4 refused it, or not now / skip / already opened
function M.prompt(buf, verb, target, on_done)
  local function finish(result)
    local d = on_done
    on_done = nil
    if d then
      d(result)
    end
  end
  local st = target or require('perforated.buffer').get(buf)
  if not st then
    return finish('declined')
  end
  local key = p4.key(st.ws, st.path)
  local c = target and {} or co._state(buf)
  if c.prompting or prompting_paths[key] then
    return finish('declined')
  end
  if target then
    buf = nil
  end
  local ws = st.ws
  local op = verb == 'edit' and co.edit or co.add
  local function run(cl, desc)
    if cl then
      set_sticky(ws, cl, desc)
    end
    op(ws, { st.path }, cl or ws.sticky_cl, function(ok)
      finish(ok and 'added' or 'failed')
    end)
  end

  if co._session.auto then
    return run(nil)
  end

  -- While you choose: the base the signs need once the file is checked out.
  if verb == 'edit' and buf then
    require('perforated.checkout_ops').prefetch_base(st)
  end
  -- Refresh the pending list meanwhile: a sticky CL that was submitted/deleted is dropped.
  if ws.sticky_cl and ws.sticky_cl ~= 'default' then
    p4.pending_changes(ws, function(changes)
      if not changes then
        return
      end
      for _, ch in ipairs(changes) do
        if ch.change == ws.sticky_cl then
          ws.sticky_desc = ch.desc
          return
        end
      end
      ws.sticky_cl, ws.sticky_desc = nil, nil
    end, nil, { reuse = true })
  end

  local rec = st.rec or {}
  local name = vim.fn.fnamemodify(st.path, ':~:.')
  local header = {}
  if verb == 'edit' then
    header[1] = ('%s  #%s/#%s'):format(name, rec.haveRev or '?', rec.headRev or '?')
    if require('perforated.status').is_stale(rec) then
      header[#header + 1] = ('%s newer revision in depot (#%s) — sync before submit'):format(
        require('perforated.ui.icons').glyph('stale'),
        rec.headRev
      )
    end
    if rec.otherOpen then
      header[#header + 1] = 'also opened by another user'
    end
  else
    header[1] = name .. '  (not in depot)'
  end
  local action = verb == 'edit' and 'Check out' or 'Add'
  -- Opened since the menu came up (from outside, or by a check-out it raced): an answer then
  -- has nothing left to do, and must not make the file read-only or say it isn't opened.
  local function opened_now()
    local cur = buf and require('perforated.buffer').get(buf)
    return cur ~= nil and (cur.status == 'opened' or cur.status == 'binary')
  end
  local function not_now()
    c.checking = nil
    if opened_now() then
      return
    end
    if verb == 'edit' and buf and vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].readonly = true -- honest: the file is still not checked out
    end
    notify(
      ('%s cancelled: %s is not %s'):format(
        verb == 'edit' and 'check-out' or 'add',
        vim.fn.fnamemodify(st.path, ':t'),
        verb == 'edit' and 'checked out' or 'added'
      ),
      vim.log.levels.WARN
    )
  end
  c.prompting = true
  prompting_paths[key] = true
  local choice, replay = require('perforated.ui.float').menu({
    title = verb == 'edit' and 'Perforce: check out?' or 'Perforce: add?',
    header = header,
    grace = config.get().checkout.prompt_grace,
    items = {
      { key = '<CR>', label = ('%s to %s'):format(action, target_label(ws)), value = 'sticky' },
      { key = 'c', label = 'choose changelist…', value = 'pick' },
      { key = 'n', label = 'new changelist…', value = 'new' },
      { key = 'A', label = 'always use this target (session, no prompt)', value = 'auto' },
      verb == 'add' and { key = 's', label = "don't ask again for this file", value = 'skip' }
        or { key = 's', label = 'skip (this buffer)', value = 'skip' },
      { key = 'S', label = "don't ask for any file (this session)", value = 'never' },
    },
  })
  c.prompting = false
  prompting_paths[key] = nil
  local v = choice and choice.value or 'dismiss' -- <Esc>/q: not now (only `s` skips)
  dbg.info(
    'checkout',
    'buf %s %s prompt: choice=%s replayed=%d key(s) sticky=%s',
    tostring(buf),
    verb,
    v,
    #replay,
    tostring(ws.sticky_cl)
  )
  if opened_now() then
    dbg.info('checkout', 'buf %s: opened while the menu was up; answer ignored', tostring(buf))
    if v == 'auto' or v == 'never' then
      co._session[v] = true
    end
    finish('declined')
    return require('perforated.ui.float').replay(replay)
  end
  if v == 'sticky' then
    run(nil)
  elseif v == 'pick' or v == 'new' then
    -- Cancelling the picker / description input is "not now", not "skip this buffer": the
    -- file stays unopened and read-only, and the prompt comes back (after :e!, or via
    -- <leader>pe / :P4 edit).
    local function done(cl, desc)
      if cl then
        run(cl, desc)
      else
        dbg.info('checkout', 'buf %s %s: target selection cancelled', tostring(buf), verb)
        not_now()
        finish('declined')
      end
    end
    c.checking = true -- until the check-out starts (or the choice is cancelled)
    if v == 'pick' then
      M.pick_change(ws, done)
    else
      M.new_change(ws, done)
    end
  elseif v == 'auto' then
    co._session.auto = true
    run(nil)
  elseif v == 'dismiss' then
    not_now()
    finish('declined')
  else
    c.skip = true
    if verb == 'add' then
      co._session.skip_files[st.path] = true -- for the rest of the session, reopened or not
    end
    if v == 'never' then
      co._session.never = true
    end
    if verb == 'edit' and buf and vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].readonly = true -- honest: the file is still not checked out
    end
    finish('declined')
  end
  require('perforated.ui.float').replay(replay)
end

--- Ask the held add questions in turn, then finish the quit: `quit_cmd` once every file is
--- added or declined; Neovim stays open, saying why, when an add failed.
---@param bufs integer[]
---@param quit_cmd string
local function ask_then_quit(bufs, quit_cmd)
  local failed, i = {}, 0
  local function step()
    i = i + 1
    local b = bufs[i]
    if not b then
      if #failed > 0 then
        return notify(
          ('Neovim stayed open: adding %s failed. :q to quit'):format(table.concat(failed, ', ')),
          vim.log.levels.WARN
        )
      end
      local ok, err = pcall(vim.cmd, quit_cmd)
      if not ok then
        notify(tostring(err):gsub('^Vim%(%a+%):', ''), vim.log.levels.WARN)
      end
      return
    end
    if not vim.api.nvim_buf_is_valid(b) then
      return step()
    end
    local name = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(b), ':t')
    M.prompt(b, 'add', nil, function(result)
      if result == 'failed' then
        failed[#failed + 1] = name
      end
      step()
    end)
  end
  step()
end

--- ExitPre: a write just asked to add a file and Neovim is about to exit (the write was `:x`,
--- `:wq`, `:xa`, …). Hold the quit: Neovim refuses to quit when an ExitPre autocmd closes the
--- window being quit, so that window is replaced by a split of itself. Then ask with the full
--- menu and quit the way the user did: one window (`:x` in the last window) → `:quit`, several
--- (`:xa`, `:wqa`) → `:qa`. (`:x` with other windows open closes one window: no ExitPre.)
---@param asking table<integer, true>  buffers whose add question a write scheduled
function M.hold_quit(asking)
  local bufs = {}
  for b in pairs(asking) do
    if vim.api.nvim_buf_is_valid(b) then
      bufs[#bufs + 1] = b
    end
  end
  if #bufs == 0 then
    return
  end
  table.sort(bufs)
  local wins = 0
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative == '' then
      wins = wins + 1
    end
  end
  local wp = vim.api.nvim_get_current_win()
  if not pcall(vim.cmd, 'split') then
    return -- (no room: the quit goes on; the questions are dropped, not asked mid-exit)
  end
  pcall(vim.api.nvim_win_close, wp, true)
  dbg.info('checkout', 'quit held for %d add question(s)', #bufs)
  vim.schedule(function()
    ask_then_quit(bufs, wins > 1 and 'qa' or 'quit')
  end)
end

return M
