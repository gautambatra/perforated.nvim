--- Time-lapse view (`:P4 timelapse`, `t`, `<C-S-t>`): a read-only buffer that steps through a
--- file's revisions instantly (see timelapse.lua: every revision is rebuilt in memory from one
--- `annotate -a`). A panel below shows the revision's details (file#rev, changelist, date,
--- type, user, size, action, full description); lines added at N are highlighted and deleted lines are shown where they were (virtual lines). The cursor
--- stays on the same line of the file as you step.

local engine = require('perforated.timelapse')
local keys = require('perforated.ui.keys')

local M = {}

local ns = vim.api.nvim_create_namespace('perforated.timelapse')

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

local first_line = require('perforated.views.base').first_line

local info_ns = vim.api.nvim_create_namespace('perforated.timelapse.info')

local function size_text(n)
  n = tonumber(n)
  if not n then
    return '?'
  elseif n >= 1048576 then
    return ('%.1f MB'):format(n / 1048576)
  elseif n >= 1024 then
    return ('%.1f KB'):format(n / 1024)
  end
  return n .. ' bytes'
end

--- Lines of the info panel for the selected revision (● ) — and ◆ in diff / range mode.
---@param view table
---@param width integer
---@return string[] lines, integer[] label_rows  rows whose "Key:" parts get highlighted
---@param stacked boolean?  one field per line (the right-hand panel) instead of two columns
function M.info_lines(view, width, stacked)
  local tl, n = view.tl, view.n
  local r = tl.revs[n] or {}
  local t = tonumber(r.time)
  local f = {
    revision = ('Revision: %s#%d'):format(tl.depotFile, n),
    change = 'Changelist: ' .. (r.change or '?'),
    date = 'Date submitted: ' .. (t and os.date('%Y-%m-%d %H:%M:%S', t) or '?'),
    type = 'Perforce Type: ' .. (r.type or '?'),
    user = 'Submitted by: ' .. (r.user or '?'),
    size = 'File size: ' .. size_text(r.fileSize),
    action = 'Action: ' .. (r.action or '?'),
  }
  local lines = { 'Slider Revision:', '' }
  if stacked then
    for _, k in ipairs({ 'revision', 'change', 'date', 'type', 'user', 'size', 'action' }) do
      lines[#lines + 1] = f[k]
    end
  else
    local col = math.max(40, math.floor(width / 2))
    local function two(l, rt)
      return l .. (' '):rep(math.max(2, col - vim.fn.strdisplaywidth(l))) .. rt
    end
    vim.list_extend(lines, {
      two(f.revision, f.change),
      two(f.date, f.type),
      two(f.user, f.size),
      f.action,
    })
  end
  if view.mode ~= 'single' and view.a then
    local ra = tl.revs[view.a] or {}
    lines[#lines + 1] = ('Comparing: ◆ #%d (CL %s) → ● #%d (CL %s)  [%s]'):format(
      view.a,
      ra.change or '?',
      n,
      r.change or '?',
      view.mode == 'diff' and 'incremental diff' or 'range: changes since ◆'
    )
  end
  lines[#lines + 1] = 'Description:'
  for _, l in ipairs(vim.split(vim.trim(r.desc or ''), '\n', { plain = true })) do
    lines[#lines + 1] = '  ' .. l
  end
  return lines
end

--- Fill the info panel (if shown).
function M.render_info(view)
  if not (view.iwin and vim.api.nvim_win_is_valid(view.iwin)) then
    return
  end
  local lines = M.info_lines(view, vim.api.nvim_win_get_width(view.iwin), view.ipos == 'right')
  local buf = view.ibuf
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, info_ns, 0, -1)
  vim.api.nvim_buf_set_extmark(
    buf,
    info_ns,
    0,
    0,
    { end_col = #lines[1], hl_group = 'PerforatedTitle' }
  )
  for row, l in ipairs(lines) do
    if row > 1 and not l:match('^  ') then
      -- every "Key:" on the line
      local start = 1
      while true do
        local s, e = l:find('[%a ]+:', start)
        if not s then
          break
        end
        if s == 1 or l:sub(s - 2, s - 1) == '  ' then
          local ks = l:find('%S', s)
          vim.api.nvim_buf_set_extmark(buf, info_ns, row - 1, ks - 1, {
            end_col = e,
            hl_group = 'PerforatedHeader',
          })
        end
        start = e + 1
      end
    end
  end
end

--- Show / hide the info panel below the file.
function M.toggle_info(view, on)
  local shown = view.iwin and vim.api.nvim_win_is_valid(view.iwin)
  if on == nil then
    on = not shown
  end
  if not on then
    if shown then
      pcall(vim.api.nvim_win_close, view.iwin, true)
    end
    view.iwin = nil
    return
  end
  if shown then
    return M.render_info(view)
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  pcall(vim.api.nvim_buf_set_name, buf, 'perforated://timelapse-info/' .. view.tl.depotFile)
  local cfg = require('perforated.config').get().timelapse
  local right = cfg.info_position ~= 'bottom'
  local win = right
      and vim.api.nvim_open_win(
        buf,
        false,
        { split = 'right', win = view.win, width = cfg.info_width or 50 }
      )
    or vim.api.nvim_open_win(
      buf,
      false,
      { split = 'below', win = view.win, height = cfg.info_height or 12 }
    )
  view.ipos = right and 'right' or 'bottom'
  local wo = vim.wo[win][0] -- window-local (:setlocal), never the global default
  wo.number, wo.relativenumber, wo.signcolumn, wo.foldcolumn = false, false, 'no', '0'
  wo.wrap, wo.linebreak, wo.cursorline, wo.list = true, true, false, false
  if right then
    wo.winfixwidth = true -- a vertical split always gets the separator
  else
    wo.winfixheight = true
    -- A rule doubles as the separator from the file above (a statusline may not draw one).
    wo.winbar = '%#PerforatedSliderTrack#' .. ('─'):rep(500)
  end
  view.iwin, view.ibuf = win, buf
  vim.keymap.set('n', 'q', function()
    vim.api.nvim_set_current_win(view.win)
    if #vim.api.nvim_list_tabpages() > 1 then
      vim.cmd('tabclose')
    end
  end, { buffer = buf, nowait = true })
  vim.api.nvim_set_current_win(view.win)
  M.render_info(view)
end

--- Show revision n, keeping the cursor on the same line of the file.
---@param view table
---@param n integer
local function is_deleted(tl, n)
  local r = tl.revs[n]
  return r and require('perforated.history').deleted(r.action)
end

function M.show(view, n)
  local t0 = vim.uv.hrtime()
  local tl = view.tl
  local buf = view.buf
  local lnum = 1
  vim.bo[buf].modifiable = true
  if view.n and not is_deleted(tl, view.n) and not is_deleted(tl, n) then
    -- Edit only the lines that differ between the two revisions.
    local cur = vim.api.nvim_win_is_valid(view.win) and vim.api.nvim_win_get_cursor(view.win)[1]
      or 1
    local edits, added, removed
    edits, lnum, added, removed = engine.transition(tl, view.n, n, cur)
    view.changes = { n = n, added = added, removed = removed }
    for _, e in ipairs(edits) do
      vim.api.nvim_buf_set_lines(buf, e.start, e.start + e.del, false, e.ins)
    end
  else
    local lines = engine.revision(tl, n)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, #lines > 0 and lines or { '' })
    lnum = view.n and 1 or (view.start_line or 1)
  end
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  view.n = n
  M.decorate(view)
  if vim.api.nvim_win_is_valid(view.win) then
    local count = vim.api.nvim_buf_line_count(buf)
    pcall(vim.api.nvim_win_set_cursor, view.win, { math.max(1, math.min(lnum, count)), 0 })
  end
  if view.mode == 'diff' then
    M.update_diff(view)
  end
  if view.slider then
    view.slider:render()
  end
  M.render_info(view)
  require('perforated.core.debug').timing('time-lapse: step', (vim.uv.hrtime() - t0) / 1e6)
  if view.footer then
    view.footer:set(keys.footer(view.actions, view.tree:node_at()))
  end
end

--- Highlights: added lines, deleted lines (virtual lines), the optional age gutter.
function M.decorate(view)
  local tl, n, buf = view.tl, view.n, view.buf
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  if view.mode == 'diff' then
    return -- the diff highlighting says it all
  end
  if view.mode == 'range' then
    return M.decorate_range(view)
  end
  local ch = view.changes
  local added, removed
  if ch and ch.n == n then
    added, removed = ch.added, ch.removed
  else
    added, removed = engine.changes(tl, n)
  end
  if n ~= tl.first then
    for _, l in ipairs(added) do
      vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, { line_hl_group = 'PerforatedTimelapseAdd' })
    end
  end
  local count = vim.api.nvim_buf_line_count(buf)
  for l, texts in pairs(removed) do
    local virt = {}
    for _, t in ipairs(texts) do
      virt[#virt + 1] = { { t, 'PerforatedTimelapseDelete' } }
    end
    if l == 0 then
      vim.api.nvim_buf_set_extmark(buf, ns, count - 1, 0, { virt_lines = virt })
    else
      vim.api.nvim_buf_set_extmark(
        buf,
        ns,
        l - 1,
        0,
        { virt_lines = virt, virt_lines_above = true }
      )
    end
  end
  if view.age then
    local _, idx = engine.revision(tl, n)
    local span = math.max(1, tl.last - tl.first)
    for l, i in ipairs(idx) do
      local lo = tl.lo[i]
      local step = 1 + math.floor((lo - tl.first) * 9 / span)
      vim.api.nvim_buf_set_extmark(buf, ns, l - 1, 0, {
        virt_text = { { ('%4s '):format('#' .. lo), 'PerforatedAge' .. step } },
        virt_text_pos = 'inline',
      })
    end
  end
end

--- Range mode: revision ● with everything changed since ◆ — added lines coloured by the
--- revision that added them (with `#rev` at the end), deleted lines shown where they were.
function M.decorate_range(view)
  local tl, a, b, buf = view.tl, view.a, view.n, view.buf
  require('perforated.views.annotate').define_age_groups()
  local added, removed = engine.range(tl, a, b)
  local span = math.max(1, b - a - 1)
  local function step(rev)
    return 'PerforatedAge' .. (1 + math.floor((rev - a - 1) * 9 / span))
  end
  for _, ad in ipairs(added) do
    vim.api.nvim_buf_set_extmark(buf, ns, ad[1] - 1, 0, {
      line_hl_group = 'PerforatedTimelapseAdd',
      virt_text = { { ' #' .. ad[2], step(ad[2]) } },
      virt_text_pos = 'eol',
    })
  end
  local count = vim.api.nvim_buf_line_count(buf)
  for l, items in pairs(removed) do
    local virt = {}
    for _, it in ipairs(items) do
      virt[#virt + 1] = {
        { it.text, 'PerforatedTimelapseDelete' },
        { '  −#' .. it.rev, step(math.min(it.rev, b)) },
      }
    end
    if l == 0 then
      vim.api.nvim_buf_set_extmark(buf, ns, count - 1, 0, { virt_lines = virt })
    else
      vim.api.nvim_buf_set_extmark(
        buf,
        ns,
        l - 1,
        0,
        { virt_lines = virt, virt_lines_above = true }
      )
    end
  end
end

--- Incremental diff mode: revision ◆ in a window on the left, diffed against ● (the main view).
function M.update_diff(view)
  local tl = view.tl
  if not (view.dwin and vim.api.nvim_win_is_valid(view.dwin)) then
    local dbuf = vim.api.nvim_create_buf(false, true)
    vim.bo[dbuf].bufhidden = 'wipe'
    pcall(vim.api.nvim_buf_set_name, dbuf, 'perforated://timelapse-base/' .. tl.depotFile)
    vim.bo[dbuf].filetype = vim.bo[view.buf].filetype
    view.dwin = vim.api.nvim_open_win(dbuf, false, { split = 'left', win = view.win })
    view.dbuf, view.da = dbuf, nil
    require('perforated.diff.view').diffthis({ view.dwin, view.win })
    vim.api.nvim_set_current_win(view.win)
  end
  if view.da ~= view.a then
    local lines = engine.revision(tl, view.a)
    vim.bo[view.dbuf].modifiable = true
    vim.api.nvim_buf_set_lines(view.dbuf, 0, -1, false, #lines > 0 and lines or { '' })
    vim.bo[view.dbuf].modifiable = false
    view.da = view.a
  end
  local r = tl.revs[view.a] or {}
  local t = tonumber(r.time)
  require('perforated.diff.count').attach(
    view.dwin,
    (' ◆ #%d · CL %s · %s · %s'):format(
      view.a,
      r.change or '?',
      r.user or '?',
      t and os.date('%Y-%m-%d', t) or ''
    )
  )
  pcall(vim.api.nvim_win_call, view.win, function()
    vim.cmd('diffupdate')
  end)
end

local function leave_diff(view)
  if view.dwin and vim.api.nvim_win_is_valid(view.dwin) then
    pcall(vim.api.nvim_win_close, view.dwin, true)
  end
  view.dwin, view.dbuf, view.da = nil, nil, nil
  if vim.api.nvim_win_is_valid(view.win) then
    pcall(vim.api.nvim_win_call, view.win, function()
      vim.cmd('diffoff')
    end)
  end
end

--- Switch mode: 'single' | 'diff' (incremental diff ◆ vs ●) | 'range' (changes since ◆).
function M.set_mode(view, mode)
  if view.mode == 'diff' and mode ~= 'diff' then
    leave_diff(view)
  end
  view.mode = mode
  if mode ~= 'single' and not (view.a and view.a < view.n and engine.loaded(view.tl, view.a)) then
    local a = engine.step(view.tl, view.n, -1)
    view.a = a and engine.loaded(view.tl, a) and a or view.n
  end
  if mode == 'diff' then
    M.update_diff(view)
  end
  M.decorate(view)
  if view.slider then
    view.slider:render()
  end
  M.render_info(view)
end

--- Older revisions arrive after the view opens (`timelapse.window`): say so instead of moving.
---@return boolean
local function loaded(view, n)
  if engine.loaded(view.tl, n) then
    return true
  end
  notify(('older revisions (before #%d) are still loading…'):format(view.tl.from))
  return false
end

local function go(view, n)
  if n and view.tl.revs[n] and loaded(view, n) then
    if view.mode ~= 'single' and view.a and n <= view.a then
      view.a = engine.step(view.tl, n, -1) or n -- keep ◆ before ●
    end
    M.show(view, n)
  end
end

--- Move ◆ (diff / range mode), keeping it before ●.
local function go_a(view, n)
  if not n or not view.tl.revs[n] or n >= view.n or not loaded(view, n) then
    return
  end
  view.a = n
  if view.mode == 'diff' then
    M.update_diff(view)
  end
  M.decorate(view)
  if view.slider then
    view.slider:render()
  end
  M.render_info(view)
end

local function spec_of(view, n)
  return view.tl.depotFile .. '#' .. n
end

local function actions(view)
  local ws = view.ws
  local function rev()
    return view.tl.revs[view.n] or {}
  end
  return {
    require('perforated.lookup').action(ws),
    {
      id = 'prev',
      desc = 'Previous revision',
      keys = { '[r', 'h' },
      footer = 1,
      run = function()
        go(view, engine.step(view.tl, view.n, -1))
      end,
    },
    {
      id = 'next',
      desc = 'Next revision',
      keys = { ']r', 'l' },
      footer = 2,
      run = function()
        go(view, engine.step(view.tl, view.n, 1))
      end,
    },
    {
      id = 'first',
      desc = 'First revision',
      keys = { '[R' },
      run = function()
        go(view, view.tl.first)
      end,
    },
    {
      id = 'last',
      desc = 'Last revision',
      keys = { ']R' },
      run = function()
        go(view, view.tl.head)
      end,
    },
    {
      id = 'mode',
      desc = 'Mode: single / incremental diff / range',
      keys = { 'm' },
      footer = 3,
      run = function()
        local nxt = { single = 'diff', diff = 'range', range = 'single' }
        M.set_mode(view, nxt[view.mode or 'single'])
      end,
    },
    {
      id = 'a_prev',
      desc = 'Move ◆ back (diff / range mode)',
      keys = { '[a' },
      run = function()
        if view.mode ~= 'single' then
          go_a(view, engine.step(view.tl, view.a, -1))
        end
      end,
    },
    {
      id = 'a_next',
      desc = 'Move ◆ forward (diff / range mode)',
      keys = { ']a' },
      run = function()
        if view.mode ~= 'single' then
          go_a(view, engine.step(view.tl, view.a, 1))
        end
      end,
    },
    {
      id = 'slider',
      desc = 'Show / hide the slider',
      keys = { 's' },
      run = function()
        if view.slider and vim.api.nvim_win_is_valid(view.slider.win) then
          view.slider:close()
          view.slider = nil
        else
          view.slider = require('perforated.views.slider').attach(view, function(n)
            go(view, n)
          end)
        end
      end,
    },
    {
      id = 'scale',
      desc = 'Slider labels: changelists / revisions',
      keys = { 'S' },
      run = function()
        view.scale = view.scale == 'rev' and 'change' or 'rev'
        if view.slider then
          view.slider:render()
        end
      end,
    },
    {
      id = 'info',
      desc = 'Show / hide the revision details',
      keys = { 'i' },
      run = function()
        M.toggle_info(view)
      end,
    },
    {
      id = 'goto',
      desc = 'Go to revision (#N) or changelist (@CL)',
      keys = { 'r' },
      footer = 3,
      run = function()
        require('perforated.ui.prompt').input(
          { prompt = 'Revision (#N, or @CL): ' },
          function(input)
            if not input or vim.trim(input) == '' then
              return
            end
            input = vim.trim(input)
            local cl = input:match('^@(%d+)$')
            if cl then
              -- the revision in effect at that changelist
              local best
              for n, r in pairs(view.tl.revs) do
                if tonumber(r.change) <= tonumber(cl) and (not best or n > best) then
                  best = n
                end
              end
              return go(view, best)
            end
            go(view, tonumber(input:match('^#?(%d+)$')))
          end
        )
      end,
    },
    {
      id = 'pick',
      desc = 'Pick a revision by description',
      keys = { 'T' },
      footer = 4,
      run = function()
        local items = {}
        for n = view.tl.head, view.tl.first, -1 do
          if view.tl.revs[n] then
            items[#items + 1] = view.tl.revs[n]
          end
        end
        require('perforated.picker').pick({
          title = 'Time-lapse · ' .. view.tl.depotFile,
          items = items,
          format = function(r)
            local t = tonumber(r.time)
            return ('#%-4s CL %-8s %s %-12s %s'):format(
              r.rev,
              r.change,
              t and os.date('%Y-%m-%d', t) or '',
              r.user or '',
              first_line(r.desc)
            )
          end,
          on_choice = function(chosen)
            if chosen then
              go(view, tonumber(chosen[1].rev))
            end
          end,
        })
      end,
    },
    {
      id = 'diff',
      desc = 'Diff against the previous revision',
      keys = { 'd' },
      p4v = { '<C-d>' },
      footer = 5,
      run = function()
        local prev = engine.step(view.tl, view.n, -1)
        require('perforated.revs').diff(
          ws,
          prev and { spec = spec_of(view, prev) } or { empty = 'added' },
          { spec = spec_of(view, view.n) }
        )
      end,
    },
    {
      id = 'describe',
      desc = 'Describe changelist',
      keys = { 'gd' }, -- as in every view (`D` diffs all files elsewhere)
      footer = 6,
      run = function()
        require('perforated.views.describe').open(ws, rev().change)
      end,
    },
    {
      -- As annotate's <CR>: the changelist that added the cursor's line (`tl.lo`), not the
      -- shown revision's (`gd`).
      id = 'describe_line',
      desc = "Describe the line's changelist",
      keys = { '<CR>' },
      run = function()
        local _, idx = engine.revision(view.tl, view.n)
        local i = idx[vim.api.nvim_win_get_cursor(0)[1]]
        local r = i and view.tl.revs[view.tl.lo[i]]
        if not (r and r.change) then
          return notify('no changelist for this line', vim.log.levels.INFO)
        end
        require('perforated.views.describe').open(ws, r.change)
      end,
    },
    {
      id = 'view_change',
      desc = 'View changelist',
      keys = { 'K' },
      run = function()
        require('perforated.views.change_info').open(ws, { change = rev().change })
      end,
    },
    {
      id = 'yank',
      desc = 'Copy CL number',
      keys = { 'y' },
      run = function()
        vim.fn.setreg('"', rev().change)
        pcall(vim.fn.setreg, '+', rev().change)
        notify('copied ' .. rev().change)
      end,
    },
    {
      id = 'to_loclist',
      desc = 'Lines added in this revision to the location list',
      keys = { 'Q' },
      run = function()
        local qf = require('perforated.ui.qf')
        local added = engine.changes(view.tl, view.n)
        local lines = vim.api.nvim_buf_get_lines(view.buf, 0, -1, false)
        local items = {}
        for _, l in ipairs(added) do
          items[#items + 1] = {
            bufnr = view.buf,
            lnum = l,
            text = lines[l],
            user_data = {
              depotFile = view.tl.depotFile,
              rev = tostring(view.n),
              change = rev().change,
            },
          }
        end
        qf.set({
          title = ('P4 time-lapse · #%d · %s'):format(view.n, view.tl.depotFile),
          kind = 'timelapse',
          items = items,
          loclist = true,
          win = view.win,
        })
      end,
    },
    {
      id = 'age',
      desc = 'Toggle the age gutter',
      keys = { 'a' },
      run = function()
        view.age = not view.age
        if view.age then
          require('perforated.views.annotate').define_age_groups()
        end
        M.decorate(view)
      end,
    },
    {
      id = 'annotate',
      desc = 'Annotate this revision',
      keys = { 'b' },
      run = function()
        require('perforated.views.annotate').open_spec(ws, spec_of(view, view.n))
      end,
    },
    {
      id = 'history',
      desc = 'File history',
      keys = { 'gh' }, -- as in the client view
      old = { 'gL' },
      p4v = { '<C-t>' },
      run = function()
        require('perforated.views.history').open(ws, view.tl.depotFile)
      end,
    },
    {
      id = 'close',
      desc = 'Close',
      keys = { 'q' },
      nomenu = true,
      run = function()
        if #vim.api.nvim_list_tabpages() > 1 then
          vim.cmd('tabclose')
        else
          vim.cmd('bwipeout')
        end
      end,
    },
    {
      id = 'help',
      desc = 'Help',
      keys = { '?' },
      nomenu = true,
      run = function()
        keys.help(view.actions, 'Time-lapse')
      end,
    },
    {
      id = 'menu',
      desc = 'Action menu',
      keys = { '.', '<RightMouse>' },
      nomenu = true,
      run = function()
        keys.menu(view.actions, view)
      end,
    },
  }
end

--- Open the time-lapse of a file.
---@param ws perforated.Workspace
---@param path string  depot or local path
---@param opts { rev: integer?, line: integer?, head: { rev: integer, action: string }? }?  start revision (default: newest) and line; the file's head when known (fstat), so loading starts sooner
function M.open(ws, path, opts)
  opts = opts or {}
  -- A local name can hold @ or # (`icon@2x.png`): only cut a revision it doesn't name.
  if path:match('^//') or not vim.uv.fs_stat(path) then
    path = path:gsub('[#@].*$', '')
  end
  require('perforated.hl').setup()
  vim.cmd('tabnew')
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  require('perforated.views.base').code_win(win)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.b[buf].perforated_ws = ws.key
  pcall(vim.api.nvim_buf_set_name, buf, 'perforated://timelapse/' .. path)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'loading time-lapse of ' .. path .. ' …' })
  vim.bo[buf].modifiable = false

  local view = { ws = ws, buf = buf, win = win, start_line = opts.line }
  view.tree = {
    node_at = function()
      return { id = 'tl', kind = 'timelapse', item = view.tl and view.tl.revs[view.n] or {} }
    end,
    marked = function()
      return {}
    end,
  }
  view.actions = actions(view)
  M._last = view
  -- The rest of the history (older than `timelapse.window` revisions) was stitched on.
  local function on_more(tl, err)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if not tl then
      return notify('older revisions failed to load: ' .. tostring(err), vim.log.levels.WARN)
    end
    view.changes = nil -- the oldest loaded revision's changes are known now
    M.decorate(view)
    if view.slider then
      view.slider:render()
    end
    M.render_info(view)
  end
  vim.api.nvim_create_autocmd('BufWipeout', {
    buffer = buf,
    once = true,
    callback = function()
      if view.loader then
        view.loader.cancel() -- the history may still be loading
      end
      if view.tl then
        engine.keep(view.tl) -- a quick reopen
      end
      view.tl = nil -- free the line table
      if view.footer then
        view.footer:close()
      end
      if view.slider then
        view.slider:close()
      end
      if view.dwin and vim.api.nvim_win_is_valid(view.dwin) then
        pcall(vim.api.nvim_win_close, view.dwin, true)
      end
      if view.iwin and vim.api.nvim_win_is_valid(view.iwin) then
        pcall(vim.api.nvim_win_close, view.iwin, true)
      end
    end,
  })
  view.loader = engine.load(ws, path, function(tl, err)
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    if not tl then
      vim.bo[buf].modifiable = true
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '[perforated] ' .. tostring(err) })
      vim.bo[buf].modifiable = false
      return
    end
    view.tl = tl
    local ft = vim.filetype.match({ filename = tl.depotFile })
    if ft then
      vim.bo[buf].filetype = ft
    end
    keys.attach(buf, view.actions, view)
    view.footer = require('perforated.ui.footer').attach(win)
    -- A file deleted at head opens on its newest revision with content.
    local start = opts.rev and tl.revs[opts.rev] and opts.rev or tl.last or tl.head
    view.mode, view.scale = 'single', 'change'
    M.show(view, start)
    M.toggle_info(view, true)
    if require('perforated.config').get().timelapse.slider ~= false then
      view.slider = require('perforated.views.slider').attach(view, function(rev)
        go(view, rev)
      end)
    end
  end, { head = opts.head, want = opts.rev, on_more = on_more })
  return view
end

--- Time-lapse of the current buffer's file, starting at its revision and cursor line.
---@param buf integer?
function M.open_buf(buf)
  if not buf or buf == 0 then
    buf = vim.api.nvim_get_current_buf()
  end
  local line = vim.api.nvim_win_get_cursor(0)[1]
  local spec = vim.b[buf].perforated_spec
  if spec then
    local wsmod = require('perforated.core.workspace')
    local ws = wsmod.get(vim.b[buf].perforated_ws) or wsmod.connection()
    return M.open(ws, spec, { rev = tonumber(spec:match('#(%d+)$')), line = line })
  end
  local st = require('perforated.buffer').get(buf)
  if not st or not st.rec or not st.rec.depotFile then
    return notify('not a Perforce depot file (or status not known yet)', vim.log.levels.WARN)
  end
  if st.rec.action == 'add' then
    return notify('opened for add: no history yet', vim.log.levels.INFO)
  end
  M.open(st.ws, st.rec.depotFile, {
    rev = tonumber(st.rec.haveRev),
    line = line,
    head = { rev = tonumber(st.rec.headRev), action = st.rec.headAction },
  })
end

M._actions = actions -- for the generated help (scripts/gen_doc.lua)

return M
