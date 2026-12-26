--- `perforated://` buffers: any depot revision as a read-only buffer.
---
---   perforated:////depot/path/file.c#3     revision 3
---   perforated:////depot/path/file.c#head  head revision
---   perforated:////depot/path/file.c@1234  as of changelist 1234
---   perforated:////depot/path/file.c@=1234 shelved in changelist 1234
---
--- Content loads asynchronously (never blocks); diff mode is refreshed when it arrives.

local M = {}

M.PREFIX = 'perforated://'

local waiting = {} ---@type table<integer, fun()[]>  buffer → callbacks for when it's filled
local fill -- (below: fills a revision buffer)
local notes = {} ---@type table<integer, table<integer, integer>>  loading buffer → win → its note
local note_group ---@type integer?
local first_snapshot = {} ---@type table<integer, perforated.Snapshot>  buffer → its first read's

--- Call `fn` once the buffer has its content (at once when it isn't loading).
---@param buf integer
---@param fn fun()
function M.when_loaded(buf, fn)
  if vim.b[buf].perforated_loaded ~= false then
    return fn()
  end
  waiting[buf] = waiting[buf] or {}
  table.insert(waiting[buf], fn)
end

--- "Loading …" while a revision loads: a float in the middle of each window showing the
--- buffer (the buffer itself stays empty, so nothing of it is diffed). It follows the windows
--- (shown later, resized, closed) and goes when the content (or the failure) arrives.

local function close_note(f)
  if vim.api.nvim_win_is_valid(f) then
    pcall(vim.api.nvim_win_close, f, true)
  end
end

--- A note's colours follow the window under it: in a diff with the plugin's palette, the
--- look's note namespace (a float doesn't share its window's namespace; 'winhighlight' targets
--- resolve in the global one, so it can't help there); else PerforatedLoading.
---@param f integer the note
---@param win integer the window under it
local function style_note(f, win)
  local look = package.loaded['perforated.diff.look']
  local ns = look and look.note_ns(win)
  if ns then
    vim.wo[f].winhighlight = ''
    vim.api.nvim_win_set_hl_ns(f, ns)
  else
    vim.api.nvim_win_set_hl_ns(f, 0)
    vim.wo[f].winhighlight = 'Normal:PerforatedLoading'
  end
end

--- Open, move or close the notes of a loading buffer to match the windows that show it.
---@param buf integer
local function place_notes(buf)
  local mine = notes[buf]
  if not mine then
    return
  end
  local showing = {}
  if vim.api.nvim_buf_is_valid(buf) and vim.b[buf].perforated_loaded == false then
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      if vim.api.nvim_win_get_config(win).relative == '' then
        showing[win] = true
      end
    end
  end
  for win, f in pairs(mine) do
    if not showing[win] or not vim.api.nvim_win_is_valid(f) then
      close_note(f)
      mine[win] = nil
    end
  end
  if
    next(showing) == nil
    and not (vim.api.nvim_buf_is_valid(buf) and vim.b[buf].perforated_loaded == false)
  then
    notes[buf] = nil
    return
  end
  local text = (' Loading %s … '):format(vim.b[buf].perforated_spec or '')
  for win in pairs(showing) do
    local w, h = vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
    local width = math.max(1, math.min(vim.fn.strdisplaywidth(text), w))
    local top = (vim.fn.getwininfo(win)[1] or {}).winbar or 0 -- a float's row 0 is the winbar's
    local cfg = {
      relative = 'win',
      win = win,
      row = top + math.max(0, math.floor((h - 1) / 2)),
      col = math.max(0, math.floor((w - width) / 2)),
      width = width,
      height = 1,
    }
    if mine[win] then
      vim.api.nvim_win_set_config(mine[win], cfg)
    else
      local nb = vim.api.nvim_create_buf(false, true)
      vim.bo[nb].bufhidden = 'wipe'
      vim.api.nvim_buf_set_lines(nb, 0, -1, false, { text })
      cfg.focusable, cfg.style, cfg.noautocmd, cfg.zindex = false, 'minimal', true, 40
      mine[win] = vim.api.nvim_open_win(nb, false, cfg)
    end
    style_note(mine[win], win)
  end
end

local function place_all()
  for buf in pairs(notes) do
    place_notes(buf)
  end
end

--- Restyle every note to match its window (the diff look was applied after it opened).
function M.restyle_notes()
  for _, mine in pairs(notes) do
    for win, f in pairs(mine) do
      if vim.api.nvim_win_is_valid(f) then
        style_note(f, win)
      end
    end
  end
end

---@param buf integer
local function start_notes(buf)
  notes[buf] = notes[buf] or {}
  if not note_group then
    note_group = vim.api.nvim_create_augroup('perforated.uri.loading', { clear = true })
    vim.api.nvim_create_autocmd({ 'BufWinEnter', 'WinResized', 'WinClosed', 'BufWipeout' }, {
      group = note_group,
      callback = function()
        if next(notes) then
          vim.schedule(place_all) -- (after the window settles: WinClosed's is still there)
        end
      end,
    })
  end
  place_notes(buf)
  vim.schedule(function()
    place_notes(buf) -- a window opened right after the read started
  end)
end

---@param spec string
---@return string
function M.name(spec)
  return M.PREFIX .. spec
end

---@param name string
---@return string? spec
function M.parse(name)
  local spec = name:match('^perforated://(//.+)$')
  return spec
end

--- Whether a spec always names the same content. Only numbered revisions do: a shelf (`@=N`)
--- is replaced by every re-shelve, and `#head`, labels and dates move.
---@param spec string
---@return boolean
function M.immutable(spec)
  return spec:match('#%d+$') ~= nil
end

--- Create (or reuse) the buffer for a spec, bound to a workspace. Loading starts immediately.
---
--- Loads the content directly rather than relying on BufReadCmd: autocmds don't fire from
--- inside another autocmd (unless it is `nested`), so a `bufload` from e.g. a CursorMoved
--- handler would otherwise produce an empty buffer.
---
--- Revision buffers outlive the views that show them (`bufhidden=hide`), so a reused buffer of
--- a mutable spec is read again: its old content stays until the new content arrives. With a
--- `snapshot` (see `p4.snapshot`) it is read from there once printed, and not at all while it
--- holds what that snapshot gave it.
---@param ws perforated.Workspace
---@param spec string
---@param snapshot perforated.Snapshot?
---@return integer buf
function M.buffer(ws, spec, snapshot)
  local name = M.name(spec)
  local buf = vim.fn.bufadd(name)
  vim.b[buf].perforated_ws = ws.key
  local reuse = vim.api.nvim_buf_is_loaded(buf)
  if not reuse then
    first_snapshot[buf] = snapshot -- for the BufReadCmd that bufload runs
    vim.fn.bufload(buf)
    first_snapshot[buf] = nil
  end
  if vim.b[buf].perforated_spec ~= spec then
    M.read(buf, { snapshot = snapshot }) -- BufReadCmd didn't run (nested autocmd) or an earlier load was lost
  elseif reuse and not M.immutable(spec) then
    if not (snapshot and vim.b[buf].perforated_snapshot == snapshot.id) then
      M.read(buf, { keep = true, snapshot = snapshot })
    end
  end
  return buf
end

--- BufReadCmd handler.
---@param buf integer
---@param opts? { keep: boolean?, snapshot: perforated.Snapshot? }  keep: the current content until the new content arrives
function M.read(buf, opts)
  local spec = M.parse(vim.api.nvim_buf_get_name(buf))
  if not spec then
    return
  end
  -- The lookup (`g/`, `Ctrl+G`) in every revision buffer, however it was opened.
  if not vim.b[buf].perforated_lookup then
    vim.b[buf].perforated_lookup = true
    require('perforated.lookup').map(buf, function()
      local wsmod = require('perforated.core.workspace')
      return wsmod.get(vim.b[buf].perforated_ws) or wsmod.connection()
    end)
  end
  local keep = opts and opts.keep and vim.b[buf].perforated_loaded
  -- Reads can overlap (a re-read while the first is in flight): only the newest one fills.
  local gen = (vim.b[buf].perforated_read_gen or 0) + 1
  vim.b[buf].perforated_read_gen = gen
  vim.b[buf].perforated_spec = spec
  local snapshot = opts and opts.snapshot or first_snapshot[buf]
  if keep then
    return M._fetch(buf, spec, gen, snapshot)
  end
  vim.b[buf].perforated_loaded = false
  local wsmod = require('perforated.core.workspace')
  -- Workspace: set by whoever created the buffer, else the buffer the user came from, else
  -- cwd's workspace, else a plain connection.
  local key = vim.b[buf].perforated_ws
  local alt = vim.fn.bufnr('#')
  local ws = (key and wsmod.get(key))
    or (alt > 0 and wsmod.for_buf(alt))
    or wsmod.current()
    or wsmod.connection()
  vim.b[buf].perforated_ws = ws.key

  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].swapfile = false
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].readonly = false -- a re-read: filling a 'readonly' buffer warns (W10)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {}) -- ("Loading …" floats over it)
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  local path = spec:gsub('[#@].*$', '')
  local ft = vim.filetype.match({ filename = path })
  if ft then
    vim.bo[buf].filetype = ft
  end
  -- Known already (prefetched, cached): filled now, before anything draws it empty. A diff
  -- drawn with an empty side shows the other one all added for a moment: a flash.
  local known = require('perforated.p4').cached(ws, spec, snapshot)
  if known then
    return fill(buf, known, nil, spec, snapshot)
  end
  start_notes(buf)
  M._fetch(buf, spec, gen, snapshot)
end

--- Fill a revision buffer with its content (or the failure), and bring the diffs it is in up
--- to date.
---@param buf integer
---@param lines string[]?
---@param err string?
---@param spec string
---@param snapshot perforated.Snapshot?
function fill(buf, lines, err, spec, snapshot)
  -- 'readonly' off while filling it: changing a readonly buffer warns (W10).
  vim.bo[buf].readonly = false
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(
    buf,
    0,
    -1,
    false,
    lines or { ('[perforated] could not load %s: %s'):format(spec, tostring(err)) }
  )
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.bo[buf].modified = false
  vim.b[buf].perforated_loaded = true
  place_notes(buf) -- the "Loading …" notes go
  -- (a failed read isn't in the snapshot: the next show asks again)
  vim.b[buf].perforated_snapshot = lines and snapshot and snapshot.id or nil
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.wo[win].diff then
      vim.api.nvim_win_call(win, function()
        vim.cmd('diffupdate')
      end)
      -- It was empty when the diff opened: line it up with the other side now.
      for _, other in ipairs(vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win))) do
        if other ~= win and vim.wo[other].diff then
          local dv = require('perforated.diff.view')
          dv.align(other, win)
          -- Again once drawn: the new content's diff (filler lines, folds) settles on the
          -- first redraw and can leave the sides out of line.
          vim.schedule(function()
            dv.align(other, win) -- (does nothing if one has closed meanwhile)
          end)
          break
        end
      end
    end
  end
  local fns = waiting[buf] or {}
  waiting[buf] = nil
  for _, fn in ipairs(fns) do
    fn()
  end
end

---@param buf integer
---@param spec string
---@param gen integer
---@param snapshot perforated.Snapshot?
function M._fetch(buf, spec, gen, snapshot)
  local wsmod = require('perforated.core.workspace')
  local ws = wsmod.get(vim.b[buf].perforated_ws) or wsmod.connection()
  local t0 = vim.uv.hrtime()
  require('perforated.p4').print(ws, spec, { snapshot = snapshot }, function(lines, err)
    if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].perforated_read_gen ~= gen then
      return
    end
    require('perforated.core.debug').log(
      lines and 'debug' or 'warn',
      'uri',
      '%s: %s in %.0fms',
      spec,
      lines and (#lines .. ' lines') or ('failed: ' .. tostring(err)),
      (vim.uv.hrtime() - t0) / 1e6
    )
    fill(buf, lines, err, spec, snapshot)
  end)
end

return M
