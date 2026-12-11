--- Loading workspace files into buffers. Neovim can raise an error for a file it did load:
--- one with a damaged undo file (E823), or an autocmd of the user's that fails. That is a
--- warning here, so what the file was loaded for (a diff, say) goes on.

local M = {}

---@param path string
---@param err any
local function warn(path, err)
  err = tostring(err):match('E%d+:.*') or tostring(err)
  local text = ('%s: %s'):format(vim.fs.basename(path), err:match('[^\n]*'))
  if text:find('E823:', 1, true) then
    text = text .. '\n(Neovim never repairs an undo file: delete it to stop this error.)'
  end
  require('perforated.ui.toast').notify('[perforated] ' .. text, vim.log.levels.WARN)
end

--- The file's buffer, loaded.
---@param path string
---@return integer buf
function M.buf(path)
  local buf = vim.fn.bufadd(path)
  local ok, err = pcall(vim.fn.bufload, buf)
  if not ok then
    if not vim.api.nvim_buf_is_loaded(buf) then
      error(err, 0)
    end
    warn(path, err)
  end
  return buf
end

--- Open the file in a window.
---@param cmd 'edit'|'tabedit'|'tabnew'
---@param path string
function M.open(cmd, path)
  local ok, err = pcall(vim.cmd, cmd .. ' ' .. vim.fn.fnameescape(path))
  if not ok then
    local buf = vim.api.nvim_get_current_buf()
    if not vim.api.nvim_buf_is_loaded(buf) or vim.fn.bufnr(vim.fn.fnameescape(path)) ~= buf then
      error(err, 0) -- (E37, say: the window still shows the other file)
    end
    warn(path, err)
  end
end

return M
