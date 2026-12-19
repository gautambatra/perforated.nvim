-- Neovim version compatibility: no deprecated API is called directly; the wrappers that
-- replace them work on the running version.
local H = require('tests.helpers')
local T = MiniTest.new_set()

-- Deprecated in 0.13 (still present, but due to go): the allowed file holds the fallback.
local DEPRECATED = {
  { pat = 'nvim_win_set_height', allowed = 'lua/perforated/ui/win.lua' },
  { pat = 'nvim_win_set_width', allowed = 'lua/perforated/ui/win.lua' },
  { pat = 'uri_to_bufnr', allowed = 'lua/perforated/lsp.lua' },
}

T['no deprecated API is called outside its version wrapper'] = function()
  local bad = {}
  local files = vim.fs.find(function(name)
    return name:match('%.lua$') ~= nil
  end, { path = H.root .. '/lua', type = 'file', limit = math.huge })
  for _, path in ipairs(files) do
    local rel = path:sub(#H.root + 2)
    for n, line in ipairs(vim.fn.readfile(path)) do
      for _, d in ipairs(DEPRECATED) do
        if line:find(d.pat, 1, true) and rel ~= d.allowed then
          bad[#bad + 1] = ('%s:%d: %s'):format(rel, n, d.pat)
        end
      end
    end
  end
  H.eq(bad, {})
end

T['ui.win sizes a split on this Neovim version'] = function()
  local win = require('perforated.ui.win')
  vim.cmd('split')
  win.set_height(0, 5)
  H.eq(vim.api.nvim_win_get_height(0), 5)
  vim.cmd('only | vsplit')
  win.set_width(0, 30)
  H.eq(vim.api.nvim_win_get_width(0), 30)
  vim.cmd('only')
end

return T
