--- Shared scaffolding for tree views (describe, history): the window (tab or float), the
--- standard navigation actions, the key footer and `filetype` after the first paint.

local keys = require('perforated.ui.keys')

local M = {}

local function scratch(buf, name)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, name)
end

local function win_opts(win)
  vim.wo[win][0].cursorline, vim.wo[win][0].number, vim.wo[win][0].relativenumber =
    true, false, false
  vim.wo[win][0].signcolumn, vim.wo[win][0].wrap, vim.wo[win][0].foldcolumn = 'no', false, '0'
end

--- A window that shows code (a file, a revision, a diff side) follows the user's global
--- line-number settings. New tabs and splits copy the options of the window they were opened
--- from, which is often a plugin view with line numbers off.
---@param win integer
function M.code_win(win)
  if vim.api.nvim_win_is_valid(win) then
    vim.wo[win][0].number, vim.wo[win][0].relativenumber = vim.go.number, vim.go.relativenumber
  end
end

--- A view buffer in a new tab.
---@param name string
---@return integer buf, integer win
function M.tab(name)
  vim.cmd('tabnew')
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  scratch(buf, name)
  win_opts(win)
  return buf, win
end

--- A view buffer in a centred float.
---@param name string
---@param title string
---@param size { width: number, height: number }?  fractions of the editor
---@return integer buf, integer win
function M.float(name, title, size)
  size = size or { width = 0.8, height = 0.6 }
  local buf = vim.api.nvim_create_buf(false, true)
  scratch(buf, name)
  local width = math.max(40, math.floor(vim.o.columns * size.width))
  local height = math.max(5, math.floor(vim.o.lines * size.height))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    border = 'rounded',
    title = ' ' .. title .. ' ',
    title_pos = 'left',
  })
  vim.wo[win][0].winhighlight = 'NormalFloat:PerforatedFloat,FloatBorder:PerforatedFloatBorder'
  require('perforated.ui.stack').register(win)
  win_opts(win)
  return buf, win
end

--- `<CR>`, the same in every tree view: a row whose kind is in `run` runs that action (a
--- "… more" row loads more, a describe diff line opens its file), a row with children opens or
--- closes, any other row opens the action menu. Give `<CR>` to no other action in a view that
--- has this one: name the action in `run` instead, so `?` lists `<CR>` once.
---@param view table  { tree, actions }
---@param run table<string, string>?  node kind → id of the action `<CR>` runs on it
---@return perforated.Action
function M.enter(view, run)
  run = run or {}
  return {
    id = 'enter',
    desc = 'Expand / collapse, else the action menu',
    keys = { '<CR>' },
    nomenu = true,
    run = function(_, ctx)
      local node = ctx.node
      if node and run[node.kind] then
        for _, a in ipairs(view.actions or {}) do
          if a.id == run[node.kind] then
            return keys.dispatch(a, view, nil, '<CR>')
          end
        end
      end
      if node and node.children then
        return view.tree:toggle(node)
      end
      keys.menu(view.actions, view)
    end,
  }
end

--- Standard navigation actions (fold, `<CR>`, refresh, close, help, menu).
---@param view table  { tree, actions, close?, refresh? }
---@param title string
---@param opts { run: table<string, string>? }?  `<CR>` on these node kinds runs that action
---@return perforated.Action[]
function M.nav(view, title, opts)
  opts = opts or {}
  return {
    require('perforated.lookup').action(function()
      return view.ws
    end),
    {
      id = 'expand',
      desc = 'Expand / toggle',
      keys = { 'l', '<Tab>' },
      nomenu = true,
      run = function(_, ctx)
        if ctx.node and ctx.node.children then
          view.tree:toggle(ctx.node)
        end
      end,
    },
    {
      id = 'collapse',
      desc = 'Collapse',
      keys = { 'h', '<S-Tab>' },
      nomenu = true,
      run = function()
        view.tree:collapse_at_cursor()
      end,
    },
    M.enter(view, opts.run),
    {
      id = 'refresh',
      desc = 'Refresh',
      keys = { '<F5>' }, -- P4V's refresh key, as in every view (`gr` is "revert if unchanged")
      nomenu = true,
      run = function()
        if view.refresh then
          view.refresh()
        end
      end,
    },
    {
      id = 'close',
      desc = 'Close',
      keys = { 'q' },
      p4v = { '<C-w>' },
      nomenu = true,
      run = function()
        M.close(view)
      end,
    },
    {
      id = 'help',
      desc = 'Help',
      keys = { '?' },
      nomenu = true,
      run = function()
        keys.help(view.actions, title)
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

--- Normal (non-floating) windows of a tab page, or of every tab page. Footers and message
--- pop-ups are floats: a window isn't "the last one" just because a float is open next to it.
---@param tab integer?
---@return integer
function M.normal_wins(tab)
  local n = 0
  for _, w in ipairs(tab and vim.api.nvim_tabpage_list_wins(tab) or vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative == '' then
      n = n + 1
    end
  end
  return n
end

--- Is this window a diff side (diff mode on)? A file opened there would be shown as a diff
--- against the other side, and the diff tab would lose its own file.
---@param win integer
---@return boolean
function M.is_diff_win(win)
  return vim.api.nvim_win_is_valid(win) and vim.wo[win].diff
end

--- The window a view opens a file in: `origin` (the window the view was opened from), else
--- another file window of its tab; never a float, a plugin view or a diff side. nil: none
--- (the caller opens a tab).
---@param origin integer?
---@return integer?
function M.file_win(origin)
  if not (origin and vim.api.nvim_win_is_valid(origin)) then
    return nil
  end
  local tab = vim.api.nvim_win_get_tabpage(origin)
  for _, w in ipairs(vim.list_extend({ origin }, vim.api.nvim_tabpage_list_wins(tab))) do
    if
      vim.api.nvim_win_get_config(w).relative == ''
      and vim.bo[vim.api.nvim_win_get_buf(w)].buftype == ''
      and not M.is_diff_win(w)
    then
      return w
    end
  end
end

--- Close a view's window (its tab when it has one of its own).
---@param view table
function M.close(view)
  if not vim.api.nvim_win_is_valid(view.win) then
    return
  end
  if vim.api.nvim_win_get_config(view.win).relative ~= '' then
    return vim.api.nvim_win_close(view.win, true)
  end
  local tab = vim.api.nvim_win_get_tabpage(view.win)
  if M.normal_wins(tab) == 1 then
    if #vim.api.nvim_list_tabpages() > 1 then
      return vim.cmd('tabclose ' .. vim.api.nvim_tabpage_get_number(tab))
    end
    -- The last window of the last tab can't close (E444): show an empty buffer instead.
    return vim.api.nvim_win_call(view.win, function()
      vim.cmd('enew')
    end)
  end
  vim.api.nvim_win_close(view.win, true)
end

--- Pop-ups close on `<Esc>` too, not only `q`: map it while the view is in a float, and
--- remove it when the same buffer is shown in a tab or split (where `<Esc>` keeps its usual
--- meaning). Outside the action registry, so `?` and the menu don't list it twice.
---@param buf integer
---@param win integer
---@param close fun()
function M.esc_closes(buf, win, close)
  if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= '' then
    vim.keymap.set('n', '<Esc>', close, { buffer = buf, nowait = true, desc = 'perforated: Close' })
  else
    pcall(vim.keymap.del, 'n', '<Esc>', { buffer = buf })
  end
end

--- Install keys and the footer (a float footer uses the window's own border footer).
---@param view table  { buf, win, tree, actions }
function M.finish(view)
  vim.b[view.buf].perforated_ws = view.ws.key
  keys.attach(view.buf, view.actions, view)
  local float = vim.api.nvim_win_get_config(view.win).relative ~= ''
  local footer = not float and require('perforated.ui.footer').attach(view.win) or nil
  M.esc_closes(view.buf, view.win, function()
    M.close(view)
  end)
  local function update()
    local chunks = keys.footer(view.actions, view.tree:node_at())
    if footer then
      footer:set(chunks)
    elseif vim.api.nvim_win_is_valid(view.win) then
      pcall(vim.api.nvim_win_set_config, view.win, { footer = chunks, footer_pos = 'right' })
    end
  end
  view.update_footer = update
  vim.api.nvim_create_autocmd('CursorMoved', { buffer = view.buf, callback = update })
  update()
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(view.buf) then
      vim.bo[view.buf].filetype = 'perforated'
    end
  end)
end

--- `p4` date (epoch seconds, or "YYYY/MM/DD hh:mm:ss" from `annotate -u`) → "YYYY-MM-DD".
---@param t string|number|nil
---@return string
function M.date(t)
  local n = tonumber(t)
  if n then
    return os.date('%Y-%m-%d', n) --[[@as string]]
  end
  local y, m, d = tostring(t or ''):match('^(%d+)/(%d+)/(%d+)')
  return y and (y .. '-' .. m .. '-' .. d) or ''
end

---@param s string?
---@return string
function M.first_line(s)
  return vim.trim((s or ''):match('[^\n]*') or '')
end

--- Map a buffer line to the base line it came from, given the buffer's hunks against the base
--- (nil: the line was added or changed locally).
---@param hunks perforated.Hunk[]
---@param lnum integer
---@return integer?
function M.base_line(hunks, lnum)
  local delta = 0
  for _, h in ipairs(hunks) do
    if h.b_count > 0 then
      if lnum >= h.b_start and lnum < h.b_start + h.b_count then
        return nil
      end
      if lnum >= h.b_start + h.b_count then
        delta = delta + h.a_count - h.b_count
      end
    elseif lnum > h.b_start then
      delta = delta + h.a_count
    end
  end
  return lnum + delta
end

--- `base_line` for every line 1..n in one sweep (hunks are sorted and don't overlap): O(n +
--- hunks) instead of O(n × hunks). `false` marks a line added or changed locally.
---@param hunks perforated.Hunk[]
---@param n integer
---@return (integer|false)[]
function M.base_map(hunks, n)
  local out, delta, k = {}, 0, 1
  local h = hunks[1]
  for l = 1, n do
    -- Hunks that end at or before l shift it; a pure deletion shifts the lines after it.
    while h and l >= h.b_start + math.max(h.b_count, 1) do
      delta = delta + h.a_count - h.b_count
      k = k + 1
      h = hunks[k]
    end
    if h and h.b_count > 0 and l >= h.b_start then
      out[l] = false
    else
      out[l] = l + delta
    end
  end
  return out
end

return M
