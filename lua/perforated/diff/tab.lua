--- Multi-file diff tab (diffview-style): a file panel on the left and a native diff pair.
---
--- Sources: a pending CL's opened files (depot base ↔ workspace file), a shelf (base ↔
--- shelved), a submitted CL (#rev-1 ↔ #rev), or every opened file (`:P4 diff -a`).
--- Files load lazily when selected (the next one is prefetched). Moving the cursor in the
--- panel selects (a quick run of moves only the file it stops on: `M.SELECT_MS`); `q` closes the tab; `<Tab>`/`<S-Tab>` step through files from any window.
--- The panel's keys come from the action registry (`ui/keys.lua`): `?`, the `.` menu and the
--- footer, `o` opens the file and `r` reverts an opened one.

local p4 = require('perforated.p4')
local cls = require('perforated.changelists')
local dv = require('perforated.diff.view')

local M = {}

--- Moves through the panel closer together than this (ms) show only the file they stop on.
M.SELECT_MS = 50

local ns = vim.api.nvim_create_namespace('perforated.difftab')
local ns_current = vim.api.nvim_create_namespace('perforated.difftab.current')

---@class perforated.DiffEntry
---@field label string
---@field action string?
---@field left perforated.DiffSide
---@field right perforated.DiffSide|{ path: string }
---@field client_file string?  set for opened files: what `r` reverts
---@field depot_file string?  the file's depot path (`opts.focus`)
---@field size integer?  about how big each side is (bytes), for the prefetch's limits

-- "Opening diff view…": shown as soon as a diff tab is asked for (fetching file lists and the
-- identical-files check take a moment), closed when the tab opens or the request ends any
-- other way (every such way goes through `notify` or `finish_busy`).
local busy ---@type fun()?

---@param opts { into: table? }?  `into`: a refresh of an open tab
local function start_busy(opts)
  if busy then
    return
  end
  local close = require('perforated.ui.toast').busy(
    opts and opts.into and 'Refreshing diff view…' or 'Opening diff view…'
  )
  busy = close
  -- Never left up by an unexpected failure.
  vim.defer_fn(function()
    if busy == close then
      busy = nil
      close()
    end
  end, 30000)
end

local function finish_busy()
  if busy then
    local close = busy
    busy = nil
    close()
  end
end

--- Say why there is no (new) tab. `opts.into`: a refresh that ends here, which may refresh again.
local function notify(msg, level, opts)
  finish_busy()
  if opts and opts.into then
    opts.into.refreshing = false
  end
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

--- Right side for a workspace file: its (loaded) buffer.
local function workspace_buf(path)
  return require('perforated.load').buf(path)
end

local open_tab, change_again

--- A panel line: action, icon, then the name before its folder, so a long path cuts off the
--- folder and not the name. Returns the line and the byte column where the folder starts.
---@param e perforated.DiffEntry
---@param icon boolean
---@return string line, integer? dir_col
local function panel_line(e, icon)
  local dir, name = e.label:match('^(.*/)([^/]+)$')
  name = name or e.label
  local ic = icon and require('perforated.ui.icons').file(e.label) or ''
  local line = (' %-9s %s%s'):format(e.action or '', ic ~= '' and (ic .. ' ') or '', name)
  if not dir then
    return line, nil
  end
  return line .. '  ' .. dir, #line + 2
end

--- The panel's actions. `p` is the open tab: { ws, step, focus, close, open, revert, actions,
--- view }.
---@param p table
---@return perforated.Action[]
local function panel_actions(p)
  local FILE = { file = true }
  return {
    require('perforated.lookup').action(function()
      return p.ws
    end),
    {
      id = 'next_row',
      desc = 'Next file in the list (new and deleted files too)',
      keys = { 'j', '<Down>' },
      nomenu = true,
      run = function()
        p.move(vim.v.count1)
      end,
    },
    {
      id = 'prev_row',
      desc = 'Previous file in the list',
      keys = { 'k', '<Up>' },
      nomenu = true,
      run = function()
        p.move(-vim.v.count1)
      end,
    },
    {
      id = 'next_file',
      desc = 'Next diff',
      keys = { '<Tab>' },
      nomenu = true,
      run = function()
        p.step(vim.v.count1)
      end,
    },
    {
      id = 'prev_file',
      desc = 'Previous diff',
      keys = { '<S-Tab>' },
      nomenu = true,
      run = function()
        p.step(-vim.v.count1)
      end,
    },
    {
      id = 'focus_diff',
      desc = 'Go to the diff',
      keys = { '<CR>' },
      kinds = FILE,
      nomenu = true,
      run = function()
        p.focus()
      end,
    },
    {
      id = 'open',
      desc = 'Open file',
      keys = { 'o' },
      kinds = FILE,
      footer = 10,
      run = function(items)
        p.open(items[1])
      end,
    },
    {
      id = 'revert',
      desc = 'Revert',
      keys = { 'r' },
      p4v = { '<C-r>' },
      kinds = FILE,
      footer = 20,
      when = function(e)
        return e ~= nil and e.client_file ~= nil
      end,
      run = function(items)
        p.revert(items[1])
      end,
    },
    {
      id = 'refresh',
      desc = 'Refresh: the file list, shelved and head files, workspace files from disk',
      footer_desc = 'refresh',
      keys = { '<F5>' },
      footer = 30,
      run = function()
        p.refresh()
      end,
    },
    {
      id = 'close',
      desc = 'Close',
      keys = { 'q' },
      p4v = { '<C-w>' },
      nomenu = true,
      run = function()
        p.close()
      end,
    },
    {
      id = 'help',
      desc = 'Help',
      keys = { '?' },
      nomenu = true,
      run = function()
        require('perforated.ui.keys').help(p.actions, 'Diff tab')
      end,
    },
    {
      id = 'menu',
      desc = 'Action menu',
      keys = { '.', '<RightMouse>' },
      nomenu = true,
      run = function()
        require('perforated.ui.keys').menu(p.actions, p.view)
      end,
    },
  }
end
M._panel_actions = panel_actions -- for the generated help (scripts/gen_doc.lua)

--- Whether an entry has nothing to diff: a deleted file, or a new one (no "before" side).
---@param e perforated.DiffEntry
---@return 'deleted'|'new'|nil
local function one_sided(e)
  if e.action == 'delete' or e.action == 'move/delete' then
    return 'deleted'
  end
  if e.left.empty and not e.right.empty then
    return 'new'
  end
end

--- Open the diff tab, unless no file has a diff (then just say so). Only files that differ
--- get a diff; new and deleted files are listed under "New Files" and "Deleted" (they can be
--- opened and reverted there), identical ones under "Identical", at the end of the panel.
--- `opts.extra` adds listed-only sections below them (shelf vs workspace: "Not in Shelf").
--- `opts.focus` (a depot path): the file shown first, when it has a diff. `opts.reload`
--- (from the caller): builds the entries again and calls this with `{ into = <tab state> }`,
--- for `<F5>`; with `into`, the open tab takes the new files (or closes when none differ).
---@param ws perforated.Workspace
---@param title string
---@param entries perforated.DiffEntry[]
---@param opts { extra: { title: string, entries: perforated.DiffEntry[] }[]?, focus: string?, reload: fun(o: table)?, into: table? }?
function M.open(ws, title, entries, opts)
  start_busy(opts)
  local into = opts and opts.into
  if into and not into.valid() then
    return finish_busy()
  end
  if #entries == 0 then
    if into then
      into.close()
    end
    return notify(title .. ': no files', nil, opts)
  end
  local new, deleted, diffable = {}, {}, {}
  for _, e in ipairs(entries) do
    local kind = one_sided(e)
    local section = kind == 'new' and new or kind == 'deleted' and deleted or diffable
    section[#section + 1] = e
  end
  local extra = vim.tbl_filter(
    function(sec)
      return #sec.entries > 0
    end,
    vim.list_extend({
      { title = 'New Files', entries = new, files = true },
      { title = 'Deleted', entries = deleted, files = true },
    }, (opts and opts.extra) or {})
  )
  entries = diffable
  -- The tab's snapshot from here: the check's content and the first file's print go into it.
  local snapshot = into and into.renew() or p4.snapshot()
  -- The first file prints while the check runs (wasted only if it turns out identical).
  local first = entries[1]
  for _, e in ipairs(entries) do
    if opts and opts.focus and (e.depot_file or e.label) == opts.focus then
      first = e
    end
  end
  local alone = {}
  for _, sd in ipairs(first and { first.left, first.right } or {}) do
    if sd.spec then
      alone[sd.spec] = true
      p4.print(ws, sd.spec, { snapshot = snapshot }, function() end)
    end
  end
  local keep_kb = (require('perforated.config').get().diff.prefetch or {}).max_kb or 2048
  require('perforated.same').check(ws, entries, function(same)
    local n = 0
    for i = 1, #entries do
      if same[i] then
        n = n + 1
      end
    end
    if into and not into.valid() then
      return finish_busy()
    end
    if n == #entries then
      finish_busy()
      if into then
        into.close() -- nothing left to diff
      else
        p4.release(snapshot) -- no tab
      end
      local lines = {
        #entries == 0 and (title .. ': nothing to diff')
          or #entries == 1 and (title .. ': the file is identical')
          or ('%s: all %d files are identical'):format(title, #entries),
      }
      for _, sec in ipairs(extra) do -- one file per line, indented under the section name
        lines[#lines + 1] = ''
        lines[#lines + 1] = ('%s (%d):'):format(sec.title, #sec.entries)
        for _, e in ipairs(sec.entries) do
          lines[#lines + 1] = '  ' .. e.label
        end
      end
      return require('perforated.ui.toast').show(
        #entries == 0 and 'Perforce: nothing to diff' or 'Perforce: identical, nothing to diff',
        lines,
        vim.log.levels.INFO
      )
    end
    local differ, identical = {}, {}
    for i, e in ipairs(entries) do
      if same[i] then
        identical[#identical + 1] = e
      else
        differ[#differ + 1] = e
      end
    end
    -- New and deleted files first, then identical ones, then the caller's sections.
    local listed = {}
    for _, sec in ipairs(extra) do
      if sec.files then
        listed[#listed + 1] = sec
      end
    end
    listed[#listed + 1] = { title = 'Identical', entries = identical }
    for _, sec in ipairs(extra) do
      if not sec.files then
        listed[#listed + 1] = sec
      end
    end
    if into then
      finish_busy()
      return into.replace(title, differ, listed, opts.focus)
    end
    open_tab(ws, title, differ, listed, opts and opts.focus, opts and opts.reload, snapshot)
  end, { snapshot = snapshot, keep_kb = keep_kb, alone = alone })
end

---@param ws perforated.Workspace
---@param title string
---@param entries perforated.DiffEntry[]
---@param listed { title: string, entries: perforated.DiffEntry[], files: boolean? }[]  sections
---  listed, not diffed; `files`: the cursor can rest on its rows (open, revert)
---@param focus string?  depot path of the file to show first
---@param reload fun(o: table)?  see `M.open`
---@param snapshot perforated.Snapshot  the tab's (`M.open` fills it while checking)
open_tab = function(ws, title, entries, listed, focus, reload, snapshot)
  local origin_win = vim.api.nvim_get_current_win() -- where `o` opens a file
  vim.cmd('tabnew')
  local tab = vim.api.nvim_get_current_tabpage()
  local panel_buf = vim.api.nvim_get_current_buf()
  vim.bo[panel_buf].buftype = 'nofile'
  vim.bo[panel_buf].bufhidden = 'wipe'
  vim.bo[panel_buf].swapfile = false
  require('perforated.ui.bufname').set(panel_buf, 'files/' .. title)
  local panel = vim.api.nvim_get_current_win()

  -- Panel content: the title, a row per file that differs (rows 3 … #entries + 2), then the
  -- listed-only sections. Rendered again when a revert takes a file out. `row_entry`: the
  -- file of each row the cursor may rest on (the diffed ones and `files` sections').
  local row_entry, rows = {}, {}
  local function render()
    local lines, dirs = { ' ' .. title, '' }, {}
    row_entry, rows = {}, {}
    for _, e in ipairs(entries) do
      local row = #lines + 1
      lines[row], dirs[row] = panel_line(e, true)
      row_entry[row], rows[#rows + 1] = e, row
    end
    local sections = {}
    for _, sec in ipairs(listed) do
      if #sec.entries > 0 then
        lines[#lines + 1] = ''
        lines[#lines + 1] = (' %s (%d):'):format(sec.title, #sec.entries)
        -- A `files` section's rows look like the diffed ones; the others are dimmed.
        sections[#sections + 1] = { #lines - 1, not sec.files and #lines + #sec.entries - 1 }
        for _, e in ipairs(sec.entries) do
          local row = #lines + 1
          if sec.files then
            lines[row], dirs[row] = panel_line(e, true)
            row_entry[row], rows[#rows + 1] = e, row
          else
            lines[row] = panel_line(e, false)
          end
        end
      end
    end
    vim.bo[panel_buf].modifiable = true
    vim.api.nvim_buf_set_lines(panel_buf, 0, -1, false, lines)
    vim.bo[panel_buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(panel_buf, ns, 0, -1)
    vim.api.nvim_buf_set_extmark(panel_buf, ns, 0, 0, { line_hl_group = 'PerforatedTitle' })
    for _, row in ipairs(rows) do
      vim.api.nvim_buf_set_extmark(
        panel_buf,
        ns,
        row - 1,
        1,
        { end_col = 10, hl_group = 'PerforatedAction' }
      )
      local col = dirs[row]
      if col then
        vim.api.nvim_buf_set_extmark(
          panel_buf,
          ns,
          row - 1,
          col,
          { end_col = #lines[row], hl_group = 'PerforatedDim' }
        )
      end
    end
    for _, s in ipairs(sections) do
      vim.api.nvim_buf_set_extmark(panel_buf, ns, s[1], 0, { line_hl_group = 'PerforatedSection' })
      for row = s[1] + 1, s[2] or s[1] do
        vim.api.nvim_buf_set_extmark(panel_buf, ns, row, 0, { line_hl_group = 'PerforatedDim' })
      end
    end
  end
  render()

  vim.cmd('rightbelow vnew')
  local rwin = vim.api.nvim_get_current_win()
  local placeholder_r = vim.api.nvim_get_current_buf()
  vim.cmd('leftabove vnew')
  local lwin = vim.api.nvim_get_current_win()
  local placeholder_l = vim.api.nvim_get_current_buf()
  require('perforated.views.base').code_win(lwin)
  require('perforated.views.base').code_win(rwin)
  for _, b in ipairs({ placeholder_l, placeholder_r }) do
    vim.bo[b].bufhidden = 'wipe'
  end
  require('perforated.ui.win').set_width(panel, math.min(50, math.floor(vim.o.columns * 0.3)))
  vim.wo[panel][0].winfixwidth = true
  vim.wo[panel][0].number = false
  vim.wo[panel][0].relativenumber = false
  vim.wo[panel][0].signcolumn = 'no'
  vim.wo[panel][0].cursorline = true
  vim.wo[panel][0].wrap = false
  require('perforated.diff.look').apply({ [panel] = 'ui', [lwin] = 'code', [rwin] = 'code' })

  local state = { current = nil }
  -- Shelved and `#head` sides print once for the tab's life (shown again, they are not re-read):
  -- `snapshot`, from `M.open`.
  local keyed = {} -- buffers given this tab's keys (the user's files too, scoped to the tab)

  local function close_tab()
    dv.close_tab(tab)
  end

  -- The files after the shown one print ahead, several in one `print` (`diff.prefetch`): the
  -- next batch starts when one of the next `files` files hasn't been asked for.
  local asked = {} ---@type table<integer, true|'alone'>  entry → in a batch, or too big for one
  --- Prefetch after entry `i` (the one shown).
  local function prefetch(i)
    local cfg = require('perforated.config').get().diff.prefetch or {}
    local max_files = cfg.files or 10
    local file_max = (cfg.file_max_kb or 512) * 1024
    local budget = (cfg.max_kb or 2048) * 1024
    local cache = require('perforated.core.cache').content()
    local specs, n, total = {}, 0, 0
    for k = 1, math.min(max_files, #entries - 1) do
      local j = (i - 1 + k) % #entries + 1
      local e = entries[j]
      if not asked[j] then
        local size = e.size or file_max
        if size > file_max then
          asked[j] = 'alone' -- printed when shown
        elseif total + 2 * size > budget and n > 0 then
          break
        else
          asked[j], n, total = true, n + 1, total + 2 * size
          for _, sd in ipairs({ e.left, e.right }) do
            local spec = sd.spec
            if
              spec
              and not snapshot.lines[spec]
              and not (
                require('perforated.uri').immutable(spec)
                and cache:has(ws:server_key() .. '|' .. spec)
              )
            then
              specs[#specs + 1] = spec
            end
          end
        end
      end
    end
    if #specs > 0 then
      p4.print_batch(ws, specs, { priority = 3, snapshot = snapshot })
    end
  end

  -- Revision buffers this tab loaded (not ones that were loaded already): freed when it closes.
  local created = {} ---@type table<integer, true>
  local function revision_buf(sd)
    local existed = sd.spec and vim.fn.bufloaded(require('perforated.uri').name(sd.spec)) == 1
    local b = dv.side_buf(ws, sd, snapshot)
    if sd.spec and not existed then
      created[b] = true
    end
    return b
  end

  local function side(s)
    if s.path then
      return { buf = workspace_buf(s.path), label = s.label }
    end
    return s
  end

  -- Where each file shown was left (see `diff.view.place`).
  local places = setmetatable({}, { __mode = 'k' }) ---@type table<perforated.DiffEntry, table>

  local function show_now(i)
    local e = entries[i]
    if not e or state.current == i or not vim.api.nvim_tabpage_is_valid(tab) then
      return
    end
    -- Coming back to a file later finds it as it was left (an entry is new after a refresh).
    local was = entries[state.current or 0]
    if
      was
      and state.bufs
      and vim.api.nvim_win_is_valid(lwin)
      and vim.api.nvim_win_is_valid(rwin)
      and vim.api.nvim_win_get_buf(lwin) == state.bufs[1]
      and vim.api.nvim_win_get_buf(rwin) == state.bufs[2]
    then
      places[was] = dv.place(rwin, lwin)
    end
    state.current = i
    for _, w in ipairs({ lwin, rwin }) do
      if vim.api.nvim_win_is_valid(w) then
        pcall(vim.api.nvim_win_call, w, function()
          vim.cmd('diffoff')
        end)
        dv.clear_header(w) -- before the buffer changes: the old one must not keep it
      end
    end
    local l, r = side(e.left), side(e.right)
    local lbuf, rbuf = revision_buf(l), revision_buf(r)
    state.bufs = { lbuf, rbuf }
    for _, pair in ipairs({ { lwin, lbuf, l }, { rwin, rbuf, r } }) do
      local w, b, sd = pair[1], pair[2], pair[3]
      if vim.api.nvim_win_is_valid(w) then
        vim.api.nvim_win_set_buf(w, b)
        dv.header(w, ws, sd, w == lwin)
        dv.side_win(w)
        if not keyed[b] then
          keyed[b] = true
          dv.tab_key(tab, b, 'q', close_tab, 'Close diff tab')
          dv.change_keys(tab, b)
          dv.lookup_keys(tab, b, ws)
          dv.tab_key(tab, b, '<Tab>', function()
            M._step(state, 1)
          end, 'Next file')
          dv.tab_key(tab, b, '<S-Tab>', function()
            M._step(state, -1)
          end, 'Previous file')
          dv.tab_key(tab, b, '<F5>', function()
            state.refresh()
          end, 'Refresh the diff tab')
        end
      end
    end
    -- Diff mode once neither side is still loading (else: the other side all green until it
    -- is, see `diff_when_loaded`); then in line again, with the colours (OptionSet hooks).
    dv.diff_when_loaded({ lwin, rwin }, function()
      if state.current == i then
        require('perforated.diff.look').apply(
          { [lwin] = 'code', [rwin] = 'code' },
          { rebuild = false }
        )
        dv.align(rwin, lwin)
        vim.schedule(function()
          if state.current == i then
            dv.align(rwin, lwin)
          end
        end)
      end
    end)
    -- Each file opens at the top, or where it was left; both sides in line — again once drawn
    -- (diff folds settle on the first redraw and can scroll a window).
    dv.align(rwin, lwin, places[e] or 'top')
    vim.schedule(function()
      if state.current == i then
        dv.align(rwin, lwin, places[e])
      end
    end)
    -- :diffoff / :diffthis fire OptionSet: a user hook may have reset the windows' colours.
    require('perforated.diff.look').apply({ [lwin] = 'code', [rwin] = 'code' }, { rebuild = false })
    vim.api.nvim_buf_clear_namespace(panel_buf, ns_current, 0, -1)
    vim.api.nvim_buf_set_extmark(panel_buf, ns_current, i + 1, 0, { line_hl_group = 'Visual' })
    asked[i] = asked[i] or true -- its own sides print as it shows
    prefetch(i)
  end

  -- Moving through the panel quickly (a held `j`, `<Tab>` repeated) only moves the cursor:
  -- the file it stops on shows once no move has come for `M.SELECT_MS`. A move after a pause
  -- shows its file at once.
  local timer = assert(vim.uv.new_timer())
  local pending ---@type integer?  the entry to show when the moves stop
  local last_move = 0 -- when the last move came (ms, `vim.uv.hrtime`)
  --- Show entry `i` now (a revert, a refresh, the timer): no move is waiting any more.
  local function show_entry(i)
    pending = nil
    timer:stop()
    show_now(i)
  end
  local function move_to(i)
    local now = vim.uv.hrtime() / 1e6
    local quiet = now - last_move >= M.SELECT_MS
    last_move = now
    if quiet and not pending then
      return show_entry(i)
    end
    pending = i
    timer:stop()
    timer:start(
      M.SELECT_MS,
      0,
      vim.schedule_wrap(function()
        local n = pending
        pending = nil
        if n then
          show_entry(n)
        end
      end)
    )
  end

  state.select = show_entry
  state.count = #entries
  state.panel = panel
  function state.step(delta)
    local n = ((pending or state.current or 0) - 1 + delta) % #entries + 1
    if vim.api.nvim_win_is_valid(panel) then
      vim.api.nvim_win_set_cursor(panel, { n + 2, 0 })
    end
    move_to(n)
  end

  local group = vim.api.nvim_create_augroup('perforated.difftab.' .. tab, { clear = true })
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = panel_buf,
    -- nested: switching files must fire the usual autocmds (BufReadCmd for depot revisions,
    -- FileType, OptionSet 'diff' for user diff settings, …).
    nested = true,
    callback = function()
      -- The cursor stays on a file row (the diffed files, new and deleted ones): any motion
      -- that leaves them (gg, G, a click on the title or the "Identical" section, a search)
      -- comes back to the nearest. A new or deleted file leaves the diff as it was.
      local row = vim.api.nvim_win_get_cursor(panel)[1]
      if not row_entry[row] then
        local best
        for _, r in ipairs(rows) do
          if not best or math.abs(r - row) < math.abs(best - row) then
            best = r
          end
        end
        row = best or 3
        vim.api.nvim_win_set_cursor(panel, { row, 0 })
      end
      if row - 2 <= #entries then
        move_to(row - 2)
      end
      state.update_footer()
    end,
  })
  -- Closing any of the three windows (`:q` in a diff side too) closes the whole tab.
  local closed = false
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    pattern = { tostring(panel), tostring(lwin), tostring(rwin) },
    callback = function()
      if closed then
        return
      end
      closed = true
      pending = nil
      timer:stop()
      timer:close()
      -- Now, while the windows exist: a closing window saves its options for its buffer.
      dv.clear_header(lwin)
      dv.clear_header(rwin)
      vim.schedule(function()
        pcall(vim.api.nvim_del_augroup_by_id, group)
        -- Buffers outlive the tab (revisions: bufhidden=hide; the user's files): drop its keys.
        dv.tab_keys_drop(tab, vim.tbl_keys(keyed))
        for _, w in ipairs({ lwin, rwin }) do
          if vim.api.nvim_win_is_valid(w) then
            pcall(vim.api.nvim_win_call, w, function()
              vim.cmd('diffoff')
            end)
          end
        end
        close_tab()
        -- What the tab read goes with it: its snapshot, the revisions cached for it, and the
        -- revision buffers it loaded that no other window shows.
        p4.release(snapshot)
        for b in pairs(created) do
          if vim.api.nvim_buf_is_valid(b) and #vim.fn.win_findbuf(b) == 0 then
            pcall(vim.api.nvim_buf_delete, b, { force = true })
          end
        end
      end)
    end,
  })
  -- `o`: in the window the tab was opened from when it shows a file, else another file window
  -- of that tab, else a tab of its own (as describe's `o`).
  local function open(e)
    local r = e.right
    local target = r.path and r or (r.spec and r) or e.left
    -- (never a diff side: a diff tab opened from another one has its origin there)
    local win = require('perforated.views.base').file_win(origin_win)
    if not win then
      return require('perforated.revs').open(ws, target)
    end
    vim.api.nvim_set_current_win(win)
    if target.path then
      require('perforated.load').open('edit', target.path)
    elseif target.spec then
      vim.api.nvim_win_set_buf(win, require('perforated.uri').buffer(ws, target.spec))
    end
  end

  -- `r`: asks as the client view does; the reverted file leaves the panel.
  local function revert(e)
    if
      require('perforated.ui.prompt').confirm(
        ('Revert %s? Local changes will be lost.'):format(e.client_file),
        '&Revert\n&Cancel',
        2
      ) ~= 1
    then
      return
    end
    require('perforated.checkout').revert(ws, { e.client_file }, false, function(ok)
      if not ok or not vim.api.nvim_tabpage_is_valid(tab) then
        return
      end
      local at -- where the reverted file's row was among the cursor's rows
      for k, r in ipairs(rows) do
        if row_entry[r] == e then
          at = k
        end
      end
      local i
      for k, x in ipairs(entries) do
        if x == e then
          i = k
        end
      end
      for _, sec in ipairs(i and {} or listed) do
        for k, x in ipairs(sec.entries) do
          if x == e then
            table.remove(sec.entries, k)
            break
          end
        end
      end
      if i then
        table.remove(entries, i)
      end
      if #entries == 0 then
        return close_tab() -- no diff left to show
      end
      state.count = #entries
      render()
      if i then
        state.current = nil
      end
      -- The next file down takes its row (the last one if it was last).
      local row = rows[math.min(at or 1, #rows)]
      vim.api.nvim_win_set_cursor(panel, { row, 0 })
      if row - 2 <= #entries then
        show_entry(row - 2)
      end
      state.update_footer()
    end)
  end

  --- `<F5>`: build the file list again (the caller's `reload`), staying on the file shown.
  function state.refresh()
    if state.refreshing or not reload then
      return
    end
    state.refreshing = true
    local cur = entries[state.current or 0]
    reload({ into = state, focus = cur and (cur.depot_file or cur.label), reload = reload })
  end
  function state.valid()
    return not closed and vim.api.nvim_tabpage_is_valid(tab)
  end
  state.close = close_tab
  --- A refresh starts: shelved and head sides print again (a new snapshot; numbered revisions
  --- stay cached), and the files after the shown one may be asked for again.
  function state.renew()
    snapshot, asked = p4.renew(snapshot), {}
    return snapshot
  end
  --- A refresh's answer: new files in this tab (its snapshot renewed when the refresh began);
  --- workspace files are checked on disk (`:checktime`).
  function state.replace(new_title, new_entries, new_listed, keep)
    state.refreshing = false
    local old = state.current or 1
    title, entries, listed = new_title, new_entries, new_listed
    local listed_names, paths = {}, {}
    for _, e in ipairs(entries) do
      for _, sd in ipairs({ e.left, e.right }) do
        if sd.spec then
          listed_names[require('perforated.uri').name(sd.spec)] = true
        elseif sd.path then
          paths[vim.fs.normalize(sd.path)] = true
        end
      end
    end
    -- Revision buffers of files no longer listed go, as when the tab closes.
    for b in pairs(created) do
      if
        vim.api.nvim_buf_is_valid(b)
        and not listed_names[vim.api.nvim_buf_get_name(b)]
        and #vim.fn.win_findbuf(b) == 0
      then
        created[b] = nil
        pcall(vim.api.nvim_buf_delete, b, { force = true })
      end
    end
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if
        vim.api.nvim_buf_is_loaded(b) and paths[vim.fs.normalize(vim.api.nvim_buf_get_name(b))]
      then
        pcall(vim.cmd.checktime, b)
      end
    end
    state.count = #entries
    render()
    local i = math.min(old, #entries)
    for k, e in ipairs(entries) do
      if keep and (e.depot_file or e.label) == keep then
        i = k
      end
    end
    state.current = nil
    if vim.api.nvim_win_is_valid(panel) then
      vim.api.nvim_win_set_cursor(panel, { i + 2, 0 })
    end
    show_entry(i)
    state.update_footer()
  end

  local p = {
    ws = ws,
    refresh = function()
      state.refresh()
    end,
    step = function(delta)
      state.step(delta)
    end,
    -- j/k: from row to row (diffed, new and deleted files), wrapping round.
    move = function(delta)
      local row = vim.api.nvim_win_get_cursor(panel)[1]
      local at = 1
      for k, r in ipairs(rows) do
        if r == row then
          at = k
        end
      end
      vim.api.nvim_win_set_cursor(panel, { rows[(at - 1 + delta) % #rows + 1], 0 })
    end,
    focus = function()
      if state.current then
        vim.api.nvim_set_current_win(rwin)
      end
    end,
    close = close_tab,
    open = open,
    revert = revert,
  }
  local function node_at(row)
    local e = row_entry[row or vim.api.nvim_win_get_cursor(panel)[1]]
    return e and { kind = 'file', item = e } or nil
  end
  p.view = {
    ws = ws,
    buf = panel_buf,
    win = panel,
    tree = {
      node_at = function(_, row)
        return node_at(row)
      end,
      marked = function()
        return {}
      end,
    },
  }
  p.actions = panel_actions(p)
  local keys = require('perforated.ui.keys')
  keys.attach(panel_buf, p.actions, p.view)
  local footer = require('perforated.ui.footer').attach(panel)
  state.update_footer = function()
    if vim.api.nvim_win_is_valid(panel) then
      footer:set(keys.footer(p.actions, node_at()))
    end
  end

  -- Panel keeps its width; the two diff windows share the rest equally.
  vim.cmd('wincmd =')
  vim.api.nvim_set_current_win(panel)
  local first = 1
  for i, e in ipairs(entries) do
    if focus and e.depot_file == focus then
      first = i
    end
  end
  vim.api.nvim_win_set_cursor(panel, { first + 2, 0 })
  show_entry(first)
  vim.api.nvim_set_current_win(panel)
  state.update_footer()
  finish_busy()
  return state
end

function M._step(state, delta)
  state.step(delta)
end

--- Entries for opened files (workspace file vs its base revision).
---@param recs table[] fstat records of opened files
---@param ws perforated.Workspace
---@return perforated.DiffEntry[]
local function opened_entries(ws, recs)
  local out = {}
  for _, r in ipairs(recs) do
    if r.clientFile and p4.is_text(r) then
      local base = p4.base_spec(r)
      local label = r.clientFile
      if ws.root and label:sub(1, #ws.root + 1) == ws.root .. '/' then
        label = label:sub(#ws.root + 2)
      end
      local deleted = r.action == 'delete' or r.action == 'move/delete'
      out[#out + 1] = {
        label = label,
        action = r.action,
        left = base and {
          spec = base,
          label = r.haveRev and base == r.depotFile .. '#' .. r.haveRev and 'have' or nil,
        } or { empty = 'new file' },
        right = deleted and { empty = 'deleted' } or { path = r.clientFile },
        -- Revertable here only when it's this workspace's file (not another client's CL).
        client_file = label ~= r.clientFile and r.clientFile or nil,
        depot_file = r.depotFile,
        size = (vim.uv.fs_stat(r.clientFile) or {}).size, -- the base is about as big
      }
    end
  end
  table.sort(out, function(a, b)
    return a.label < b.label
  end)
  return out
end

--- What `<F5>` asks for again: a shelf's files, or a pending changelist's opened files (by the
--- `item` it opens with). A submitted changelist is described
--- again anyway; another client's opened files keep the list they had.
---@param ws perforated.Workspace
---@param item table  as `M.open_change` takes it
---@return table item
change_again = function(ws, item)
  if item.status == 'submitted' or (item.rec == nil and item.files == nil and item.desc) then
    return item
  end
  local files = item.files or {}
  local mine = #files > 0 and (files[1].client == nil or files[1].client == ws:client())
  if #files == 0 then
    return { change = item.change, files = {} } -- a shelf: fetched again
  end
  if not mine then
    return item
  end
  return { change = item.change, files = files, refetch = true }
end

--- Diff tab for a changelist node item from the client view (pending, shelf or submitted).
--- `opts.focus`: the depot path of the file to show first (`D` on a file).
---@param ws perforated.Workspace
---@param item table
---@param opts { focus: string?, into: table?, reload: fun(o: table)? }?
function M.open_change(ws, item, opts)
  start_busy(opts)
  opts = opts or {}
  if not opts.reload then
    opts.reload = function(o)
      M.open_change(ws, change_again(ws, item), o)
    end
  end
  if item.status == 'submitted' or (item.rec == nil and item.files == nil and item.desc) then
    -- Submitted CL: #rev-1 ↔ #rev for every file.
    return cls.describe(ws, { item.change }, {}, function(by)
      local d = by[item.change]
      if not d then
        return notify('could not describe CL ' .. item.change, vim.log.levels.ERROR, opts)
      end
      local entries = {}
      for _, f in ipairs(d.files) do
        local rev = tonumber(f.rev) or 1
        local added = f.action == 'add'
          or f.action == 'branch'
          or f.action == 'move/add'
          or rev <= 1
        local deleted = f.action == 'delete' or f.action == 'move/delete'
        entries[#entries + 1] = {
          label = f.depotFile,
          action = f.action,
          depot_file = f.depotFile,
          left = added and { empty = 'added' } or { spec = f.depotFile .. '#' .. (rev - 1) },
          right = deleted and { empty = 'deleted' } or { spec = f.depotFile .. '#' .. rev },
          size = tonumber(f.fileSize),
        }
      end
      M.open(ws, 'CL ' .. item.change, entries, opts)
    end)
  end
  if item.refetch then
    -- `<F5>` on a pending changelist: its files as opened now.
    return p4.fstat_opened(ws, {}, function(recs, res)
      if not recs then
        return notify(
          ('CL %s: %s'):format(item.change, res.errors[1] or vim.trim(res.stderr or '')),
          vim.log.levels.WARN,
          opts
        )
      end
      local files = vim.tbl_filter(function(r)
        return (r.change or 'default') == item.change
      end, recs)
      local title = item.change == 'default' and 'default' or ('CL ' .. item.change)
      M.open(ws, title, opened_entries(ws, files), opts)
    end)
  end
  if item.files and #item.files > 0 then
    return M.open(
      ws,
      item.change == 'default' and 'default' or ('CL ' .. item.change),
      opened_entries(ws, item.files),
      opts
    )
  end
  local shelved = item.shelved
  if not shelved then
    -- A shelf node: fetch its files.
    return cls.shelved_files(ws, { item.change }, function(by)
      M.open_change(ws, { change = item.change, shelved = by[item.change] or {}, files = {} }, opts)
    end)
  end
  local entries = {}
  for _, f in ipairs(shelved) do
    local base = f.rev and tonumber(f.rev) and tonumber(f.rev) > 0 and (f.depotFile .. '#' .. f.rev)
    entries[#entries + 1] = {
      label = f.depotFile,
      action = f.action,
      depot_file = f.depotFile,
      left = base and { spec = base, label = 'base' } or { empty = 'new file' },
      right = f.action == 'delete' and { empty = 'deleted' }
        or { spec = f.depotFile .. '@=' .. item.change },
      size = tonumber(f.fileSize),
    }
  end
  M.open(ws, ('CL %s (shelved)'):format(item.change), entries, opts)
end

--- A shelf against the workspace: every shelved file (left) next to its workspace file (right).
--- Files that aren't in the workspace (unmapped or not synced) show an empty side. Opened
--- files (any changelist) that aren't in the shelf are listed under "Not in Shelf".
---@param ws perforated.Workspace
---@param change string
---@param shelved table[]?  the shelf's files (fetched when nil)
---@param opts { into: table?, reload: fun(o: table)? }?  (see `M.open`)
function M.open_shelf_vs_workspace(ws, change, shelved, opts)
  start_busy(opts)
  opts = opts or {}
  opts.reload = opts.reload or function(o)
    M.open_shelf_vs_workspace(ws, change, nil, o)
  end
  if not shelved then
    return cls.shelved_files(ws, { change }, function(by)
      M.open_shelf_vs_workspace(ws, change, by[change] or {}, opts)
    end)
  end
  local depot = vim.tbl_map(function(f)
    return f.depotFile
  end, shelved)
  -- Two queries at once: where the shelved files are, and what is opened.
  local map, opened, failed
  local function relative(path)
    if ws.root and path:sub(1, #ws.root + 1) == ws.root .. '/' then
      return path:sub(#ws.root + 2)
    end
    return path
  end
  local function done()
    if not map or not opened then
      return
    end
    if failed then
      return notify(('CL %s: %s'):format(change, failed), vim.log.levels.WARN, opts)
    end
    local in_shelf = {}
    for _, d in ipairs(depot) do
      in_shelf[d] = true
    end
    local not_in_shelf = {}
    for _, r in ipairs(opened) do
      if r.depotFile and not in_shelf[r.depotFile] then
        not_in_shelf[#not_in_shelf + 1] =
          { label = relative(r.clientFile or r.depotFile), action = r.action }
      end
    end
    table.sort(not_in_shelf, function(a, b)
      return a.label < b.label
    end)
    local entries = {}
    for _, f in ipairs(shelved) do
      local path = map[f.depotFile]
      entries[#entries + 1] = {
        label = path and relative(path) or f.depotFile,
        action = f.action,
        depot_file = f.depotFile,
        left = (f.action == 'delete' or f.action == 'move/delete') and { empty = 'deleted' }
          or { spec = f.depotFile .. '@=' .. change },
        right = (path and vim.uv.fs_stat(path)) and { path = path }
          or { empty = 'not in workspace' },
        size = tonumber(f.fileSize),
      }
    end
    table.sort(entries, function(a, b)
      return a.label < b.label
    end)
    M.open(
      ws,
      ('CL %s (shelved vs workspace)'):format(change),
      entries,
      vim.tbl_extend(
        'force',
        opts,
        { extra = { { title = 'Not in Shelf', entries = not_in_shelf } } }
      )
    )
  end
  require('perforated.revs').where(ws, depot, function(m)
    map = m
    done()
  end)
  p4.fstat_opened(ws, {}, function(recs, res)
    opened = recs or {}
    failed = not recs and (res.errors[1] or vim.trim(res.stderr or '')) or nil
    done()
  end)
end

--- Every opened file of the workspace.
---@param ws perforated.Workspace
---@param opts { into: table?, reload: fun(o: table)? }?  (see `M.open`)
function M.open_opened(ws, opts)
  start_busy(opts)
  opts = opts or {}
  opts.reload = opts.reload or function(o)
    M.open_opened(ws, o)
  end
  p4.fstat_opened(ws, {}, function(recs, res)
    local title = 'opened files · ' .. (ws:client() or ws.key)
    if not recs then
      return notify(
        title .. ': ' .. (res.errors[1] or vim.trim(res.stderr or '')),
        vim.log.levels.WARN,
        opts
      )
    end
    M.open(ws, title, opened_entries(ws, recs), opts)
  end)
end

return M
