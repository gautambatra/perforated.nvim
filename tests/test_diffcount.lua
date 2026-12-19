-- The number of changes in a diff and the cursor's, in the diff header (diff/count.lua).
local H = require('tests.helpers')
local T = MiniTest.new_set()

local child

T['diff count'] = MiniTest.new_set({
  hooks = {
    pre_case = function()
      child = H.child({})
      child.o.lines, child.o.columns = 40, 160
      -- left: 100 lines. right: line 1 deleted, lines 30 and 60-61 changed, two lines added
      -- at the end. In right's line numbers: changes at 1 (filler above), 29, 59-60, 100-101.
      child.lua([[
        local function buf(lines)
          local b = vim.api.nvim_create_buf(false, true)
          vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
          return b
        end
        local a, b = {}, {}
        for i = 1, 100 do
          a[i] = 'line ' .. i
        end
        for i = 2, 100 do
          b[#b + 1] = (i == 30 or i == 60 or i == 61) and ('changed ' .. i) or ('line ' .. i)
        end
        vim.list_extend(b, { 'added 1', 'added 2' })
        vim.api.nvim_win_set_buf(0, buf(a))
        _G.left = vim.api.nvim_get_current_win()
        vim.cmd('diffthis')
        vim.cmd('rightbelow vsplit')
        _G.right = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_buf(_G.right, buf(b))
        vim.cmd('diffthis')
        _G.count = require('perforated.diff.count')
      ]])
    end,
    post_case = function()
      child.stop()
    end,
  },
})

local function blocks(win)
  return child.lua_get(('_G.count.blocks(_G.%s)'):format(win))
end

T['diff count']['changes are the stops of ]c, folds closed or not'] = function()
  -- counting leaves both sides where they were (the left one is bound to the right one)
  child.lua([[
    vim.cmd('windo normal! zR')
    vim.api.nvim_set_current_win(_G.right)
    vim.api.nvim_win_set_cursor(_G.right, { 45, 0 })
    vim.cmd('normal! zt')
    vim.cmd('redraw')
  ]])
  local where =
    [[{ vim.api.nvim_win_get_cursor(_G.left)[1], vim.api.nvim_win_get_cursor(_G.right)[1],
    vim.fn.line('w0', _G.left), vim.fn.line('w0', _G.right) }]]
  local before = child.lua_get(where)
  H.eq(blocks('right'), { { 1, 1 }, { 29, 29 }, { 59, 60 }, { 100, 101 } })
  child.cmd('redraw')
  H.eq(child.lua_get(where), before)
  child.cmd('windo normal! zM')
  H.eq(blocks('right'), { { 1, 1 }, { 29, 29 }, { 59, 60 }, { 100, 101 } })
  H.eq(#blocks('left'), 4)
  -- ]c stops at the same lines
  child.lua([[vim.api.nvim_win_set_cursor(_G.right, { 1, 0 })]])
  local stops = {}
  for _ = 1, 4 do
    child.cmd('normal! ]c')
    stops[#stops + 1] = child.fn.line('.')
  end
  H.eq(stops, { 29, 59, 100, 100 })
  -- the same with every fold open, and with folding off
  child.cmd('windo normal! zR')
  H.eq(blocks('right'), { { 1, 1 }, { 29, 29 }, { 59, 60 }, { 100, 101 } })
  child.cmd('windo setlocal foldmethod=manual nofoldenable')
  H.eq(blocks('right'), { { 1, 1 }, { 29, 29 }, { 59, 60 }, { 100, 101 } })
end

T['diff count']['the label for each cursor line'] = function()
  local function label(line)
    return child.lua_get(('_G.count.label(_G.count.blocks(_G.right), %d)'):format(line))
  end
  H.eq(label(1), 'change 1 of 4')
  H.eq(label(2), 'after change 1 of 4')
  H.eq(label(29), 'change 2 of 4')
  H.eq(label(60), 'change 3 of 4')
  H.eq(label(61), 'after change 3 of 4')
  H.eq(label(101), 'change 4 of 4')
  H.eq(child.lua_get([[_G.count.label({ { 5, 6 } }, 2)]]), '1 change')
  H.eq(child.lua_get([[_G.count.label({ { 5, 6 }, { 9, 9 } }, 2)]]), '2 changes')
  H.eq(child.lua_get([[_G.count.label({}, 2)]]), 'no changes')
end

T['diff count']['the right header counts; the label follows the cursor in either side'] = function()
  child.lua([[
    _G.count.attach(_G.left, ' left', { quiet = true })
    _G.count.attach(_G.right, ' right')
  ]])
  local function bars()
    return child.lua_get([[{ vim.wo[_G.left].winbar, vim.wo[_G.right].winbar }]])
  end
  local function shows(text)
    H.eq(
      H.wait(
        child,
        ([[vim.wo[_G.right].winbar == ' right%%=%%#PerforatedDiffHeaderKind#' .. %q .. ' %%*']]):format(
          text
        ),
        2000
      ),
      true,
      vim.inspect(bars())
    )
    H.eq(bars()[1], ' left') -- one count: the left header has none
  end
  -- right side current, at its line 1: on the deletion
  child.lua([[vim.api.nvim_set_current_win(_G.right); vim.api.nvim_win_set_cursor(0, { 1, 0 })]])
  shows('change 1 of 4')
  child.type_keys(']c')
  shows('change 2 of 4')
  child.type_keys('j')
  shows('after change 2 of 4')
  -- an edit adds a change (Insert mode: once typing pauses)
  child.type_keys('ggjjjjI', 'new ', '<Esc>')
  shows('change 2 of 5')
  child.type_keys('u')
  shows('after change 1 of 4')
  -- The cursor in the left side: its line numbers give the label. Its last line (100) is
  -- where the right side's two added lines (100-101) are shown: on change 4 from the left;
  -- from the right, line 99 (the same place) is after change 3.
  child.lua([[vim.api.nvim_set_current_win(_G.left); vim.api.nvim_win_set_cursor(0, { 100, 0 })]])
  shows('change 4 of 4')
  child.lua([[vim.api.nvim_set_current_win(_G.right)]])
  shows('after change 3 of 4')
  child.lua([[vim.api.nvim_set_current_win(_G.left)]])
  shows('change 4 of 4')
  -- a header that goes stops counting
  child.lua([[_G.count.detach(_G.right); vim.wo[_G.right].winbar = 'mine']])
  child.type_keys('gg')
  vim.uv.sleep(100)
  H.eq(bars(), { ' left', 'mine' })
end

return T
