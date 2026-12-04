--- Notices the plugin's own files changing on disk while Neovim runs (a plugin manager's
--- update, from this or another Neovim) and warns once: restart. Modules already loaded stay
--- old while ones loaded later come from the new files, and the two can disagree (a function
--- one calls that the other doesn't have yet), so actions start failing until a restart.
---
--- The stamp is the newest mtime of `lua/perforated/**/*.lua` and their count, taken when the
--- plugin first activates. It is checked on FocusGained, after a lazy.nvim install, update or
--- sync, and before p4 commands, at most every THROTTLE_MS (the stats cost well under 1 ms).

local M = {}

M.THROTTLE_MS = 5000
--- `lua/perforated` of this install (tests point it elsewhere).
-- (plain uv, not vim.fs: nothing else on the activation path loads it)
M.root = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/[^/]+/[^/]+$')

local stamp, last, warned ---@type string?, integer?, boolean?

local function scan(dir, acc)
  local h = vim.uv.fs_scandir(dir)
  while h do
    local name, kind = vim.uv.fs_scandir_next(h)
    if not name then
      break
    end
    local path = dir .. '/' .. name
    if kind == 'directory' then
      scan(path, acc)
    elseif name:sub(-4) == '.lua' then
      local st = vim.uv.fs_stat(path)
      if st then
        acc.n = acc.n + 1
        acc.newest = math.max(acc.newest, st.mtime.sec * 1e9 + st.mtime.nsec)
      end
    end
  end
  return acc
end

local function current()
  local acc = scan(M.root, { newest = 0, n = 0 })
  return ('%d:%d'):format(acc.newest, acc.n)
end

--- Compare with the stamp; warn (once) when the files changed.
---@param force boolean?  skip the throttle
function M.check(force)
  if warned or not stamp then
    return
  end
  local now = vim.uv.now()
  if not force and last and now - last < M.THROTTLE_MS then
    return
  end
  last = now
  if current() ~= stamp then
    warned = true
    require('perforated.ui.toast').notify(
      '[perforated] perforated.nvim was updated on disk: restart Neovim to use the new version'
        .. ' (until then, its actions may fail)',
      vim.log.levels.WARN
    )
  end
end

--- Take the stamp (once) and start watching.
function M.start()
  if stamp then
    return
  end
  stamp, last = current(), vim.uv.now()
  local group = vim.api.nvim_create_augroup('perforated.updated', { clear = true })
  vim.api.nvim_create_autocmd('FocusGained', {
    group = group,
    callback = function()
      M.check()
    end,
  })
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = { 'LazyInstall', 'LazyUpdate', 'LazySync' },
    callback = function()
      M.check(true)
    end,
  })
end

return M
