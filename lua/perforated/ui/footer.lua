--- Always-visible key footer at the bottom of a view window. A one-line, non-focusable float
--- anchored to the window (per-window statuslines are hidden with `laststatus=3`), updated as
--- the cursor moves.

local M = {}

local ns = vim.api.nvim_create_namespace('perforated.footer')

---@class perforated.Footer
---@field win integer        the view window
---@field fwin integer?      the footer float
---@field fbuf integer
local Footer = {}
Footer.__index = Footer

--- A buffer for the float (wiped with it: `:only` closes floats too, `place` makes another).
local function new_buf()
  local fbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[fbuf].bufhidden = 'wipe'
  return fbuf
end

---@param win integer
---@return perforated.Footer
function M.attach(win)
  local self = setmetatable({ win = win, fbuf = new_buf() }, Footer)
  local group = vim.api.nvim_create_augroup('perforated.footer.' .. win, { clear = true })
  vim.api.nvim_create_autocmd({ 'WinResized', 'VimResized' }, {
    group = group,
    callback = function()
      self:place()
    end,
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(ev)
      local closed = tonumber(ev.match)
      if closed == win then
        self:detach()
      elseif closed and closed == self.fwin then
        -- Closed by something else (`:only`, `<C-w>o`, a "close all floats" key): back once
        -- the closing is over, while the view window stays.
        self.fwin = nil
        vim.schedule(function()
          if self.group and self:alive() then
            self:place()
          end
        end)
      end
    end,
  })
  -- Hide while another tab is shown; floats belong to one tab anyway, but re-place on return.
  vim.api.nvim_create_autocmd('TabEnter', {
    group = group,
    callback = function()
      self:place()
    end,
  })
  self.group = group
  return self
end

--- Write the last content into the float's buffer.
function Footer:fill()
  local c = self.content
  if not c then
    return
  end
  vim.api.nvim_buf_set_lines(self.fbuf, 0, -1, false, { c.text })
  vim.api.nvim_buf_clear_namespace(self.fbuf, ns, 0, -1)
  for _, m in ipairs(c.marks) do
    vim.api.nvim_buf_set_extmark(self.fbuf, ns, 0, m[1], { end_col = m[2], hl_group = m[3] })
  end
end

function Footer:place()
  if not self:alive() then
    return self:detach()
  end
  if not vim.api.nvim_buf_is_valid(self.fbuf) then
    self.fbuf = new_buf()
    self:fill()
  end
  local width = vim.api.nvim_win_get_width(self.win)
  local height = vim.api.nvim_win_get_height(self.win)
  local cfg = {
    relative = 'win',
    win = self.win,
    row = height - 1,
    col = 0,
    width = math.max(width, 1),
    height = 1,
    style = 'minimal',
    focusable = false,
    zindex = 40,
    noautocmd = true,
  }
  if
    self.fwin
    and vim.api.nvim_win_is_valid(self.fwin)
    and vim.api.nvim_win_get_buf(self.fwin) == self.fbuf
  then
    cfg.noautocmd = nil
    vim.api.nvim_win_set_config(self.fwin, cfg)
  else
    self:close()
    self.fwin = vim.api.nvim_open_win(self.fbuf, false, cfg)
    vim.wo[self.fwin][0].winhighlight = 'NormalFloat:PerforatedFooter'
  end
end

--- Set footer content (highlight chunks).
---@param chunks { [1]: string, [2]: string? }[]
function Footer:set(chunks)
  local text, marks, col = {}, {}, 0
  local sig = {} -- text and highlights: unchanged content is not redrawn (cursor moves)
  for _, c in ipairs(chunks) do
    text[#text + 1] = c[1]
    sig[#sig + 1] = c[1] .. '\0' .. (c[2] or '')
    if c[2] then
      marks[#marks + 1] = { col, col + #c[1], c[2] }
    end
    col = col + #c[1]
  end
  local key = table.concat(sig, '\1')
  if
    key == self.last
    and self.fwin
    and vim.api.nvim_win_is_valid(self.fwin)
    and vim.api.nvim_buf_is_valid(self.fbuf)
  then
    return
  end
  self.last = key
  -- Kept: a float closed by something else comes back with it.
  self.content = { text = table.concat(text), marks = marks }
  if vim.api.nvim_buf_is_valid(self.fbuf) then
    self:fill()
  end
  self:place() -- a new buffer is filled there
end

--- Is the footer still usable? Its view window exists and it wasn't detached (a closed float
--- or a wiped buffer is made again by `place`).
---@return boolean
function Footer:alive()
  return self.group ~= nil and vim.api.nvim_win_is_valid(self.win)
end

--- Close the float and stop following the window (for good).
function Footer:detach()
  self:close()
  if self.group then
    pcall(vim.api.nvim_del_augroup_by_id, self.group)
    self.group = nil
  end
end

--- Close the float (ours: the WinClosed handler doesn't bring it back).
function Footer:close()
  local fwin = self.fwin
  self.fwin = nil
  if fwin and vim.api.nvim_win_is_valid(fwin) then
    pcall(vim.api.nvim_win_close, fwin, true)
  end
end

return M
