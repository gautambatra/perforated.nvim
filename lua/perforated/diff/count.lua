--- The number of changes in a diff, and which one the cursor is on, at the right of the diff's
--- right side's header (winbar): `change 2 of 5`, `after change 2 of 5`, `5 changes`,
--- `no changes`.
---
--- Changes are counted as Neovim's diff shows them, the stops of `]c`: a run of changed lines
--- (DiffAdd/DiffChange/DiffText), or a line with filler lines above it (lines only the other
--- side has); lines only the other side has after the last line are a change at the last line.
---
--- The count is taken again after Neovim updates the diff (`DiffUpdated`: opened, a revision
--- arrived, an edit, `<F5>`), spaced out while typing; moving the cursor only looks the line up
--- among the changes found. It shows what the side with the cursor says.

local M = {}

local group ---@type integer?
local pending = {} ---@type table<integer, boolean>  tabs with a count queued

--- Changes in a diff window: their first and last lines. Where they start is what `]c` says
--- (run in the window, its view and the sides' binding left as they were), so the cost is the
--- number of changes and their lines, not the file's length.
---@param win integer
---@return { [1]: integer, [2]: integer }[]
function M.blocks(win)
  return vim.api.nvim_win_call(win, function()
    local n = vim.api.nvim_buf_line_count(0)
    local function changed(l)
      return vim.fn.diff_hlID(l, 1) ~= 0
    end
    local starts = {}
    if n > 0 and (changed(1) or vim.fn.diff_filler(1) > 0) then
      starts[1] = 1
    end
    -- `]c` from line 1, the other side not following (bound windows follow the cursor).
    local view = vim.fn.winsaveview()
    local cb, sb = vim.wo.cursorbind, vim.wo.scrollbind
    vim.cmd('noautocmd setlocal nocursorbind noscrollbind')
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    local last = 1
    while true do
      pcall(vim.cmd, 'keepjumps normal! ]c')
      local l = vim.fn.line('.')
      if l <= last then
        break
      end
      starts[#starts + 1], last = l, l
    end
    vim.fn.winrestview(view)
    vim.cmd(
      ('noautocmd setlocal %scursorbind %sscrollbind'):format(cb and '' or 'no', sb and '' or 'no')
    )
    -- Where each ends: its changed lines, up to the next one.
    local out = {}
    for i, l in ipairs(starts) do
      local e = l
      if changed(l) then
        local stop = starts[i + 1] or (n + 1)
        while e + 1 < stop and changed(e + 1) do
          e = e + 1
        end
      end
      out[i] = { l, e }
    end
    -- Lines only the other side has, after the last line: a change at the last line.
    if n > 0 and vim.fn.diff_filler(n + 1) > 0 and not (out[#out] and out[#out][2] >= n) then
      out[#out + 1] = { n, n }
    end
    return out
  end)
end

--- The label for a cursor line.
---@param blocks { [1]: integer, [2]: integer }[]
---@param line integer
---@return string
function M.label(blocks, line)
  local n = #blocks
  if n == 0 then
    return 'no changes'
  end
  -- The last change starting at or above the line (binary search).
  local lo, hi = 1, n
  local k = 0
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if blocks[mid][1] <= line then
      k, lo = mid, mid + 1
    else
      hi = mid - 1
    end
  end
  if k > 0 and line <= blocks[k][2] then
    return ('change %d of %d'):format(k, n)
  elseif k > 0 then
    return ('after change %d of %d'):format(k, n)
  end
  return n == 1 and '1 change' or ('%d changes'):format(n)
end

--- Show the label in the window's header (not in a quiet side's).
---@param win integer
local function show(win)
  local base = vim.w[win].perforated_count_base
  local blocks = vim.w[win].perforated_count_blocks
  if not base or not blocks or vim.w[win].perforated_count_quiet then
    return
  end
  -- The label of the side with the cursor: cursor binding keeps the sides at the same place,
  -- but they number it differently where one has lines the other hasn't (added after the last
  -- line: the change is at a line of one side, below the other's last line).
  local ref = win
  local cur = vim.api.nvim_get_current_win()
  if
    cur ~= win
    and vim.w[cur].perforated_count_blocks
    and vim.wo[cur].diff
    and vim.api.nvim_win_get_tabpage(cur) == vim.api.nvim_win_get_tabpage(win)
  then
    ref = cur
  end
  local text = M.label(vim.w[ref].perforated_count_blocks, vim.api.nvim_win_get_cursor(ref)[1])
  if vim.w[win].perforated_count_text == text then
    return
  end
  vim.w[win].perforated_count_text = text
  vim.wo[win][0].winbar = base .. '%=%#PerforatedDiffHeaderKind#' .. text .. ' %*'
end

--- Count again in every counted window of the tab.
---@param tab integer
function M.update(tab)
  pending[tab] = nil
  if not vim.api.nvim_tabpage_is_valid(tab) then
    return
  end
  -- Every side counted first: a side shows the label of the one with the cursor.
  local wins = vim.tbl_filter(function(w)
    return vim.w[w].perforated_count_base ~= nil and vim.wo[w].diff
  end, vim.api.nvim_tabpage_list_wins(tab))
  for _, w in ipairs(wins) do
    vim.w[w].perforated_count_blocks = M.blocks(w)
    vim.w[w].perforated_count_text = nil
  end
  for _, w in ipairs(wins) do
    show(w)
  end
end

--- Queue a count for the tab (several updates in a burst: one count).
---@param tab integer
---@param delay integer?  ms
local function queue(tab, delay)
  if pending[tab] then
    return
  end
  pending[tab] = true
  vim.defer_fn(function()
    M.update(tab)
  end, delay or 0)
end

--- The positions again (the cursor moved; cursor binding moves the other side too).
local function moved()
  local tab = vim.api.nvim_get_current_tabpage()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.w[w].perforated_count_blocks then
      show(w)
    end
  end
end

local function setup()
  if group then
    return
  end
  group = vim.api.nvim_create_augroup('perforated.diff.count', { clear = true })
  vim.api.nvim_create_autocmd('DiffUpdated', {
    group = group,
    callback = function()
      local tab = vim.api.nvim_get_current_tabpage()
      -- While typing: once it pauses (Insert mode updates the diff on every change).
      queue(tab, vim.fn.mode():match('^i') and 300 or 0)
    end,
  })
  -- (WinEnter: the other side's line numbers now give the label.)
  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'WinEnter' }, {
    group = group,
    callback = function()
      if vim.w.perforated_count_blocks then
        vim.schedule(moved)
      end
    end,
  })
end

--- Count the changes of a diff window whose header is `base` (a winbar). `opts.quiet`: counted
--- (the label follows the cursor in it too) but shown in the other side's header only: the
--- sides move together, so one count is enough.
---@param win integer
---@param base string
---@param opts { quiet: boolean? }?
function M.attach(win, base, opts)
  if not vim.api.nvim_win_is_valid(win) then
    return
  end
  setup()
  vim.w[win].perforated_count_base = base
  vim.w[win].perforated_count_quiet = opts and opts.quiet or nil
  vim.w[win].perforated_count_blocks = nil
  vim.w[win].perforated_count_text = nil
  vim.wo[win][0].winbar = base
  queue(vim.api.nvim_win_get_tabpage(win))
end

--- Stop counting in a window (its header is going).
---@param win integer
function M.detach(win)
  if vim.api.nvim_win_is_valid(win) then
    vim.w[win].perforated_count_base = nil
    vim.w[win].perforated_count_quiet = nil
    vim.w[win].perforated_count_blocks = nil
    vim.w[win].perforated_count_text = nil
  end
end

return M
