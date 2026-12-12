--- Changelist description editor.
---
--- Quick mode: a float holding only the description. `:w` / `<C-s>` saves, `q` / `<Esc>`
--- cancels (asking when modified), `gS` switches to the full spec. Only the Description field
--- of the spec is replaced; every other field goes back byte-for-byte, so the file list can't
--- be edited by accident.
---
--- Pending CLs: `change -o N` / `change -i`. Submitted CLs: `change -o -u N` / `change -u -i`
--- (owner update), with an opt-in `-f` retry (`change.allow_force`) after confirmation. The
--- default changelist has no description (callers don't offer editing it).

local p4 = require('perforated.p4')
local cls = require('perforated.changelists')
local config = require('perforated.config')

local M = {}

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

--- Open the description float, or turn an existing float into it (`opts.win`: the `K` popup's
--- edit mode keeps its place and size).
---
--- `on_save(desc, saved)` starts the save; the caller calls `saved(ok)` when p4 answers. The
--- float may be gone by then (left, closed, discarded): the save still counts. A failed save
--- whose float was closed without discarding opens the float again with the text, so it isn't
--- lost; `saved` then returns true. One save at a time: `:w` while one runs is ignored.
---@param opts { title: string, name: string, lines: string[], insert: boolean?, at_end: boolean?, win: integer?, modified: boolean?, on_save: fun(desc: string, saved: fun(ok: boolean): boolean?), on_cancel: fun(how: 'cancel'|'leave')?, on_full: fun()? }
---@return integer buf, integer win
local function open_float(opts)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'acwrite'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  require('perforated.ui.bufname').set(buf, opts.name)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.lines)
  vim.bo[buf].modified = opts.modified == true
  vim.bo[buf].filetype = 'perforated-description'
  vim.bo[buf].textwidth = 0

  local frame = {
    title = ' ' .. opts.title .. ' ',
    title_pos = 'left',
    footer = ' :w / <C-s> save · q cancel' .. (opts.on_full and ' · gS full spec ' or ' '),
    footer_pos = 'right',
  }
  local win = opts.win
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_config(win, frame)
    vim.wo[win][0].cursorline = false
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
  else
    local width = math.min(math.max(72, vim.fn.strdisplaywidth(opts.title) + 6), vim.o.columns - 6)
    local height = math.min(math.max(#opts.lines + 2, 8), math.floor(vim.o.lines * 0.6))
    win = vim.api.nvim_open_win(
      buf,
      true,
      vim.tbl_extend('force', frame, {
        relative = 'editor',
        row = math.floor((vim.o.lines - height) / 2) - 1,
        col = math.floor((vim.o.columns - width) / 2),
        width = width,
        height = height,
        style = 'minimal',
        border = 'rounded',
      })
    )
  end
  vim.wo[win][0].wrap = true
  vim.wo[win][0].winhighlight = 'NormalFloat:PerforatedFloat,FloatBorder:PerforatedFloatBorder'
  require('perforated.ui.stack').register(win)
  -- Soft ruler where Swarm/P4V truncate the summary line.
  vim.wo[win][0].colorcolumn = '73'

  local closed, saving, discarded = false, false, false
  local function close()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  -- Still on screen: `closed` alone misses a window closed from outside (`:q`, <C-w>c).
  local function shown()
    return not closed and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf
  end
  local function set_footer(text)
    if shown() then
      pcall(vim.api.nvim_win_set_config, win, { footer = text, footer_pos = 'right' })
    end
  end
  local function save()
    if saving then
      return
    end
    local desc = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    desc = vim.trim(desc)
    if desc == '' then
      return notify('description is empty', vim.log.levels.WARN)
    end
    saving = true
    set_footer(' saving… ')
    opts.on_save(desc, function(ok)
      saving = false
      if ok then
        -- The float may have closed while p4 worked (bufhidden=wipe: the buffer is gone too).
        if vim.api.nvim_buf_is_valid(buf) then
          vim.bo[buf].modified = false
        end
        close()
        return false
      end
      if shown() then
        set_footer(frame.footer)
        return false
      end
      if discarded then
        return false
      end
      -- Closed while saving, and the save failed: bring the text back.
      open_float(vim.tbl_extend('force', opts, {
        lines = vim.split(desc, '\n', { plain = true }),
        win = false,
        insert = false,
        modified = true,
      }))
      return true
    end)
  end
  local function cancel()
    if vim.bo[buf].modified then
      local c = require('perforated.ui.prompt').confirm(
        'Discard the edited description?',
        '&Discard\n&Keep editing',
        2
      )
      if c ~= 1 then
        return
      end
      discarded = true
    end
    vim.bo[buf].modified = false
    close()
    if opts.on_cancel then
      opts.on_cancel('cancel')
    end
  end
  vim.api.nvim_create_autocmd('BufWriteCmd', { buffer = buf, callback = save })
  vim.keymap.set({ 'n', 'i' }, '<C-s>', function()
    vim.cmd('stopinsert')
    save()
  end, { buffer = buf })
  vim.keymap.set('n', 'q', cancel, { buffer = buf, nowait = true })
  vim.keymap.set('n', '<Esc>', cancel, { buffer = buf, nowait = true })
  if opts.on_full then
    vim.keymap.set('n', 'gS', function()
      vim.bo[buf].modified = false
      discarded = true -- the full spec takes over
      close()
      opts.on_full()
    end, { buffer = buf, nowait = true })
  end
  -- Leaving the float without saving (e.g. <C-w>w) closes it like a cancel.
  vim.api.nvim_create_autocmd('WinLeave', {
    buffer = buf,
    once = true,
    callback = function()
      vim.schedule(function()
        if
          not closed
          and vim.api.nvim_win_is_valid(win)
          and vim.api.nvim_get_current_win() ~= win
        then
          close()
          if opts.on_cancel then
            opts.on_cancel('leave')
          end
        end
      end)
    end,
  })
  -- Highlight the summary line.
  vim.api.nvim_buf_set_extmark(buf, vim.api.nvim_create_namespace('perforated.desc'), 0, 0, {
    line_hl_group = 'PerforatedTitle',
  })
  if opts.at_end then
    -- `A`: after the last character of the text (trailing blank lines skipped).
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    local n = #lines
    while n > 1 and vim.trim(lines[n]) == '' do
      n = n - 1
    end
    vim.api.nvim_win_set_cursor(win, { n, 0 })
  end
  if opts.insert or opts.at_end then
    vim.cmd('startinsert!')
  end
  return buf, win
end

--- A saved description: views showing the changelist show the new one (a submitted one is in
--- the client view's Recent submitted, maybe its Sync CL).
---@param ws perforated.Workspace
---@param change string
---@param desc string
---@param submitted boolean?
local function remember(ws, change, desc, submitted)
  ws.clmemo[change] = vim.tbl_extend('force', ws.clmemo[change] or {}, { desc = desc })
  if ws.sticky_cl == change then
    ws.sticky_desc = desc
  end
  require('perforated.core.events').emit(
    'Changed',
    { ws = ws.key, change = change, changes = {}, submitted = submitted or nil }
  )
end

--- Full spec in an acwrite buffer (jobs, type, files …); `:w` runs `change -i`.
---@param ws perforated.Workspace
---@param change string
---@param opts { submitted: boolean?, on_done: fun(ok: boolean)? }?
function M.full(ws, change, opts)
  opts = opts or {}
  cls.change_spec(ws, change, { submitted = opts.submitted }, function(spec, err)
    if not spec then
      return notify('could not load CL ' .. change .. ': ' .. tostring(err), vim.log.levels.ERROR)
    end
    vim.cmd('botright new')
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].buftype = 'acwrite'
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].swapfile = false
    require('perforated.ui.bufname').set(buf, 'change/' .. change)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(spec, '\n', { plain = true }))
    vim.bo[buf].modified = false
    vim.bo[buf].filetype = 'perforated-spec'
    vim.api.nvim_create_autocmd('BufWriteCmd', {
      buffer = buf,
      callback = function()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
        cls.save_spec(ws, text, { submitted = opts.submitted }, function(ok, msg)
          if ok then
            vim.bo[buf].modified = false
            notify(msg)
            remember(
              ws,
              change,
              cls.spec_get_description(text),
              (text:match('\nStatus:%s*(%S+)') or (opts.submitted and 'submitted')) == 'submitted'
            )
            if opts.on_done then
              opts.on_done(true)
            end
          else
            notify('saving CL ' .. change .. ' failed: ' .. msg, vim.log.levels.ERROR)
          end
        end)
      end,
    })
    vim.keymap.set('n', 'q', '<cmd>close<cr>', { buffer = buf, nowait = true })
  end)
end

--- Edit the description of a pending or submitted changelist.
---@param ws perforated.Workspace
---@param change string
--- `opts.win`: turn this float into the editor instead of opening one. `on_done(saved, how)`
--- runs once: saved = true after a save; nil when dismissed, `how` = 'cancel' (q, <Esc>) or
--- 'leave' (the cursor left the float).
---@param opts { submitted: boolean?, win: integer?, at_end: boolean?, on_done: fun(ok: boolean?, how: string?)? }?
function M.edit(ws, change, opts)
  opts = opts or {}
  local at_end = opts.at_end or M._at_end
  M._at_end = nil
  if change == 'default' then
    return notify(
      'the default changelist has no description: move its files to a new changelist (gm)',
      vim.log.levels.WARN
    )
  end
  cls.change_spec(ws, change, { submitted = opts.submitted }, function(spec, err)
    if not spec then
      return notify('could not load CL ' .. change .. ': ' .. tostring(err), vim.log.levels.ERROR)
    end
    local status = spec:match('\nStatus:%s*(%S+)') or (opts.submitted and 'submitted' or 'pending')
    local user = spec:match('\nUser:%s*(%S+)') or '?'
    local desc = cls.spec_get_description(spec)
    -- on_done fires once: true after a save, nil when the float is dismissed.
    local finished = false
    local function done(saved, how)
      if not finished and opts.on_done then
        finished = true
        opts.on_done(saved, how)
      end
    end
    open_float({
      title = ('CL %s · %s · %s'):format(change, status, user),
      name = 'description/' .. change,
      lines = vim.split(desc, '\n', { plain = true }),
      win = opts.win,
      at_end = at_end,
      on_cancel = function(how)
        done(nil, how)
      end,
      on_full = function()
        M.full(ws, change, opts)
      end,
      on_save = function(new_desc, saved)
        local text = cls.spec_set_description(spec, new_desc)
        local submitted = status == 'submitted'
        cls.save_spec(ws, text, { submitted = submitted }, function(ok, msg)
          if ok then
            saved(true)
            notify(('CL %s description saved'):format(change))
            remember(ws, change, new_desc, submitted)
            done(true)
            return
          end
          if submitted and config.get().change.allow_force then
            local c = require('perforated.ui.prompt').confirm(
              ('Saving failed:\n%s\n\nRetry with -f (admin force)?'):format(msg),
              '&Force\n&Cancel',
              2
            )
            if c == 1 then
              return cls.save_spec(ws, text, { force = true }, function(ok2, msg2)
                if ok2 then
                  saved(true)
                  notify(('CL %s description saved (forced)'):format(change))
                  remember(ws, change, new_desc, submitted)
                  done(true)
                else
                  notify('forced save failed: ' .. msg2, vim.log.levels.ERROR)
                  saved(false)
                end
              end)
            end
          end
          notify(('saving CL %s failed: %s'):format(change, msg), vim.log.levels.ERROR)
          saved(false)
        end)
      end,
    })
  end)
end

--- The description template (`change.template`) as lines, or nil.
---@param ws perforated.Workspace
---@return string[]?
local function template_lines(ws)
  local template = config.get().change.template
  if type(template) == 'function' then
    template = template(ws)
  end
  return template and vim.split(template, '\n', { plain = true }) or nil
end

--- A description for submitting the default changelist: the float, pre-filled from the
--- template. `on_done(desc)` once saved (`:w`), `on_done(nil)` when dismissed.
---@param ws perforated.Workspace
---@param opts { title: string, on_done: fun(desc: string?) }
function M.compose(ws, opts)
  local done = false
  local function finish(desc)
    if not done then
      done = true
      opts.on_done(desc)
    end
  end
  open_float({
    title = opts.title,
    name = 'description/submit',
    lines = template_lines(ws) or { '' },
    insert = true,
    on_save = function(desc, saved)
      saved(true)
      finish(desc)
    end,
    on_cancel = function()
      finish(nil)
    end,
  })
end

--- `A` next to a view's `i` (edit description): the same action, with the cursor after the end
--- of the text, in insert mode. Not in the `.` menu or the footer (the `?` help lists it).
---@param a perforated.Action  the view's edit_description action
---@return perforated.Action
function M.at_end_action(a)
  local b = {}
  for k, v in pairs(a) do
    b[k] = v
  end
  b.id, b.desc, b.keys, b.nomenu = a.id .. '_end', 'Edit description, from its end', { 'A' }, true
  b.old, b.p4v, b.footer, b.footer_when, b.footer_desc = nil, nil, nil, nil, nil
  b.run = function(...)
    M._at_end = true -- read (and cleared) by M.edit, which the action calls
    local ok, err = pcall(a.run, ...)
    M._at_end = nil
    if not ok then
      error(err, 0)
    end
  end
  return b
end

--- Create a new pending changelist from a description entered in the float: empty, or with
--- `opts.files` (depot paths of default-changelist files, moved into it by the same call).
---@param ws perforated.Workspace
---@param opts { on_done: fun(change: string?, desc: string?)?, desc: string?, files: string[]?, title: string? }?  desc: pre-filled (instead of the template)
function M.new(ws, opts)
  opts = opts or {}
  -- on_done runs once: a save in flight when the float is closed still decides the outcome.
  local done, saving, cancelled = false, false, false
  local function finish(cl, desc)
    if not done then
      done = true
      if opts.on_done then
        opts.on_done(cl, desc)
      end
    end
  end
  open_float({
    title = opts.title or 'New changelist',
    name = 'description/new',
    lines = opts.desc and vim.split(vim.trim(opts.desc), '\n', { plain = true }) or template_lines(
      ws
    ) or { '' },
    insert = not opts.desc, -- a copied description: start in normal mode, to read it first
    on_save = function(desc, saved)
      saving = true
      p4.new_change(ws, desc, function(cl, err)
        saving = false
        if not cl then
          notify('could not create changelist: ' .. tostring(err), vim.log.levels.ERROR)
          if saved(false) then
            cancelled = false -- the float is back with the text
          elseif cancelled then
            finish(nil)
          end
          return
        end
        saved(true)
        notify(
          opts.files and ('created CL %s with %d file(s)'):format(cl, #opts.files)
            or ('created CL ' .. cl)
        )
        remember(ws, cl, desc)
        finish(cl, desc)
      end, opts.files)
    end,
    on_cancel = function()
      cancelled = true
      if not saving then
        finish(nil)
      end
    end,
  })
end

return M
