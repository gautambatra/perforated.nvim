-- Window sizing that works across Neovim versions: 0.13 adds nvim_win_resize and deprecates
-- nvim_win_set_height/_width (still present, but due to go in a later release).
local M = {}

local api = vim.api

---@param win integer
---@param height integer
function M.set_height(win, height)
  if api.nvim_win_resize then
    api.nvim_win_resize(win, -1, height)
  else
    api.nvim_win_set_height(win, height)
  end
end

---@param win integer
---@param width integer
function M.set_width(win, width)
  if api.nvim_win_resize then
    api.nvim_win_resize(win, width, -1)
  else
    api.nvim_win_set_width(win, width)
  end
end

return M
