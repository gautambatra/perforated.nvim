--- `:P4 diff`: side-by-side (native diff mode) in a new tab, or the user's $P4DIFF tool.

local M = {}

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

--- Resolve a user revision argument against a buffer's fstat record.
---   nil → the diff base (#have; move/add: moved-from file; add: nothing)
---   '#3' '#head' '#have' '@1234' '@=1234' 'prev' (= #have-1)
---@param rec table
---@param rev string?
---@return string|false|nil spec  false = empty base (file opened for add)
function M.resolve_spec(rec, rev)
  if not rev or rev == '' then
    if rec.action then
      return require('perforated.p4').base_spec(rec) or false
    end
    return rec.depotFile .. '#' .. (rec.haveRev or 'head')
  end
  if rev == 'prev' then
    local have = tonumber(rec.haveRev)
    if not have or have <= 1 then
      return nil
    end
    return rec.depotFile .. '#' .. (have - 1)
  end
  if rev:match('^%d+$') then
    rev = '#' .. rev
  end
  if not rev:match('^[#@]') then
    return nil
  end
  return rec.depotFile .. rev
end

local GUI = {
  p4merge = true,
  meld = true,
  bcompare = true,
  bcomp = true,
  kdiff3 = true,
  opendiff = true,
  code = true,
  winmergeu = true,
  diffmerge = true,
  tkdiff = true,
  xxdiff = true,
  gvimdiff = true,
  kompare = true,
  diffuse = true,
  araxis = true,
  compare = true,
  ['p4vc'] = true,
}

M.GUI = GUI

--- Open the user's $P4DIFF tool on (depot revision, workspace file).
---
--- p4 itself can't be relied on for this: `p4 diff` only launches P4DIFF when the files differ
--- and `p4 diff2` ignores P4DIFF. So we follow p4's convention ourselves: `$P4DIFF old new`,
--- with the user's untouched environment, run through `sh` so tool arguments work
--- (e.g. P4DIFF="code --wait --diff"). The depot copy is a temp file named after the file.
---@param ws perforated.Workspace
---@param path string
---@param spec string|false  depot revision (false = empty, file opened for add)
function M.external(ws, path, spec)
  local bin = require('perforated.core.env').p4_bin() or 'p4'
  local cwd = ws:cwd()
  vim.system(
    { bin, 'set', '-q', 'P4DIFF' },
    { cwd = cwd, env = { PWD = cwd }, text = true },
    function(r)
      vim.schedule(function()
        local tool = vim.trim((r.stdout or ''):match('P4DIFF=(.*)') or '')
        if tool == '' then
          M.finish_busy()
          return notify(
            'P4DIFF is not set (environment, P4CONFIG or P4ENVIRO)',
            vim.log.levels.WARN
          )
        end
        local function launch(lines)
          M.finish_busy()
          local dir = vim.fn.tempname()
          vim.fn.mkdir(dir, 'p')
          local label = spec and (vim.fs.basename(spec):gsub('[#@=]', '_')) or 'empty'
          local old = dir .. '/' .. label
          vim.fn.writefile(lines, old, 'b')
          local argv = { 'sh', '-c', tool .. ' "$@"', 'p4diff', old, path }
          local function cleanup()
            vim.schedule(function()
              vim.fn.delete(dir, 'rf')
            end)
          end
          local mode = require('perforated.config').get().diff.external_terminal
          local exe = vim.fs.basename(vim.split(tool, '%s+')[1]):lower():gsub('%.exe$', '')
          local terminal = mode == true or (mode == 'auto' and not GUI[exe])
          if terminal then
            vim.cmd('tabnew')
            vim.fn.jobstart(
              argv,
              { term = true, cwd = cwd, env = { PWD = cwd }, on_exit = cleanup }
            )
            vim.cmd('startinsert')
          elseif require('perforated.tools').no_display() then
            cleanup()
            notify(
              'external diff: ' .. require('perforated.tools').no_display(),
              vim.log.levels.ERROR
            )
          else
            vim.system(argv, { cwd = cwd, env = { PWD = cwd }, detach = true }, function(res)
              cleanup()
              vim.schedule(function()
                local tools = require('perforated.tools')
                local code = tools.exit_code(res)
                -- Diff tools exit 1 for "files differ"; so do Tk tools (tkdiff) that can't
                -- open a window, which say so on stderr: then it's a failure.
                local err = code == 1 and tools.error_line(res.stderr, true)
                  or (code > 1 and (tools.error_line(res.stderr) or ('exited with ' .. code)))
                if err then
                  notify('external diff failed: ' .. err, vim.log.levels.ERROR)
                end
              end)
            end)
          end
        end
        if not spec then
          return launch({})
        end
        require('perforated.p4').print(ws, spec, {}, function(lines, err)
          if not lines then
            M.finish_busy()
            return notify('could not fetch ' .. spec .. ': ' .. tostring(err), vim.log.levels.ERROR)
          end
          launch(lines)
        end)
      end)
    end
  )
end

-- "Opening diff view…" for a single-file diff: shown as soon as it's asked for (the
-- identical-files check and the revision's content take a moment), closed once both sides
-- have their content, or when the request ends any other way (identical files, an error).
local busy ---@type fun()?

function M.start_busy()
  if busy then
    return
  end
  local close = require('perforated.ui.toast').busy('Opening diff view…')
  busy = close
  -- Never left up by an unexpected failure.
  vim.defer_fn(function()
    if busy == close then
      busy = nil
      close()
    end
  end, 30000)
end

function M.finish_busy()
  if busy then
    local close = busy
    busy = nil
    close()
  end
end

--- Side-by-side diff of a buffer against a depot revision, in a new tab.
---@param buf integer
---@param rev string?
---@param opts { external: boolean? }?
function M.open(buf, rev, opts)
  local st = require('perforated.buffer').get(buf)
  if not st or not st.rec then
    M.finish_busy()
    return notify('not a Perforce depot file (or status not known yet)', vim.log.levels.WARN)
  end
  local spec = M.resolve_spec(st.rec, rev)
  if spec == nil then
    M.finish_busy()
    return notify('invalid revision: ' .. tostring(rev), vim.log.levels.ERROR)
  end
  local ext = (opts and opts.external) or require('perforated.config').get().diff.tool == 'external'
  local function left_side(rec, sp)
    local have = rec.haveRev and (rec.depotFile .. '#' .. rec.haveRev)
    return sp and { spec = sp, label = sp == have and 'have' or nil }
      or { empty = 'opened for add' }
  end
  local left = left_side(st.rec, spec)
  M.start_busy()
  require('perforated.same').or_open(st.ws, left, { buf = buf }, function()
    if ext then
      return M.external(st.ws, st.path, spec)
    end
    M.pair(st.ws, left, { buf = buf }, {
      spec = spec or nil,
      path = st.path,
      left = function()
        local now = require('perforated.buffer').get(buf)
        local sp = now and now.rec and M.resolve_spec(now.rec, rev)
        return sp and left_side(now.rec, sp) or nil
      end,
    })
  end)
end

---@class perforated.DiffSide
---@field buf integer?     an existing buffer (e.g. the user's file)
---@field spec string?     a depot revision (perforated:// buffer, loaded asynchronously)
---@field empty string?    an empty placeholder (label shown in the buffer name)
---@field label string?    what the side is, for its header (default: from the spec or path)

--- Header text for a side: `{ path, what }`, e.g. `{ '//depot/a.c', '@=12 (shelved)' }`,
--- `{ 'src/a.c', '(workspace)' }`, `{ '//depot/a.c', '#3 (have)' }`.
---@param ws perforated.Workspace
---@param side perforated.DiffSide
---@return string path
---@return string what
function M.side_label(ws, side)
  local function kind(default)
    local k = side.label or default
    return k and ('(' .. k .. ')') or nil
  end
  if side.spec then
    local path, rev = side.spec:match('^(.-)([#@].*)$')
    path, rev = path or side.spec, rev or ''
    local default = rev:match('^@=') and 'shelved' or (rev == '#head' and 'head') or nil
    local k = kind(default)
    return path, k and (rev .. ' ' .. k) or rev
  end
  if side.buf then
    local name = vim.api.nvim_buf_get_name(side.buf)
    local root = ws.root
    if root and name:sub(1, #root + 1) == root .. '/' then
      name = name:sub(#root + 2)
    else
      name = vim.fn.fnamemodify(name, ':~:.')
    end
    return name, kind('workspace')
  end
  return '', kind(side.empty or 'empty')
end

--- Show a side's header in a diff window's winbar.
---@param win integer
---@param ws perforated.Workspace
---@param side perforated.DiffSide
---@param left boolean?  the left side: the change count shows in the right side's header only
function M.header(win, ws, side, left)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  local path, what = M.side_label(ws, side)
  local function esc(str)
    return (str:gsub('%%', '%%%%'))
  end
  -- (The number of changes and the cursor's goes at its right: diff/count.lua.)
  require('perforated.diff.count').attach(
    win,
    ('%%#PerforatedDiffHeader# %s %%#PerforatedDiffHeaderKind#%s%%*'):format(esc(path), esc(what)),
    { quiet = left }
  )
end

local function p4v_keys()
  return (require('perforated.config').get().keys or {}).p4v ~= false
end

--- Ctrl+1 / Ctrl+2: previous / next change (Vim's `[c` / `]c`, which keep working), in the
--- diff sides of one tab only (P4V-style keys: not with `keys.p4v = false`). Needs a terminal
--- that reports Ctrl+digit (CSI-u).
---@param tab integer
---@param buf integer
function M.change_keys(tab, buf)
  if not p4v_keys() then
    return
  end
  M.tab_key(tab, buf, '<C-1>', function()
    vim.cmd('normal! ' .. vim.v.count1 .. '[c')
  end, 'Previous change')
  M.tab_key(tab, buf, '<C-2>', function()
    vim.cmd('normal! ' .. vim.v.count1 .. ']c')
  end, 'Next change')
end

--- The lookup (`g/`, `Ctrl+G`) in a diff side, scoped to the diff tab like `q`.
---@param tab integer
---@param buf integer
---@param ws perforated.Workspace
function M.lookup_keys(tab, buf, ws)
  require('perforated.lookup').map(buf, ws, function(lhs, fn, desc)
    M.tab_key(tab, buf, lhs, fn, desc)
  end)
end

--- A diff side shows no sign column: the diff colours already mark every change, and gutter
--- signs (the plugin's hunk signs, diagnostics) would only repeat them and take width.
---@param win integer
function M.side_win(win)
  if vim.api.nvim_win_is_valid(win) then
    vim.wo[win][0].signcolumn = 'no'
  end
end

--- Drop what the plugin set on a diff window (its header, the hidden sign column) before it
--- shows another buffer or closes: Neovim remembers a window's local options per buffer, and
--- the user's file must not take them along.
---@param win integer
function M.clear_header(win)
  require('perforated.diff.count').detach(win)
  if vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_call, win, function()
      vim.cmd('set winbar< signcolumn<')
    end)
  end
end

-- Keys that act only inside one diff tab: buf → lhs → { [tab] = fn }. One buffer can be in
-- several diff tabs (or shown elsewhere), and the user's own file keeps its keys everywhere
-- else: outside a diff tab the key does what it would have done.
local scoped = {}

--- Map `lhs` in `buf` to `fn` while the current tab is `tab`. A buffer-local mapping the user
--- already has wins.
---@param tab integer
---@param buf integer
---@param lhs string
---@param fn function
---@param desc string
function M.tab_key(tab, buf, lhs, fn, desc)
  local by = scoped[buf] or {}
  if not by[lhs] then
    local mine = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg(lhs, 'n', false, true).buffer == 1
    end)
    if mine then
      return
    end
    by[lhs] = {}
    vim.keymap.set('n', lhs, function()
      local tabs = scoped[buf] and scoped[buf][lhs]
      local handler = tabs and tabs[vim.api.nvim_get_current_tabpage()]
      if handler then
        return handler()
      end
      local count = vim.v.count > 0 and tostring(vim.v.count) or ''
      vim.api.nvim_feedkeys(count .. vim.keycode(lhs), 'n', false)
    end, { buffer = buf, nowait = true, desc = desc })
  end
  scoped[buf] = by
  by[lhs][tab] = fn
end

--- Forget a tab's keys in these buffers (deleting mappings no other tab uses).
---@param tab integer
---@param bufs integer[]
function M.tab_keys_drop(tab, bufs)
  for _, b in ipairs(bufs) do
    local by = scoped[b]
    for lhs, tabs in pairs(by or {}) do
      tabs[tab] = nil
      if next(tabs) == nil then
        by[lhs] = nil
        if vim.api.nvim_buf_is_valid(b) then
          pcall(vim.keymap.del, 'n', lhs, { buffer = b })
        end
      end
    end
    if by and next(by) == nil then
      scoped[b] = nil
    end
  end
end

--- Close a diff tab; the last tab can't be closed, so there the windows go back to one.
---@param tab integer
function M.close_tab(tab)
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  if #vim.api.nvim_list_tabpages() > 1 then
    pcall(vim.cmd, 'tabclose ' .. vim.api.nvim_tabpage_get_number(tab))
  else
    pcall(vim.cmd, 'only')
  end
end

---@param ws perforated.Workspace
---@param side perforated.DiffSide
---@param snapshot perforated.Snapshot?  (see `p4.snapshot`)
---@return integer buf
local function side_buf(ws, side, snapshot)
  if side.buf then
    return side.buf
  end
  if side.spec then
    return require('perforated.uri').buffer(ws, side.spec, snapshot)
  end
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].bufhidden = 'wipe'
  pcall(vim.api.nvim_buf_set_name, b, ('perforated://null (%s)'):format(side.empty or 'empty'))
  vim.bo[b].modifiable = false
  return b
end
M.side_buf = side_buf

--- Line up the two sides of a diff. Scroll-bound windows only follow a window that scrolls
--- itself, so a side shown with a remembered position (the user's file, read further down) or
--- filled later (a revision arriving from p4) would stay out of line until the cursor went
--- there. `ref` is the side the other one follows; `place` moves both first: to the top of the
--- file (how a diff opens), or back to the views `M.place` saved. At the top, the lines only
--- the other side has above line 1 are scrolled into view.
---@param ref integer   window
---@param other integer window
---@param place 'top'|{ ref: table, other: table }|nil
function M.align(ref, other, place)
  if not (vim.api.nvim_win_is_valid(ref) and vim.api.nvim_win_is_valid(other)) then
    return
  end
  local function restore(win, view)
    pcall(vim.api.nvim_win_call, win, function()
      vim.fn.winrestview(view)
    end)
  end
  -- A revision still loading is empty: every line differs, and scroll binding would drag the
  -- other side down to line it up. It is bound once it has its text.
  for _, w in ipairs({ ref, other }) do
    local loading = vim.b[vim.api.nvim_win_get_buf(w)].perforated_loaded == false
    vim.wo[w][0].scrollbind = not loading
  end
  if type(place) == 'table' then
    restore(ref, place.ref)
    restore(other, place.other)
    return
  end
  local function sync()
    pcall(vim.api.nvim_win_call, ref, function()
      vim.cmd('syncbind')
    end)
  end
  if place == 'top' or vim.api.nvim_win_get_cursor(ref)[1] == 1 then
    local top = { lnum = 1, topline = 1, topfill = 0, col = place == 'top' and 0 or nil }
    -- Before syncbind too: it would scroll `ref` by what the other side showed until now.
    restore(ref, top)
    restore(other, top)
    sync()
    for _, w in ipairs({ ref, other }) do
      vim.api.nvim_win_call(w, function()
        top.topfill = math.min(vim.fn.diff_filler(1), vim.api.nvim_win_get_height(w) - 1)
      end)
      restore(w, top)
    end
    require('perforated.ui.scrollsync').settled()
    return
  end
  sync()
  -- The other side's cursor: the same distance below its (now aligned) top line. Cursorbind
  -- keeps them together from the next movement on.
  local offset = vim.api.nvim_win_get_cursor(ref)[1] - vim.fn.line('w0', ref)
  local line = vim.fn.line('w0', other) + offset
  local last = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(other))
  pcall(vim.api.nvim_win_set_cursor, other, { math.max(1, math.min(line, last)), 0 })
end

--- The place both sides are at, for `align`.
---@param ref integer
---@param other integer
---@return { ref: table, other: table }
function M.place(ref, other)
  return {
    ref = vim.api.nvim_win_call(ref, vim.fn.winsaveview),
    other = vim.api.nvim_win_call(other, vim.fn.winsaveview),
  }
end

--- Turn diff mode on in windows, tolerating user OptionSet autocmds that throw.
---@param wins integer[]
function M.diffthis(wins)
  local errs = {}
  for _, w in ipairs(wins) do
    local ok, err = pcall(vim.api.nvim_win_call, w, function()
      vim.cmd('diffthis')
    end)
    if not ok then
      errs[#errs + 1] = tostring(err)
    end
    -- the mouse wheel over the side that isn't current scrolls both
    require('perforated.ui.scrollsync').watch(w)
  end
  if #errs > 0 then
    local first = errs[1]:match('(E%d+:[^\n]*)') or errs[1]:match('[^\n]*')
    require('perforated.core.debug').warn('diff', 'autocmd error during diffthis: %s', errs[1])
    notify(
      'an OptionSet autocmd in your config failed during :diffthis: ' .. first,
      vim.log.levels.WARN
    )
  end
end

--- Diff mode on in the windows (`diffthis`), once none shows a revision still on its way. A
--- diff with an empty side draws the other one all added (green, unfolded) until the text
--- arrives: a flash on a fast server, a screenful of it on a slow one. Meanwhile both sides show
--- as they are (the loading one with its "Loading …" note). `after` runs when the diff comes on
--- later, unless the windows show other buffers by then (or are in diff mode already).
---@param wins integer[]
---@param after fun()?
---@return boolean now  diff mode is on now
function M.diff_when_loaded(wins, after)
  local bufs, loading = {}, {}
  for _, w in ipairs(wins) do
    local b = vim.api.nvim_win_get_buf(w)
    bufs[w] = b
    if vim.b[b].perforated_loaded == false and not vim.tbl_contains(loading, b) then
      loading[#loading + 1] = b
    end
  end
  if #loading == 0 then
    M.diffthis(wins)
    return true
  end
  local left = #loading
  for _, b in ipairs(loading) do
    require('perforated.uri').when_loaded(b, function()
      left = left - 1
      if left > 0 then
        return
      end
      for _, w in ipairs(wins) do
        if
          not vim.api.nvim_win_is_valid(w)
          or vim.api.nvim_win_get_buf(w) ~= bufs[w]
          or vim.wo[w].diff
        then
          return -- shows something else now, or closed
        end
      end
      M.diffthis(wins)
      if after then
        after()
      end
    end)
  end
  return false
end

--- Side-by-side diff of any two sides in a new tab (left: old, right: new), each with a
--- header (winbar). `q` in either side, or closing either window or the tab, closes it. Fires
--- `User PerforatedDiffOpen` / `User PerforatedDiffClose` with the tab, windows and buffers.
---@param ws perforated.Workspace
---@param left perforated.DiffSide
---@param right perforated.DiffSide
---@param info { spec: string?, path: string?, left: (fun(): perforated.DiffSide?)? }?  left: what
--- the left side is now (`<F5>`: the have revision may have moved)
---@return table data  event payload
function M.pair(ws, left, right, info)
  local rbuf = side_buf(ws, right)
  vim.cmd('tabnew')
  local scratch = vim.api.nvim_get_current_buf()
  local rwin = vim.api.nvim_get_current_win()
  require('perforated.views.base').code_win(rwin) -- the left side (vnew) copies it
  vim.api.nvim_win_set_buf(rwin, rbuf)
  if vim.api.nvim_buf_is_valid(scratch) and scratch ~= rbuf then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end
  vim.cmd('leftabove vnew')
  local lwin = vim.api.nvim_get_current_win()
  local placeholder = vim.api.nvim_get_current_buf()
  local lbuf = side_buf(ws, left)
  vim.api.nvim_win_set_buf(lwin, lbuf)
  if placeholder ~= lbuf and vim.api.nvim_buf_is_valid(placeholder) then
    pcall(vim.api.nvim_buf_delete, placeholder, { force = true })
  end
  -- (Diff mode waits for a revision still loading: see `diff_when_loaded`.)
  local function settle()
    -- :diffthis fires OptionSet: a user hook may have reset the windows' colours.
    require('perforated.diff.look').apply({ [lwin] = 'code', [rwin] = 'code' }, { rebuild = false })
    M.align(rwin, lwin)
    vim.schedule(function()
      M.align(rwin, lwin)
    end)
  end
  M.diff_when_loaded({ lwin, rwin }, settle)
  require('perforated.diff.look').apply({ [lwin] = 'code', [rwin] = 'code' })
  -- At the top of the file; in line again once the diff has been drawn (diff folds settle on
  -- the first redraw and can scroll a window).
  M.align(rwin, lwin, 'top')
  vim.schedule(function()
    M.align(rwin, lwin)
  end)

  M.header(lwin, ws, left, true)
  M.header(rwin, ws, right)
  M.side_win(lwin)
  M.side_win(rwin)

  -- "Opening diff view…" until a revision on its way from p4 has arrived.
  local loading = 0
  for _, b in ipairs({ lbuf, rbuf }) do
    if vim.b[b].perforated_loaded == false then
      loading = loading + 1
      require('perforated.uri').when_loaded(b, function()
        loading = loading - 1
        if loading == 0 then
          M.finish_busy()
        end
      end)
    end
  end
  if loading == 0 then
    M.finish_busy()
  end

  local tab = vim.api.nvim_get_current_tabpage()
  local data = {
    tab = tab,
    wins = { left = lwin, right = rwin },
    bufs = { left = lbuf, right = rbuf },
    spec = info and info.spec,
    path = info and info.path,
  }
  local function close()
    M.close_tab(tab)
  end
  -- `<F5>`: workspace files as they are on disk, shelves and `#head` read again, the have
  -- revision if it moved (`info.left`); back to the top.
  local keys
  local function refresh()
    if not (vim.api.nvim_win_is_valid(lwin) and vim.api.nvim_win_is_valid(rwin)) then
      return
    end
    for _, sd in ipairs({ left, right }) do
      if sd.buf and vim.api.nvim_buf_is_valid(sd.buf) then
        pcall(vim.cmd.checktime, sd.buf)
      end
    end
    local new = info and info.left and info.left() or left
    local from = { lbuf, rbuf }
    if not vim.deep_equal(new, left) or new.spec then
      lbuf = side_buf(ws, new)
    end
    if right.spec then
      rbuf = side_buf(ws, right)
    end
    left = new
    if lbuf ~= from[1] then
      for _, w in ipairs({ lwin, rwin }) do
        vim.api.nvim_win_call(w, function()
          vim.cmd('diffoff')
        end)
      end
      M.clear_header(lwin)
      vim.api.nvim_win_set_buf(lwin, lbuf)
      M.tab_keys_drop(tab, { from[1] })
      M.diff_when_loaded({ lwin, rwin }, settle)
      require('perforated.diff.look').apply({ [lwin] = 'code', [rwin] = 'code' })
      M.header(lwin, ws, left, true)
      M.side_win(lwin)
      data.bufs.left, data.spec = lbuf, left.spec
      keys(lbuf)
    end
    vim.api.nvim_win_call(rwin, function()
      vim.cmd('diffupdate')
    end)
    M.align(rwin, lwin, 'top')
    vim.schedule(function()
      M.align(rwin, lwin)
    end)
  end
  -- `q` in both sides, the user's file included, but only inside this tab.
  function keys(b)
    M.tab_key(tab, b, 'q', close, 'Close diff tab')
    M.tab_key(tab, b, '<F5>', refresh, 'Refresh the diff')
    M.change_keys(tab, b)
    M.lookup_keys(tab, b, ws)
  end
  keys(lbuf)
  keys(rbuf)
  -- Closing either side (or the tab) closes the whole diff: diff mode is turned off on the
  -- user's file and PerforatedDiffClose fires exactly once.
  local aug = vim.api.nvim_create_augroup('perforated.diff.' .. tab, { clear = true })
  local closed = false
  vim.api.nvim_create_autocmd('WinClosed', {
    group = aug,
    pattern = { tostring(lwin), tostring(rwin) },
    callback = function()
      if closed then
        return
      end
      closed = true
      pcall(vim.api.nvim_del_augroup_by_id, aug)
      -- Now, while both windows exist: the one being closed saves its options for its buffer.
      M.clear_header(lwin)
      M.clear_header(rwin)
      vim.schedule(function()
        M.tab_keys_drop(tab, { lbuf, rbuf })
        for _, w in ipairs({ lwin, rwin }) do
          if vim.api.nvim_win_is_valid(w) then
            pcall(vim.api.nvim_win_call, w, function()
              vim.cmd('diffoff')
            end)
          end
        end
        close()
        require('perforated.core.events').emit('DiffClose', data)
      end)
    end,
  })
  vim.api.nvim_set_current_win(rwin)
  require('perforated.core.events').emit('DiffOpen', data)
  return data
end

return M
