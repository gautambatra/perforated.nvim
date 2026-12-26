--- Client view (`:P4`): a p4v-like overview of the workspace in a foldable buffer.
---
---   Header        client · stream · user · server · connection
---   Pending       CLs (default + numbered) → opened files, shelved files
---   Needs attention  stale / unresolved opened files
---   Submitted     recent submits by you (client view)
---   Reconcile     local files not opened (scanned only when expanded; cancellable)
---
--- Always fresh: every open/refresh re-queries in one parallel round (+1 call for shelves),
--- painting a skeleton first. Actions come from one registry (keys, `.` menu, ? help,
--- footer).

local p4 = require('perforated.p4')
local cls = require('perforated.changelists')
local keys = require('perforated.ui.keys')
local dbg = require('perforated.core.debug')

local M = {}

local views = {} ---@type table<string, table> workspace key → view

local function notify(msg, level)
  require('perforated.ui.toast').notify('[perforated] ' .. msg, level or vim.log.levels.INFO)
end

local function first_line(s)
  return vim.trim((s or ''):match('[^\n]*') or '')
end

local function short_date(t)
  t = tonumber(t)
  return t and os.date('%Y-%m-%d', t) or ''
end

-- -------------------------------------------------------------------------------------------
-- Tree building
-- -------------------------------------------------------------------------------------------

-- How p4 says an opened file was resolved (`fstat -Or`, until submit or revert): its mark.
local RESOLVED = {
  ['merge from'] = 'auto-merged', -- a clean merge (`resolve -am`)
  ['edit from'] = 'tool-merged', -- the merge tool's result (or an edited merge in p4 resolve)
  ['copy from'] = 'took theirs',
  ['ignored'] = 'kept yours',
}

---@param view table
---@param rec table fstat/opened record
---@param prefix string id prefix
local function file_node(view, rec, prefix)
  local icons = require('perforated.ui.icons')
  local ws = view.ws
  local path = rec.clientFile
  local shown
  if path and ws.root and path:sub(1, #ws.root + 1) == ws.root .. '/' then
    shown = path:sub(#ws.root + 2)
  else
    shown = rec.depotFile
  end
  local icon, icon_hl = icons.file(shown)
  -- ● changed / dimmed unchanged (opened files of this client; see modified.lua)
  local d, changed = view.data, nil
  if d and d.modified ~= nil then
    changed = require('perforated.modified').is_changed(ws, rec, d.modified, d.overlay)
  end
  local marker, row_hl = require('perforated.modified').marker(changed)
  local stale = require('perforated.status').is_stale(rec)
  -- Unresolved (needs action now) outranks stale; both colour the ● and the path.
  local state_hl = rec.unresolved and 'PerforatedUnresolved' or (stale and 'PerforatedStale')
  if marker and state_hl and vim.trim(marker[1]) ~= '' then
    marker = { marker[1], state_hl }
  end
  local text = {
    marker or { '' },
    {
      -- In "Needs attention" the changelist isn't visible from the tree: show it.
      prefix == 'a:' and ('%-18s'):format(
        ('%s (%s)'):format(rec.action or '', rec.change or 'default')
      ) or ('%-10s'):format(rec.action or ''),
      row_hl == 'PerforatedUnchanged' and row_hl or 'PerforatedAction',
    },
    { icon ~= '' and (icon .. ' ') or '', row_hl == 'PerforatedUnchanged' and row_hl or icon_hl },
    -- A stale or unresolved file's path takes the colour of its badge, whatever its changed
    -- state.
    { shown, state_hl or row_hl or 'PerforatedPath' },
  }
  if rec.haveRev or rec.headRev then
    text[#text + 1] =
      { ('  #%s/#%s'):format(rec.haveRev or '-', rec.headRev or '-'), 'PerforatedRev' }
  end
  if stale then
    text[#text + 1] = { '  ' .. icons.glyph('stale') .. ' stale', 'PerforatedStale' }
  end
  if rec.unresolved then
    text[#text + 1] = { '  ' .. icons.glyph('unresolved') .. ' unresolved', 'PerforatedUnresolved' }
  elseif RESOLVED[rec.resolveAction0 or ''] then
    text[#text + 1] = { '  ' .. RESOLVED[rec.resolveAction0], 'PerforatedResolved' }
  end
  if rec.client and rec.client ~= ws:client() then
    text[#text + 1] = { '  @' .. rec.client, 'PerforatedDim' }
  end
  return {
    id = prefix .. rec.depotFile,
    kind = (rec.client and rec.client ~= ws:client()) and 'other_file' or 'opened_file',
    item = rec,
    text = text,
  }
end

--- The top bar (client, stream, user, server, connection): the window's winbar, so it stays
--- put when the view scrolls. One plain string (colour items only, no `%{}`: drawing it runs no
--- Lua), set on every window showing the view, local to the view's buffer there (`[0]`: another
--- buffer in the window doesn't inherit it). `%<`: a narrow window cuts the server address first.
---@param view table
---@param loading boolean?  the first paint: the client's name only
function M.update_bar(view, loading)
  local ws = view.ws
  local function esc(s)
    return (tostring(s):gsub('%%', '%%%%'))
  end
  local parts = {}
  local function add(text, hl)
    if text ~= '' then
      parts[#parts + 1] = '%#' .. hl .. '#' .. esc(text)
    end
  end
  add('Client ', 'PerforatedBar')
  add(ws:client() or (loading and '…' or '?'), 'PerforatedBarText')
  if not loading then
    local info = ws.info or {}
    local conn = ws.conn.state
    if info.clientStream then
      add('  Stream ', 'PerforatedBar')
      add(info.clientStream, 'PerforatedBarText')
    end
    add('  User ', 'PerforatedBar')
    add(ws:user() or '?', 'PerforatedBarText')
    parts[#parts + 1] = '%<'
    add(
      '  '
        .. vim.fn.strcharpart(
          (ws.settings and ws.settings.P4PORT) or info.serverAddress or '',
          0,
          40
        ),
      'PerforatedBarText'
    )
    add('  ' .. conn, conn == 'online' and 'PerforatedBarText' or 'PerforatedBarBold')
    if view.scope == 'user' then
      add('  [all my clients]', 'PerforatedBarBold')
    end
  end
  view.bar = table.concat(parts) .. '%#PerforatedBar#%='
  for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
    if vim.wo[win][0].winbar ~= view.bar then
      vim.wo[win][0].winbar = view.bar
    end
  end
end

---@param view table
---@param data table
---@return perforated.TreeNode[]
local function build(view, data)
  local ws = view.ws
  local icons = require('perforated.ui.icons')
  local roots = {}

  M.update_bar(view)

  -- Sync CL: the newest changelist the workspace has
  local have = data.have
  if have then
    local t = tonumber(have.time)
    roots[#roots + 1] = {
      id = 'have',
      kind = 'have_cl',
      item = have,
      text = {
        { '    Sync CL: ', 'PerforatedSection' },
        { have.change, 'PerforatedChangelist' },
        { '  ' .. first_line(have.desc), 'PerforatedPath' },
        {
          ('  %s %s'):format(have.user or '', t and os.date('%Y-%m-%d', t) or ''),
          'PerforatedDim',
        },
      },
    }
  else
    roots[#roots + 1] = {
      id = 'have',
      kind = 'header',
      text = {
        { '    Sync CL: ', 'PerforatedSection' },
        have == false and { 'nothing synced', 'PerforatedDim' }
          or { 'loading…', 'PerforatedLoading' },
      },
    }
  end

  -- Pending: group files by (client, change)
  local by_change = {}
  local order = {}
  local function slot(change, client)
    local key = (client or '') .. '|' .. change
    if not by_change[key] then
      by_change[key] = { change = change, client = client, files = {} }
      order[#order + 1] = key
    end
    return by_change[key]
  end
  local mine = ws:client()
  slot('default', mine)
  for _, c in ipairs(data.pending or {}) do
    local s = slot(c.change, c.client)
    s.rec = c
  end
  for _, f in ipairs(data.opened or {}) do
    table.insert(slot(f.change or 'default', f.client or mine).files, f)
  end
  table.sort(order, function(a, b)
    local x, y = by_change[a], by_change[b]
    if (x.client == mine) ~= (y.client == mine) then
      return x.client == mine
    end
    if x.change == 'default' ~= (y.change == 'default') then
      return x.change == 'default'
    end
    -- Default first, then the newest changelists.
    return (tonumber(x.change) or 0) > (tonumber(y.change) or 0)
  end)

  local is_stale = require('perforated.status').is_stale
  -- Changelists start expanded (`client_view.expand_limit`: those with more files start
  -- collapsed); one a file newly lands in (checked out, added, moved there) opens again, with
  -- the Pending section, even if you collapsed it. Your other collapses stay.
  local limit = require('perforated.config').get().client_view.expand_limit or 0
  if data.pending and data.opened then
    local now = {}
    for _, key in ipairs(order) do
      local set = {}
      for _, f in ipairs(by_change[key].files) do
        set[f.depotFile or f.clientFile or ''] = true
      end
      now['cl:' .. key] = set
    end
    for id, set in pairs(view.cl_files and now or {}) do
      local was = view.cl_files[id] or {}
      for f in pairs(set) do
        if not was[f] then
          view.tree.folds[id], view.tree.folds['sec:pending'] = true, true
          break
        end
      end
    end
    view.cl_files = now
  end
  local pending_children = {}
  local attention = {}
  for _, key in ipairs(order) do
    local s = by_change[key]
    local shelved = (data.shelved or {})[s.change] or {}
    if s.change ~= 'default' or #s.files > 0 or s.client == mine then
      table.sort(s.files, function(a, b)
        return (a.clientFile or a.depotFile) < (b.clientFile or b.depotFile)
      end)
      local children = {}
      local nstale, nunres = 0, 0
      for _, f in ipairs(s.files) do
        children[#children + 1] = file_node(view, f, 'f:' .. key .. ':')
        local stale = is_stale(f)
        if stale then
          nstale = nstale + 1
        end
        if f.unresolved then
          nunres = nunres + 1
        end
        if f.client == nil or f.client == mine then
          if stale or f.unresolved then
            attention[#attention + 1] = f
          end
        end
      end
      if #shelved > 0 then
        local shelf_children = {}
        for _, sf in ipairs(shelved) do
          sf.change = s.change
          shelf_children[#shelf_children + 1] = {
            id = 'sf:' .. s.change .. ':' .. sf.depotFile,
            kind = 'shelved_file',
            item = sf,
            text = {
              { ('%-10s'):format(sf.action or ''), 'PerforatedShelvedFile' },
              { sf.depotFile, 'PerforatedShelvedFile' },
              { '  #' .. (sf.rev or '?'), 'PerforatedRev' },
            },
          }
        end
        children[#children + 1] = {
          id = 'shelf:' .. key,
          kind = 'shelf',
          item = { change = s.change, shelved = shelved },
          open = false,
          text = {
            { icons.glyph('shelved') .. ' Shelved (' .. #shelved .. ')', 'PerforatedShelved' },
          },
          children = shelf_children,
        }
      end
      local title
      if s.change == 'default' then
        title = { { 'default', 'PerforatedChangelist' } }
      else
        title = {
          { 'CL ' .. s.change, 'PerforatedChangelist' },
          { '  ' .. first_line(s.rec and s.rec.desc), 'PerforatedPath' },
        }
      end
      title[#title + 1] =
        { ('  (%d)'):format(#s.files), #s.files > 0 and 'PerforatedCount' or 'PerforatedDim' }
      if #shelved > 0 then
        title[#title + 1] =
          { '  ' .. icons.glyph('shelved') .. ' ' .. #shelved, 'PerforatedShelved' }
      end
      if nstale > 0 then
        title[#title + 1] = { '  ' .. icons.glyph('stale') .. nstale, 'PerforatedStale' }
      end
      if nunres > 0 then
        title[#title + 1] = { '  ' .. icons.glyph('unresolved') .. nunres, 'PerforatedUnresolved' }
      end
      if s.client and s.client ~= mine then
        title[#title + 1] = { '  @' .. s.client, 'PerforatedDim' }
      end
      pending_children[#pending_children + 1] = {
        id = 'cl:' .. key,
        kind = 'change',
        item = {
          change = s.change,
          client = s.client,
          rec = s.rec,
          files = s.files,
          shelved = shelved,
          mine = s.client == mine,
        },
        open = limit <= 0 or #s.files <= limit,
        text = title,
        children = (#children > 0) and children or nil,
      }
    end
  end
  local npending = #pending_children
  if not (data.pending and data.opened) then
    -- Still loading (first refresh): no half-built changelists, nothing needs attention yet.
    -- Not after a failure (below): nothing more is coming.
    pending_children, attention, npending =
      data.err and data.err ~= '' and {} or {
        { id = 'pending:loading', kind = 'loading', text = { { 'loading…', 'PerforatedLoading' } } },
      }, {}, 0
  end
  if data.err and data.err ~= '' then
    -- A failed query must not look like an empty workspace.
    table.insert(pending_children, 1, {
      id = 'err',
      kind = 'loading',
      text = { { 'refresh failed: ' .. data.err, 'ErrorMsg' } },
    })
  end
  roots[#roots + 1] = {
    id = 'sec:pending',
    kind = 'section',
    text = {
      { 'Pending', 'PerforatedSection' },
      { ('  (%d)'):format(npending), 'PerforatedDim' },
    },
    children = pending_children,
  }

  -- Needs attention
  if #attention > 0 then
    local children = {}
    for _, f in ipairs(attention) do
      children[#children + 1] = file_node(view, f, 'a:')
    end
    roots[#roots + 1] = {
      id = 'sec:attention',
      kind = 'section',
      text = {
        { 'Needs attention', 'PerforatedSection' },
        { ('  (%d)'):format(#attention), 'PerforatedBadge' },
      },
      children = children,
    }
  end

  -- Workspace reconcile (lazy)
  local scope = M.reconcile_scope(view.ws)
  local rec_children
  local label
  if view.reconcile.state == 'done' then
    rec_children = {}
    for _, r in ipairs(view.reconcile.recs) do
      local n = file_node(view, r, 'r:')
      n.kind = 'reconcile_file'
      rec_children[#rec_children + 1] = n
    end
    label = ('  (%d · r rescans)'):format(#rec_children)
  elseif view.reconcile.state == 'running' then
    rec_children = {
      {
        id = 'r:loading',
        kind = 'loading',
        text = { { 'scanning… (x cancels)', 'PerforatedLoading' } },
      },
    }
    label = '  scanning…'
  elseif view.reconcile.state == 'error' then
    rec_children = {
      {
        id = 'r:error',
        kind = 'loading',
        text = { { view.reconcile.err or 'failed', 'ErrorMsg' } },
      },
    }
    label = '  failed'
  else
    rec_children = {
      {
        id = 'r:hint',
        kind = 'loading',
        text = {
          {
            'expand to scan '
              .. (#scope > 0 and 'these paths' or 'the whole client')
              .. ' · p sets the paths',
            'PerforatedDim',
          },
        },
      },
    }
    label = '  (not scanned)'
  end
  roots[#roots + 1] = {
    id = 'sec:reconcile',
    kind = 'section_reconcile',
    open = false,
    text = {
      { 'Workspace reconcile', 'PerforatedSection' },
      { #scope > 0 and ('  · ' .. M.show_scope(scope)) or '', 'PerforatedHeader' },
      { label, 'PerforatedDim' },
    },
    children = rec_children,
    on_open = function()
      if view.reconcile.state ~= 'running' and view.reconcile.state ~= 'done' then
        M.scan_reconcile(view)
      end
    end,
  }
  -- Recent submitted (mine)
  local sub_children = {}
  for _, c in ipairs(data.submitted or {}) do
    -- Expands into its files, as in :P4 changes.
    sub_children[#sub_children + 1] = require('perforated.views.changes').expandable(view, {
      id = 'sub:' .. c.change,
      kind = 'submitted',
      item = c,
      text = {
        { 'CL ' .. c.change, 'PerforatedChangelist' },
        { '  ' .. short_date(c.time), 'PerforatedDim' },
        { '  ' .. first_line(c.desc), 'PerforatedPath' },
      },
    })
  end
  local nsub = #sub_children
  if data.submitted then
    -- The section shows the last `client_view.submitted_limit`; the full list opens in
    -- :P4 changes (paged as you scroll).
    sub_children[#sub_children + 1] = {
      id = 'sub:all',
      kind = 'submitted_all',
      text = { { '… all my submitted changelists (gn)', 'PerforatedDim' } },
    }
  else
    sub_children = {
      { id = 'sub:loading', kind = 'loading', text = { { 'loading…', 'PerforatedLoading' } } },
    }
  end
  roots[#roots + 1] = {
    id = 'sec:submitted',
    kind = 'section',
    open = true,
    text = {
      { 'Recent submitted', 'PerforatedSection' },
      { ('  (%d)'):format(nsub), 'PerforatedDim' },
    },
    children = sub_children,
  }

  -- A blank line before each section.
  local spaced = {}
  for _, n in ipairs(roots) do
    if (n.kind == 'section' or n.kind == 'section_reconcile') and #spaced > 0 then
      spaced[#spaced + 1] = { id = 'sp:' .. n.id, kind = 'spacer', text = { { '' } } }
    end
    spaced[#spaced + 1] = n
  end
  roots = spaced
  return roots
end

-- -------------------------------------------------------------------------------------------
-- Data
-- -------------------------------------------------------------------------------------------

--- A refresh of every section.
local FULL = { full = true }
--- What the poll's news owes: everything but the Sync CL, the one query that reads the whole
--- workspace's have list (only a sync moves it: F5, :P4 refresh and the plugin's syncs ask it).
local POLLED = { full = true, keep_have = true }
--- `<F5>` and `:P4 refresh`: everything, and every changed marker asked anew (not the cache).
local FRESH = { full = true, fresh = true }

--- What two refreshes owe together.
---@param a table  a `what` (see M.refresh), or FULL
---@param b table
---@return table
local function merge_what(a, b)
  if a.full or b.full then
    -- The Sync CL is owed if either asked for it.
    local keep = (not a.full or a.keep_have) and (not b.full or b.keep_have)
    if a.fresh or b.fresh then
      return FRESH -- (the Sync CL too)
    end
    return keep and POLLED or FULL
  end
  local files
  if a.files or b.files then
    files = vim.list_extend(vim.list_extend({}, a.files or {}), b.files or {})
  end
  local changes = a.changes or b.changes
  if type(a.changes) == 'table' and type(b.changes) == 'table' then
    changes = vim.list_extend(vim.list_extend({}, a.changes), b.changes)
  elseif a.changes == true or b.changes == true then
    changes = true
  end
  -- Markers kept only when every merged event kept them.
  local keep = files and (a.keep_markers or not a.files) and (b.keep_markers or not b.files)
  return {
    files = files,
    changes = changes,
    keep_markers = keep or nil,
    submitted = a.submitted or b.submitted or nil,
    have = a.have or b.have or nil,
  }
end
M._merge_what = merge_what

--- The poll's news names files whose records changed, opened or not any more: only those
--- still opened have markers to re-check (the others drop out with the opened list, unasked).
---@param ws perforated.Workspace
---@param files string[]  local or depot paths
---@return string[]
local function still_opened(ws, files)
  local opened = {}
  for depot, r in pairs(ws.opened or {}) do
    opened[depot] = true
    if r.clientFile then
      opened[p4.key(ws, r.clientFile)] = true
    end
  end
  return vim.tbl_filter(function(f)
    return opened[f] or opened[p4.key(ws, f)] or false
  end, files)
end

--- Changed markers after re-checking `files` (local or depot paths): their keys take the new answer,
--- other opened files keep the old one, and files no longer opened drop out.
---@param ws perforated.Workspace
---@param old table<string, true>
---@param files string[]
---@param set table<string, true>  `modified.query` for `files`
---@param opened table[]  opened records
---@return table<string, true>
local function merge_modified(ws, old, files, set, opened)
  local asked, asked_depot = {}, {} -- files are local paths, or depot paths (just unshelved)
  for _, f in ipairs(files) do
    if f:sub(1, 2) == '//' then
      asked_depot[f] = true
    else
      asked[p4.key(ws, f)] = true
    end
  end
  local out = {}
  for _, r in ipairs(opened) do
    local k = r.clientFile and p4.key(ws, r.clientFile)
    if k then
      if set[k] then
        out[k] = true
      elseif not (asked[k] or asked_depot[r.depotFile]) then
        out[k] = old[k]
      end
    end
  end
  return out
end

--- Re-query the sections (coalesced: one refresh in flight, the rest owed by one more). Each
--- section is drawn as soon as its own query answers, so a slow query (the Sync CL's
--- `changes -m1 #have` on a large workspace) never holds back the rest. Until then
--- a section shows what the previous refresh found, or "loading…" the first time.
---
--- `what` (from a `Changed` event) limits it to what a plugin action can have changed:
--- pending changelists and opened files always, changed markers of `files` only, shelves
--- only with `changes`: `true` every changelist's, a list those changelists' (merged into the
--- others' previous answer; an empty list none). The Sync CL and Recent submitted keep their
--- answers (Recent submitted is asked again with `submitted`, the Sync CL with `have`). nil = everything;
--- `keep_have` (the poll's news that names nothing) = everything but the Sync CL; `fresh`
--- (`<F5>`, `:P4 refresh`) = every changed marker asked anew, not from the workspace's cache.
---
--- A query that fails keeps its section's previous answer (pending changelists and their
--- files together), and the view's first line says why.
---@param view table
---@param what { files: string[]?, changes: boolean|string[]?, full: boolean?, keep_have: boolean?, submitted: boolean?, have: boolean?, fresh: boolean? }?
function M.refresh(view, what)
  if not vim.api.nvim_buf_is_valid(view.buf) then
    return
  end
  what = what or FULL
  if view.loading then
    view.again = view.again and merge_what(view.again, what) or what
    return
  end
  view.loading = true
  local ws = view.ws
  local t0 = vim.uv.hrtime()
  local prev = view.data or {}
  -- The first refresh fills every section.
  local full = what.full or not view.data
  local with_have = not view.data or (what.full and not what.keep_have) or what.have
  -- Markers of some files only: needs the full set from before.
  local some = not full and type(prev.modified) == 'table' and what.files or nil
  -- A revert: the files' markers stay (reverted ones drop out with the opened list).
  local keep_markers = some and what.keep_markers
  -- Shelves to ask for: true = all; a list = those, the others keep their previous answer.
  local shelves = full or what.changes
  if type(shelves) == 'table' then
    if not prev.shelved then
      shelves = true
    elseif #shelves == 0 then
      shelves = nil
    end
  end
  ws:ensure_info(function()
    local data, got = {}, {}
    local left = full and (with_have and 6 or 5)
      or 2
        + (shelves and 1 or 0)
        + (what.files and not keep_markers and 1 or 0)
        + (what.submitted and 1 or 0)
        + (with_have and 1 or 0)
    local function set(k, v)
      data[k], got[k] = v, true
    end
    local function field(k)
      if got[k] then
        return data[k]
      end
      return prev[k]
    end
    local function render()
      if not vim.api.nvim_buf_is_valid(view.buf) then
        return
      end
      local shown = { err = data.err }
      -- Pending CLs and their files are shown together, never one new and one old.
      if got.pending and got.opened then
        shown.pending, shown.opened = data.pending, data.opened
      else
        shown.pending, shown.opened = prev.pending, prev.opened
      end
      shown.have, shown.submitted = field('have'), field('submitted')
      shown.shelved = field('shelved')
      if keep_markers then
        shown.modified = got.opened and merge_modified(ws, prev.modified, {}, {}, data.opened)
          or prev.modified
      elseif some and got.modified and got.opened then
        shown.modified = merge_modified(ws, prev.modified, some, data.modified, data.opened)
      elseif some then
        shown.modified = prev.modified
      else
        shown.modified = field('modified')
      end
      shown.overlay = require('perforated.modified').overlay(ws)
      view.data = shown
      local t1 = vim.uv.hrtime()
      view.tree:set(build(view, shown))
      dbg.timing('client view: render', (vim.uv.hrtime() - t1) / 1e6)
      M.update_footer(view)
    end
    local queued = false
    local function done()
      left = left - 1
      if left > 0 then
        -- Partial result: draw it on the next tick (several answers in one tick draw once).
        if not queued then
          queued = true
          vim.schedule(function()
            queued = false
            if view.loading then
              render()
            end
          end)
        end
        return
      end
      view.loading = false
      -- Markers asked here go to the workspace's cache once the opened records (their bases)
      -- are in.
      if data.mstats and got.modified and data.modified and got.opened then
        require('perforated.modified').remember(
          ws,
          data.opened,
          data.modified,
          data.mstats,
          some,
          data.mt0
        )
        if not some then
          require('perforated.modified').prune(ws, data.opened)
        end
      end
      render()
      dbg.timing('client view: refresh', (vim.uv.hrtime() - t0) / 1e6)
      dbg.debug(
        'client',
        'refresh %s (%s): %d pending, %d opened, %d submitted in %.0fms',
        ws.key,
        full and 'all' or some and ('%d file(s)'):format(#some) or 'changelists',
        #(data.pending or {}),
        #(data.opened or {}),
        #(data.submitted or prev.submitted or {}),
        (vim.uv.hrtime() - t0) / 1e6
      )
      if view.again then
        local again = view.again
        view.again = nil
        M.refresh(view, again)
      end
    end
    p4.pending_changes(ws, function(changes, err)
      if changes then
        set('pending', changes)
      end
      data.err = data.err or err
      done()
      if not shelves then
        return
      end
      -- Shelved files, only for CLs that have any (of those asked for).
      local asked = shelves ~= true and {} or nil
      for _, c in ipairs(asked and shelves or {}) do
        asked[tostring(c)] = true
      end
      local with_shelves = {}
      for _, c in ipairs(changes or {}) do
        if c.shelved ~= nil and (not asked or asked[c.change]) then
          with_shelves[#with_shelves + 1] = c.change
        end
      end
      cls.shelved_files(ws, with_shelves, function(shelved, serr)
        if serr then
          data.err = data.err or serr
        elseif asked then
          -- The others' shelves as before (if still pending); an asked CL without a shelf drops.
          local merged = {}
          for _, c in ipairs(changes or prev.pending or {}) do
            if not asked[c.change] then
              merged[c.change] = prev.shelved[c.change]
            end
          end
          set('shelved', vim.tbl_extend('force', merged, shelved))
        else
          set('shelved', shelved)
        end
        done()
      end)
    end, view.scope)
    local function failed(res)
      data.err = data.err or res.err or res.errors[1] or 'p4 failed'
    end
    if with_have then
      cls.have_change(ws, function(c, herr)
        if herr then
          data.err = data.err or herr
        else
          set('have', c or false)
        end
        done()
      end)
    end
    -- Called with this client's opened records once this refresh has them (false: failed).
    local on_opened ---@type fun(recs: table[]|false)?
    if full or (what.files and not keep_markers) then
      local modified = require('perforated.modified')
      if full and not what.fresh and ws.opened then
        -- The cache answers files untouched since (their stats, their base); the opened files
        -- as the poll knows them, asked at once. The files this refresh finds that they don't
        -- cover (opened elsewhere, or their base moved: a sync) are asked once it has them.
        local asked = {} -- path key → base spec asked about
        for _, r in pairs(ws.opened) do
          if r.clientFile then
            asked[p4.key(ws, r.clientFile)] = p4.base_spec(r) or ''
          end
        end
        local first, recs ---@type table<string, true>|false|nil, table[]|false|nil
        local function both()
          if first == nil or recs == nil then
            return
          end
          local more = {}
          for _, r in ipairs(first and recs or {}) do
            local k = r.clientFile and p4.key(ws, r.clientFile)
            if k and r.action and asked[k] ~= (p4.base_spec(r) or '') then
              more[#more + 1] = r
            end
          end
          if #more == 0 then
            set('modified', first) -- false: unknown (no markers)
            return done()
          end
          modified.markers(ws, more, {}, function(extra)
            -- (Unknown for some is unknown: no markers rather than "unchanged".)
            set('modified', extra and vim.tbl_extend('force', first, extra) or false)
            done()
          end)
        end
        on_opened = function(r)
          recs = r or false
          both()
        end
        modified.markers(ws, vim.tbl_values(ws.opened), { all = true }, function(changed)
          first = changed or false
          both()
        end)
      else
        modified.query_stat(ws, some, function(changed, stats, asked_at)
          set('modified', changed or false)
          -- (remembered with the opened records)
          data.mstats, data.mt0 = changed and stats or nil, asked_at
          done()
        end)
      end
    end
    -- The opened files come from the poll, so buffers, counts and statuslines update from the
    -- same answer. After a change, that's the poll's follow-up to it (an `fstat` of the files
    -- it named, or of every opened file): the view waits for it rather than asking again.
    local function fstat_opened(cb)
      if not full then
        return require('perforated.poll').settled(ws, function(recs, res)
          if not recs then
            failed(res)
          end
          cb(recs)
        end)
      end
      -- No toast for stale files: the view shows them. Asked for the view, so with the
      -- interactive timeout: a slow server mustn't empty it.
      local timeout = require('perforated.config').get().runner.timeout
      require('perforated.poll').refresh(
        ws,
        { notify = false, timeout = timeout },
        function(recs, res)
          if not recs then
            failed(res)
          end
          cb(recs)
        end
      )
    end
    if view.scope == 'user' then
      -- Current client with full fstat detail, other clients from `opened -a -u`.
      local recs, others, n = nil, nil, 2
      local function merged()
        n = n - 1
        if n > 0 then
          return
        end
        if not recs then
          return done() -- the previous answer stays
        end
        local opened = vim.list_extend({}, recs)
        for _, o in ipairs(others or {}) do
          if o.client ~= ws:client() then
            opened[#opened + 1] = o
          end
        end
        set('opened', opened)
        done()
      end
      fstat_opened(function(r)
        recs = r
        if on_opened then
          on_opened(r or false)
        end
        merged()
      end)
      cls.opened_by_user(ws, function(r)
        others = r
        merged()
      end)
    else
      fstat_opened(function(recs)
        if on_opened then
          on_opened(recs or false)
        end
        if recs then
          set('opened', recs)
        end
        done()
      end)
    end
    if full or what.submitted then
      cls.submitted_changes(ws, {
        user = ws:user(),
        anywhere = true, -- all of the user's submits, not only those in this client's view
        max = require('perforated.config').get().client_view.submitted_limit,
      }, function(changes, err)
        if changes then
          set('submitted', changes)
        end
        data.err = data.err or err
        done()
      end)
    end
  end)
end

--- Re-ask the changed markers of the opened files edited since their marker was answered (a
--- local `stat` each, through the workspace's marker cache): none edited, no p4 call. A
--- visible view with markers, between refreshes (a refresh asks its own).
---@param view table
function M.recheck_touched(view)
  local d, ws = view.data, view.ws
  if
    view.loading
    or view.rechecking
    or not d
    or type(d.modified) ~= 'table'
    or not ws.opened
    or not vim.api.nvim_buf_is_valid(view.buf)
    or #vim.fn.win_findbuf(view.buf) == 0
  then
    return
  end
  local modified = require('perforated.modified')
  local recs = vim.tbl_values(ws.opened)
  view.rechecking = true
  modified.markers(ws, recs, { all = true }, function(set)
    view.rechecking = false
    local now = view.data
    if not set or not now or type(now.modified) ~= 'table' then
      return
    end
    if not vim.api.nvim_buf_is_valid(view.buf) then
      return
    end
    local moved = false
    for _, r in ipairs(recs) do
      local k = r.clientFile and p4.key(ws, r.clientFile)
      if k and now.modified[k] ~= set[k] then
        now.modified[k], moved = set[k], true
      end
    end
    if moved then
      now.overlay = modified.overlay(ws)
      view.tree:set(build(view, now))
      M.update_footer(view)
    end
  end)
end

--- Scan for local changes not opened in Perforce (`p4 status`), cancellable.
---@param view table
--- The reconcile scope: the session's choice (`p` in the view), else
--- `client_view.reconcile.paths` (a list, or a function(ws) returning one). Entries are paths
--- relative to the client root, local paths or depot paths; empty = the whole client.
---@param ws perforated.Workspace
---@return string[] entries  as configured (for display)
function M.reconcile_scope(ws)
  if ws.reconcile_scope then
    return ws.reconcile_scope
  end
  local cfg = (require('perforated.config').get().client_view.reconcile or {}).paths
  if type(cfg) == 'function' then
    cfg = cfg(ws)
  end
  return type(cfg) == 'table' and cfg or {}
end

--- The `p` prompt's text → scope entries: separated by spaces; `\ ` (what directory completion
--- inserts) or quotes keep a space inside a path (`"my dir" a\ b c` → `my dir`, `a b`, `c`).
---@param input string
---@return string[]
function M.split_scope(input)
  local out, cur, quote, any = {}, {}, nil, false
  local i, n = 1, #input
  while i <= n do
    local c = input:sub(i, i)
    if c == '\\' and i < n and (input:sub(i + 1, i + 1):match('[%s"\'\\]')) then
      cur[#cur + 1], any, i = input:sub(i + 1, i + 1), true, i + 1
    elseif quote then
      if c == quote then
        quote = nil
      else
        cur[#cur + 1] = c
      end
    elseif c == '"' or c == "'" then
      quote, any = c, true
    elseif c:match('%s') then
      if any then
        out[#out + 1] = table.concat(cur)
      end
      cur, any = {}, false
    else
      cur[#cur + 1], any = c, true
    end
    i = i + 1
  end
  if any then
    out[#out + 1] = table.concat(cur)
  end
  return vim.tbl_filter(function(e)
    return e ~= ''
  end, out)
end

--- Scope entries → the `p` prompt's text (spaces escaped, so `<CR>` keeps them as they are).
---@param entries string[]
---@return string
function M.join_scope(entries)
  return table.concat(
    vim.tbl_map(function(e)
      return (e:gsub('([\\%s"\'])', '\\%1'))
    end, entries),
    ' '
  )
end

--- Scope entries for the section header: a path with a space in quotes.
---@param entries string[]
---@return string
function M.show_scope(entries)
  return table.concat(
    vim.tbl_map(function(e)
      return e:find('%s') and ('"' .. e .. '"') or e
    end, entries),
    ' '
  )
end

--- Diff a file the reconcile scan found, from the scan's own record (`workRev` is the have
--- revision): edit = have vs the file, add = nothing vs the file, delete = have vs nothing.
---@param ws perforated.Workspace
---@param rec table  a `p4 status` record
function M.diff_reconcile(ws, rec)
  local dview = require('perforated.diff.view')
  local have = rec.action ~= 'add'
    and rec.workRev
    and rec.depotFile
    and (rec.depotFile .. '#' .. rec.workRev)
  local left = have and { spec = have, label = 'have' } or { empty = 'not in depot' }
  local right
  if rec.action == 'delete' then
    right = { empty = 'deleted locally' }
  elseif rec.clientFile and rec.clientFile:match('^/') then
    right = { buf = require('perforated.load').buf(rec.clientFile) }
  else
    return notify('no local file for ' .. (rec.depotFile or '?'), vim.log.levels.WARN)
  end
  require('perforated.same').or_open(ws, left, right, function()
    dview.pair(ws, left, right, { spec = have or nil, path = rec.clientFile })
  end)
end

--- Scope entries → `p4 status` arguments (nil = the whole client).
---@param ws perforated.Workspace
---@param entries string[]
---@return string[]?
function M.reconcile_args(ws, entries)
  if #entries == 0 then
    return nil
  end
  local out = {}
  for _, e in ipairs(entries) do
    e = vim.trim(e)
    if e ~= '' then
      if not e:match('^//') and not e:match('^/') and not e:match('^~') then
        e = (ws.root or ws:cwd()) .. '/' .. e
      elseif e:match('^~') then
        e = vim.fn.expand(e)
      end
      e = e:gsub('/+$', '')
      if not e:find('...', 1, true) and not e:find('*', 1, true) then
        e = e .. '/...'
      end
      out[#out + 1] = e
    end
  end
  return #out > 0 and out or nil
end

function M.scan_reconcile(view)
  if view.reconcile.job then
    require('perforated.jobs').cancel(view.reconcile.job)
  end
  local jobs = require('perforated.jobs')
  local entries = M.reconcile_scope(view.ws)
  local label = #entries > 0 and M.show_scope(entries) or 'workspace'
  local job, run_opts = jobs.start(view.ws, 'reconcile ' .. label)
  view.reconcile = { state = 'running', t0 = vim.uv.hrtime(), job = job }
  if view.data then
    view.tree:set(build(view, view.data))
  end
  cls.status(view.ws, M.reconcile_args(view.ws, entries), function(recs, err)
    if view.reconcile.job ~= job then
      jobs.finish(job, 'superseded', false)
      return
    end
    if recs then
      jobs.finish(job, ('%d file(s) to reconcile'):format(#recs))
      view.reconcile = { state = 'done', recs = recs }
    elseif err == 'cancelled' then
      jobs.finish(job, 'reconcile cancelled', 'warn')
      view.reconcile = { state = 'idle' }
    else
      jobs.finish(job, tostring(err), true)
      view.reconcile = { state = 'error', err = err }
    end
    if vim.api.nvim_buf_is_valid(view.buf) and view.data then
      view.tree:set(build(view, view.data))
    end
  end, run_opts)
end

-- -------------------------------------------------------------------------------------------
-- Actions
-- -------------------------------------------------------------------------------------------

local FILE = { opened_file = true }
-- Rows `D` diffs as a whole, and the file rows inside them.
local CL_KINDS = { change = true, submitted = true, shelf = true, have_cl = true }
local FILE_KINDS = { opened_file = true, shelved_file = true, submitted_file = true }

--- The changelist (or shelf) row a file row belongs to: its parent, or for a file in "Needs
--- attention", the changelist it is opened in.
---@param view table
---@param node perforated.TreeNode
---@return perforated.TreeNode?
local function cl_node_of(view, node)
  local p = node.parent
  if p and CL_KINDS[p.kind] then
    return p
  end
  local f = node.item
  if node.kind == 'opened_file' and f then
    local client = f.client or view.ws:client() or ''
    return view.tree.by_id['cl:' .. client .. '|' .. (f.change or 'default')]
  end
end

---@param items table[]
---@return string[]
local function paths_of(items)
  local out = {}
  for _, it in ipairs(items) do
    out[#out + 1] = it.clientFile or it.depotFile
  end
  return out
end

--- Files of a node's item: a CL gives its opened files, a file gives itself.
local function files_of(items)
  local out = {}
  for _, it in ipairs(items) do
    if it.files then
      vim.list_extend(out, it.files)
    else
      out[#out + 1] = it
    end
  end
  return out
end

--- Shelf / shelved-file (or changelist) nodes grouped by changelist: change → depot files, or false for the
--- whole shelf.
---@param nodes perforated.TreeNode[]
---@return table<string, string[]|false>
local function shelved_by_change(nodes)
  local out = {}
  for _, n in ipairs(nodes) do
    local change = n.item.change
    if n.kind == 'shelf' or n.kind == 'change' then
      out[change] = false
    elseif out[change] ~= false then
      out[change] = out[change] or {}
      table.insert(out[change], n.item.depotFile)
    end
  end
  return out
end

-- Bumped by each `diff_file`, so a diff still waiting for its buffer gives way to a newer one.
local diff_gen = 0

--- Most a diff waits for its buffer to get a status, in ms.
M.DIFF_WAIT_MS = 3000

--- Open a workspace file for diffing: load its buffer, then :P4 diff (against `rev`, default
--- the have revision). Never waits on p4: the view's record (the same fstat fields) is the
--- buffer's status until its own query answers.
local function diff_file(rec, rev)
  local path = rec.clientFile
  if not path or not path:match('^/') then
    return notify('no local file for ' .. (rec.depotFile or '?'), vim.log.levels.WARN)
  end
  -- Loading the file and its status takes a moment too.
  local dview = require('perforated.diff.view')
  local buffer = require('perforated.buffer')
  dview.start_busy()
  local buf = require('perforated.load').buf(path)
  if not buffer.get(buf) then
    -- Not attached yet (never opened in this session).
    require('perforated.core.activation').attach(
      buf,
      path,
      require('perforated.gate').lookup(vim.fs.dirname(path))
    )
  end
  local st = buffer.get(buf)
  -- Another client's file (`opened -a`, all-clients scope) has no record for this buffer.
  if st and not st.rec and rec.depotFile and not rec.client then
    buffer.apply(buf, rec)
  end
  diff_gen = diff_gen + 1
  if (buffer.get(buf) or {}).rec then
    return dview.open(buf, rev)
  end
  -- Not attached yet (a workspace known only from the environment waits for `p4 info`): check
  -- again on a timer, without blocking.
  local gen, waited = diff_gen, 0
  local timer = assert(vim.uv.new_timer())
  timer:start(
    20,
    20,
    vim.schedule_wrap(function()
      if timer:is_closing() then
        return
      end
      waited = waited + 20
      local ready = (buffer.get(buf) or {}).rec ~= nil
      if gen == diff_gen and not ready and waited < M.DIFF_WAIT_MS then
        return
      end
      timer:close()
      if gen ~= diff_gen then
        return -- a newer diff took over (and owns the busy indicator)
      end
      if not ready then
        dview.finish_busy() -- open() says why
      end
      if vim.api.nvim_buf_is_valid(buf) then
        dview.open(buf, rev)
      end
    end)
  )
end

--- A workspace file with depot history (not another client's file, not a new add).
local function local_with_history(item)
  return item.haveRev ~= nil and (item.clientFile or ''):match('^/[^/]') ~= nil
end

---@param view table
---@return perforated.Action[]
-- Kinds that are a changelist or a file (the rest: section headers, the client header, spacers,
-- loading lines): the footer offers per-item actions on these, workspace-wide ones elsewhere.
local ITEM_KINDS = {
  change = true,
  opened_file = true,
  shelf = true,
  shelved_file = true,
  submitted = true,
  submitted_file = true,
  have_cl = true,
  reconcile_file = true,
}

---@param node perforated.TreeNode?
local function on_item(_, node)
  return node ~= nil and ITEM_KINDS[node.kind] == true
end

local function actions(view)
  local ws = view.ws
  -- Open reconcile files for add / edit / delete as the scan found them.
  local function apply_reconcile(items)
    local by = { add = {}, edit = {}, delete = {} }
    for _, it in ipairs(items) do
      table.insert(by[it.action] or by.edit, it.clientFile)
    end
    -- Each op announces PerforatedChanged, which refreshes the view (once, coalesced).
    local co = require('perforated.checkout')
    -- The files p4 opened leave the section; the ones it refused and the rest of the scan
    -- stay.
    local function applied(res)
      local opened = {}
      for _, r in ipairs(res.records) do
        if r.clientFile then
          opened[p4.key(ws, r.clientFile)] = true
        end
      end
      view.reconcile.recs = vim.tbl_filter(function(r)
        return not opened[p4.key(ws, r.clientFile)]
      end, view.reconcile.recs or {})
      if vim.api.nvim_buf_is_valid(view.buf) and view.data then
        view.tree:set(build(view, view.data))
      end
    end
    if #by.add > 0 then
      co.add(ws, by.add, ws.sticky_cl, function(_, res)
        applied(res)
      end)
    end
    if #by.edit > 0 then
      co.edit(ws, by.edit, ws.sticky_cl, function(_, res)
        applied(res)
      end)
    end
    if #by.delete > 0 then
      local title = ('delete %d file(s)'):format(#by.delete)
      require('perforated.jobs').run(ws, title, { 'delete' }, {
        globals = { '-x', '-' },
        stdin = p4.escape_all(by.delete), -- `icon@2x.png` is a file, not a rev
        busy = ('Opening %d file(s) for delete…'):format(#by.delete),
        delay = 500,
        effect = 'opened for delete',
        single = #by.delete == 1,
      }, function(res)
        co.report('delete', res, #res.records)
        co.changed(ws, { files = by.delete })
        applied(res)
      end)
    end
  end

  local function all_submitted()
    require('perforated.views.changes').open(ws, { user = ws:user(), anywhere = true })
  end
  local tree_node_expand = function(_, ctx)
    local node = ctx.node
    if node and node.kind == 'submitted_all' then
      return all_submitted()
    end
    if node and node.children then
      view.tree:toggle(node)
    else
      keys.menu(view.actions, view)
    end
  end
  local list = {
    -- Navigation (not in the action menu)
    {
      id = 'expand',
      desc = 'Expand / toggle',
      keys = { 'l', '<Tab>' },
      nomenu = true,
      run = tree_node_expand,
    },
    require('perforated.views.base').enter(view, { submitted_all = 'all_submitted' }),
    {
      id = 'collapse',
      desc = 'Collapse',
      keys = { 'h', '<S-Tab>' }, -- as in every view
      nomenu = true,
      run = function()
        view.tree:collapse_at_cursor()
      end,
    },
    {
      id = 'next_section',
      desc = 'Next section',
      keys = { ']]' },
      nomenu = true,
      run = function()
        view.tree:jump_section(true)
      end,
    },
    {
      id = 'prev_section',
      desc = 'Previous section',
      keys = { '[[' },
      nomenu = true,
      run = function()
        view.tree:jump_section(false)
      end,
    },
    {
      id = 'goto_pending',
      desc = 'Go to Pending',
      keys = { 'g1' },
      p4v = { '<C-1>' },
      nomenu = true,
      run = function()
        local row = view.tree:row_of('sec:pending')
        if row then
          vim.api.nvim_win_set_cursor(0, { row, 0 })
        end
      end,
    },
    {
      id = 'goto_submitted',
      desc = 'Go to Submitted',
      keys = { 'g2' },
      p4v = { '<C-2>' },
      nomenu = true,
      run = function()
        local row = view.tree:row_of('sec:submitted')
        if row then
          vim.api.nvim_win_set_cursor(0, { row, 0 })
        end
      end,
    },
    {
      id = 'refresh',
      desc = 'Refresh',
      keys = { '<F5>' }, -- P4V's refresh key (`gr` is "revert if unchanged" here)
      nomenu = true,
      run = function()
        M.refresh(view, FRESH)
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
        keys.help(view.actions, 'Perforce', M.HELP_SECTIONS)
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
    {
      id = 'mark',
      desc = 'Mark / unmark',
      keys = { 'm' },
      nomenu = 'layout', -- in the file menus
      run = function()
        view.tree:mark()
        vim.cmd('normal! j')
      end,
    },
    {
      id = 'unmark_all',
      desc = 'Clear marks',
      keys = { 'u' },
      nomenu = true,
      run = function()
        view.tree:clear_marks()
      end,
    },
    {
      id = 'scope',
      desc = 'Toggle scope: this client / all my clients',
      keys = { 'W' },
      footer = 71,
      footer_desc = function()
        return view.scope == 'user' and 'this client' or 'all my clients'
      end,
      footer_when = function(item, node)
        return not on_item(item, node)
      end,
      run = function()
        view.scope = view.scope == 'user' and 'client' or 'user'
        M.refresh(view)
      end,
    },
    {
      id = 'switch_client',
      desc = 'Switch client (pick one of your clients)',
      keys = { 'gW' },
      run = function()
        M.switch_client(view)
      end,
    },

    -- Files
    {
      id = 'diff',
      desc = 'Diff against have revision',
      keys = { 'd' },
      p4v = { '<C-d>' },
      kinds = { opened_file = true },
      footer = 10,
      run = function(items)
        diff_file(items[1])
      end,
    },
    {
      id = 'diff_revision',
      desc = 'Diff against revision…',
      keys = { 'gD' },
      kinds = { opened_file = true },
      when = local_with_history,
      run = function(items)
        local it = items[1]
        require('perforated.picker.sources').revision(
          ws,
          it,
          'Diff ' .. vim.fn.fnamemodify(it.clientFile, ':t') .. ' against',
          function(r)
            diff_file(it, '#' .. r.rev)
          end
        )
      end,
    },
    {
      id = 'diff_shelved',
      desc = 'Diff shelved vs base revision',
      keys = { 'd' },
      p4v = { '<C-d>' },
      kinds = { shelved_file = true },
      footer = 10,
      run = function(items)
        local it = items[1]
        local base = it.rev and (it.depotFile .. '#' .. it.rev) or nil
        local left = base and { spec = base, label = 'base' } or { empty = 'new file' }
        local right = { spec = it.depotFile .. '@=' .. it.change }
        require('perforated.same').or_open(ws, left, right, function()
          require('perforated.diff.view').pair(
            ws,
            left,
            right,
            { spec = base, path = it.depotFile }
          )
        end)
      end,
    },
    -- M4: shelve, submit, resolve, sync, integrate
    {
      id = 'shelve',
      desc = 'Shelve',
      keys = { 's' },
      kinds = { opened_file = true, change = true },
      multi = true,
      footer = 40,
      when = function(item)
        return (item.files == nil or #item.files > 0) and item.mine ~= false
      end,
      run = function(items, ctx)
        local ops = require('perforated.ops')
        if ctx.nodes[1].kind == 'change' and #ctx.nodes == 1 then
          return ops.shelve(ws, items[1].change, nil)
        end
        local by_cl = {}
        for _, f in ipairs(files_of(items)) do
          local cl = f.change or 'default'
          by_cl[cl] = by_cl[cl] or {}
          table.insert(by_cl[cl], f.clientFile or f.depotFile)
        end
        for cl, paths in pairs(by_cl) do
          ops.shelve(ws, cl, paths)
        end
        view.tree.marks = {}
      end,
    },
    {
      id = 'unshelve',
      desc = 'Unshelve',
      keys = { 'S' },
      kinds = { shelf = true, shelved_file = true, change = true },
      multi = true,
      footer = 41,
      when = function(item, node)
        return node.kind ~= 'change' or #(item.shelved or {}) > 0
      end,
      run = function(_, ctx)
        local ops = require('perforated.ops')
        for change, files in pairs(shelved_by_change(ctx.nodes)) do
          ops.unshelve(ws, change, files or nil, nil)
        end
        view.tree.marks = {}
      end,
    },
    {
      id = 'delete_shelved',
      desc = 'Delete shelved files',
      keys = { '<Del>' },
      kinds = { shelf = true, shelved_file = true },
      multi = true,
      run = function(_, ctx)
        local ops = require('perforated.ops')
        for change, files in pairs(shelved_by_change(ctx.nodes)) do
          ops.delete_shelved(ws, change, files or nil)
        end
        view.tree.marks = {}
      end,
    },
    {
      -- On a changelist `dd` deletes the changelist itself.
      id = 'delete_shelved_change',
      desc = 'Delete shelved files',
      keys = { 'g<Del>' },
      kinds = { change = true },
      multi = true,
      when = function(item)
        return #(item.shelved or {}) > 0 and item.mine ~= false
      end,
      run = function(_, ctx)
        local ops = require('perforated.ops')
        for change in pairs(shelved_by_change(ctx.nodes)) do
          ops.delete_shelved(ws, change, nil)
        end
        view.tree.marks = {}
      end,
    },
    {
      id = 'submit',
      desc = 'Submit',
      keys = { 'P' },
      p4v = { '<C-s>' },
      kinds = { change = true },
      footer = 42,
      when = function(item)
        return item.mine ~= false and #(item.files or {}) > 0
      end,
      run = function(items)
        require('perforated.ops').submit(ws, items[1].change)
      end,
    },
    {
      id = 'resolve',
      desc = 'Resolve',
      keys = { 'R' },
      kinds = { opened_file = true, change = true, section = true },
      multi = true,
      when = function(item, node)
        if node.kind == 'section' then
          return node.id == 'sec:attention'
        end
        if item.files then
          for _, f in ipairs(item.files) do
            if f.unresolved then
              return true
            end
          end
          return false
        end
        return item.unresolved ~= nil
      end,
      run = function(items, ctx)
        local paths
        if ctx.nodes[1].kind ~= 'section' then
          paths = paths_of(vim.tbl_filter(function(f)
            return f.unresolved ~= nil
          end, files_of(items)))
        end
        require('perforated.resolve').run(ws, paths)
        view.tree.marks = {}
      end,
    },
    {
      id = 'get_latest',
      desc = 'Sync to latest revision',
      keys = { 'gs' },
      kinds = { opened_file = true },
      multi = true,
      footer = 43,
      when = function(item)
        return require('perforated.status').is_stale(item)
      end,
      run = function(items)
        require('perforated.ops').sync(ws, paths_of(files_of(items)))
      end,
    },
    {
      id = 'get_revision',
      desc = 'Sync to revision…',
      keys = { 'g@' },
      kinds = { opened_file = true },
      when = local_with_history,
      run = function(items)
        require('perforated.ops').pick_revision(ws, items[1].clientFile)
      end,
    },
    {
      id = 'get_latest_change',
      desc = 'Sync to latest revision',
      keys = { 'gs' },
      kinds = { change = true },
      footer = 43,
      when = function(item)
        return vim.iter(item.files or {}):any(require('perforated.status').is_stale)
      end,
      run = function(items)
        require('perforated.ops').sync(ws, paths_of(files_of(items)))
      end,
    },
    {
      id = 'get_latest_attention',
      desc = 'Sync these files to latest revision',
      keys = { 'gs' },
      kinds = { section = true },
      footer = 43,
      when = function(_, node)
        return node.id == 'sec:attention'
      end,
      run = function(_, ctx)
        require('perforated.ops').sync(
          ws,
          paths_of(vim.tbl_map(function(c)
            return c.item
          end, ctx.node.children or {}))
        )
      end,
    },
    {
      id = 'sync',
      desc = 'Sync workspace',
      keys = { 'gS' },
      p4v = { '<C-S-g>' },
      footer = 70,
      footer_when = function(item, node)
        return not on_item(item, node)
      end,
      run = function()
        require('perforated.ops').sync(ws, {}) -- asks for confirmation
      end,
    },
    {
      id = 'all_submitted',
      desc = 'All my submitted changelists',
      keys = { 'gn' },
      kinds = { section = true, submitted = true, submitted_all = true },
      when = function(_, node)
        return node.kind ~= 'section' or node.id == 'sec:submitted'
      end,
      run = all_submitted,
    },
    {
      id = 'sync_to_change',
      desc = 'Sync workspace to this CL',
      keys = { 'g@' },
      kinds = { submitted = true, have_cl = true },
      run = function(items)
        require('perforated.ops').sync_to_change(ws, items[1].change)
      end,
    },
    {
      id = 'integrate',
      desc = 'Integrate into this workspace',
      keys = { 'I' },
      kinds = { submitted = true },
      run = function(items)
        require('perforated.integrate').run(ws, items[1].change)
      end,
    },
    {
      id = 'describe',
      desc = 'Describe changelist',
      keys = { 'gd' },
      kinds = { change = true, submitted = true, shelf = true, have_cl = true },
      nomenu = true, -- `K` (View changelist) is the menu's entry; `gd` and `?` keep this
      run = function(items)
        require('perforated.views.describe').open(ws, items[1].change)
      end,
    },
    {
      id = 'swarm_copy',
      desc = 'Copy Swarm URL',
      keys = { 'gX' },
      kinds = { change = true, submitted = true, shelf = true, have_cl = true },
      when = function(item)
        return item and item.change ~= 'default'
      end,
      run = function(items)
        require('perforated.history').swarm(ws, items[1].change)
      end,
    },
    require('perforated.lookup').action(ws),
    {
      id = 'history',
      desc = 'File history',
      keys = { 'gh' },
      p4v = { '<C-t>' },
      kinds = { opened_file = true, shelved_file = true, submitted_file = true },
      run = function(items)
        local it = items[1]
        require('perforated.views.history').open(
          ws,
          it.depotFile or it.clientFile,
          { local_path = it.clientFile }
        )
      end,
    },
    {
      id = 'timelapse',
      desc = 'Time-lapse',
      keys = { 't' },
      p4v = { '<C-S-t>' },
      kinds = { opened_file = true, shelved_file = true, submitted_file = true },
      when = function(item)
        if item and item.status == 'submitted' then -- a revision of a submitted changelist
          return not require('perforated.history').deleted(item.action)
        end
        return item and item.action ~= 'add' and item.action ~= 'branch'
      end,
      run = function(items)
        local it = items[1]
        require('perforated.views.timelapse').open(
          ws,
          it.depotFile or it.clientFile,
          { rev = it.status == 'submitted' and tonumber(it.rev) or nil }
        )
      end,
    },
    {
      id = 'annotate',
      desc = 'Annotate',
      keys = { 'b' },
      kinds = { opened_file = true },
      when = function(item)
        return item and item.action ~= 'add' and item.action ~= 'branch' and item.clientFile ~= nil
      end,
      run = function(items)
        require('perforated.load').open('tabedit', items[1].clientFile)
        vim.schedule(function()
          require('perforated.views.annotate').open_buf(0)
        end)
      end,
    },
    {
      id = 'diff_shelved_workspace',
      desc = 'Diff shelved vs workspace file',
      keys = { 'w' },
      kinds = { shelved_file = true, shelf = true },
      footer = 11,
      run = function(items, ctx)
        local it = items[1]
        if ctx.node.kind == 'shelf' then
          return require('perforated.diff.tab').open_shelf_vs_workspace(ws, it.change, it.shelved)
        end
        local revs = require('perforated.revs')
        revs.where(ws, { it.depotFile }, function(map)
          local path = map[it.depotFile]
          local right = (path and vim.uv.fs_stat(path)) and { path = path }
            or { empty = 'not in workspace' }
          revs.diff(ws, { spec = it.depotFile .. '@=' .. it.change }, right)
        end)
      end,
    },
    {
      id = 'view_change',
      desc = 'View changelist',
      keys = { 'K' },
      kinds = {
        change = true,
        submitted = true,
        shelf = true,
        have_cl = true,
        submitted_file = true,
      },
      footer = 12,
      run = function(items)
        require('perforated.views.change_info').open(ws, items[1])
      end,
    },
    {
      id = 'diff_all',
      desc = 'Diff all files',
      keys = { 'D' },
      p4v = { '<C-d>' },
      kinds = vim.tbl_extend('force', CL_KINDS, FILE_KINDS),
      footer = 11,
      footer_when = function(_, node)
        return node ~= nil and CL_KINDS[node.kind] == true
      end,
      when = function(_, node)
        return node == nil or CL_KINDS[node.kind] or cl_node_of(view, node) ~= nil
      end,
      run = function(items, ctx)
        local node = ctx.node
        if node and not CL_KINDS[node.kind] then -- a file: its changelist, on that file
          return require('perforated.diff.tab').open_change(
            ws,
            cl_node_of(view, node).item,
            { focus = items[1].depotFile }
          )
        end
        require('perforated.diff.tab').open_change(ws, items[1])
      end,
    },
    {
      id = 'open',
      desc = 'Open file',
      keys = { 'o' },
      kinds = FILE,
      footer = 20,
      run = function(items)
        M.open_file(view, items[1].clientFile)
      end,
    },
    {
      id = 'revert',
      desc = 'Revert',
      keys = { 'r' },
      p4v = { '<C-r>' },
      kinds = { opened_file = true, change = true },
      multi = true,
      footer = 30,
      when = function(item)
        return item.files == nil or #item.files > 0
      end,
      run = function(items)
        local files = files_of(items)
        local what = #files == 1 and (files[1].clientFile or files[1].depotFile)
          or (#files .. ' files')
        if
          require('perforated.ui.prompt').confirm(
            ('Revert %s? Local changes will be lost.'):format(what),
            '&Revert\n&Cancel',
            2
          ) ~= 1
        then
          return
        end
        require('perforated.checkout').revert(ws, paths_of(files), false)
        view.tree.marks = {}
      end,
    },
    {
      id = 'revert_if_unchanged',
      desc = 'Revert if unchanged',
      keys = { 'gr' },
      kinds = { opened_file = true },
      multi = true,
      run = function(items)
        require('perforated.checkout').revert(ws, paths_of(files_of(items)), true)
        view.tree.marks = {}
      end,
    },
    {
      id = 'revert_unchanged',
      desc = 'Revert unchanged files',
      keys = { 'gr' },
      kinds = { change = true },
      multi = true,
      run = function(items)
        require('perforated.checkout').revert(ws, paths_of(files_of(items)), true)
        view.tree.marks = {}
      end,
    },
    {
      id = 'move',
      desc = 'Move to changelist',
      keys = { 'gm' },
      kinds = FILE,
      multi = true,
      footer = 40,
      run = function(items)
        require('perforated.checkout').pick_change(ws, function(cl)
          if not cl then
            return
          end
          cls.reopen(ws, paths_of(items), cl, function(res)
            if #res.errors > 0 and not res.stopped then
              notify('move failed: ' .. res.errors[1], vim.log.levels.ERROR)
            elseif not res.stopped then
              notify(
                ('moved %d file(s) to %s'):format(
                  #res.records,
                  cl == 'default' and 'default' or ('CL ' .. cl)
                )
              )
            end
            view.tree.marks = {}
            require('perforated.checkout').changed(ws, { files = paths_of(items) })
          end)
        end)
      end,
    },
    {
      id = 'move_all',
      desc = 'Move all files to another changelist',
      keys = { 'gm' },
      kinds = { change = true },
      multi = true,
      footer = 41,
      when = function(item)
        return item.files ~= nil and #item.files > 0
      end,
      run = function(items)
        local files, from = {}, {}
        for _, it in ipairs(items) do
          if it.files and #it.files > 0 then
            vim.list_extend(files, it.files)
            from[it.change] = true
          end
        end
        local names = vim.tbl_map(function(c)
          return c == 'default' and 'default' or ('CL ' .. c)
        end, vim.tbl_keys(from))
        table.sort(names)
        require('perforated.checkout').pick_change(ws, function(cl)
          if not cl then
            return
          end
          cls.reopen(ws, paths_of(files), cl, function(res)
            if #res.errors > 0 and not res.stopped then
              notify('move failed: ' .. res.errors[1], vim.log.levels.ERROR)
            elseif not res.stopped then
              notify(
                ('moved %d file(s) from %s to %s'):format(
                  #res.records,
                  table.concat(names, ', '),
                  cl == 'default' and 'default' or ('CL ' .. cl)
                )
              )
            end
            view.tree.marks = {}
            require('perforated.checkout').changed(ws, { files = paths_of(files) })
          end)
        end, {
          title = ('Move %d file(s) from %s to'):format(#files, table.concat(names, ', ')),
          exclude = from,
        })
      end,
    },
    {
      id = 'yank',
      desc = 'Copy CL number',
      keys = { 'y' },
      kinds = { change = true, submitted = true, have_cl = true },
      when = function(item)
        return item.change ~= 'default'
      end,
      run = function(items)
        local text = items[1].change
        vim.fn.setreg('"', text)
        pcall(vim.fn.setreg, '+', text)
        notify('copied ' .. text)
      end,
    },

    -- Changelists
    {
      id = 'new_change',
      desc = 'New changelist',
      keys = { 'c' },
      p4v = { '<C-n>' },
      footer = 50,
      run = function()
        require('perforated.views.change_editor').new(ws)
      end,
    },
    {
      id = 'delete_change',
      desc = 'Delete changelist',
      keys = { 'dd' }, -- `d` waits for the second `d` only on changelists (ui/keys.lua)
      kinds = { change = true },
      -- Opened files too: ops.delete_change asks whether to move them to default or revert them.
      when = function(item)
        return item.change ~= 'default'
          and (item.mine ~= false or require('perforated.config').get().change.allow_force)
      end,
      run = function(items)
        require('perforated.ops').delete_change(ws, items[1].change)
      end,
    },
    {
      id = 'edit_description',
      desc = 'Edit description',
      keys = { 'i' },
      kinds = { change = true, submitted = true, have_cl = true },
      footer = 51,
      when = function(item)
        return item.change ~= 'default' and (item.mine ~= false)
      end,
      run = function(items, ctx)
        require('perforated.views.change_editor').edit(ws, items[1].change, {
          submitted = ctx.node and (ctx.node.kind == 'submitted' or ctx.node.kind == 'have_cl'),
        })
      end,
    },

    -- Reconcile
    {
      id = 'reconcile_apply',
      desc = 'Open for add / edit / delete as found',
      keys = { 'a' },
      kinds = { reconcile_file = true },
      multi = true,
      footer = 10,
      run = function(items)
        apply_reconcile(items)
        view.tree.marks = {}
      end,
    },
    {
      id = 'reconcile_apply_all',
      desc = 'Reconcile: open every file found',
      keys = { 'a' },
      kinds = { section_reconcile = true },
      footer = 10,
      when = function()
        return view.reconcile.state == 'done' and #(view.reconcile.recs or {}) > 0
      end,
      run = function()
        local recs = view.reconcile.recs
        local n = { edit = 0, add = 0, delete = 0 }
        for _, r in ipairs(recs) do
          local k = n[r.action] and r.action or 'edit'
          n[k] = n[k] + 1
        end
        local parts = {}
        for _, k in ipairs({ 'edit', 'add', 'delete' }) do
          if n[k] > 0 then
            parts[#parts + 1] = ('%d %s'):format(n[k], k)
          end
        end
        local msg = ('Open %d file(s) found by the reconcile scan? (%s)'):format(
          #recs,
          table.concat(parts, ', ')
        )
        if require('perforated.ui.prompt').confirm(msg, '&Open\n&Cancel', 1) ~= 1 then
          return
        end
        apply_reconcile(vim.list_slice(recs))
        view.tree.marks = {}
      end,
    },
    {
      id = 'reconcile_diff',
      desc = 'Diff against have revision',
      keys = { 'd' },
      kinds = { reconcile_file = true },
      footer = 11,
      run = function(items)
        M.diff_reconcile(ws, items[1])
      end,
    },
    {
      id = 'reconcile_open',
      desc = 'Open file',
      keys = { 'o' },
      kinds = { reconcile_file = true },
      footer = 20,
      when = function(item)
        return item.action ~= 'delete'
      end,
      run = function(items)
        M.open_file(view, items[1].clientFile)
      end,
    },
    {
      id = 'reconcile_cancel',
      desc = 'Cancel scan',
      keys = { 'x' },
      kinds = { loading = true, section_reconcile = true },
      nomenu = true,
      when = function()
        return view.reconcile.state == 'running'
      end,
      run = function()
        -- Stops p4 itself (the scan's callback then resets the section).
        require('perforated.jobs').cancel(view.reconcile.job)
      end,
    },
    {
      id = 'reconcile_rescan',
      desc = 'Reconcile: scan again',
      keys = { 'r' },
      kinds = { section_reconcile = true, reconcile_file = true, loading = true },
      footer = 12,
      when = function(_, node)
        return (node.kind ~= 'loading' or (node.id or ''):match('^r:') ~= nil)
          and view.reconcile.state ~= 'running'
      end,
      run = function()
        view.tree.folds['sec:reconcile'] = true
        M.scan_reconcile(view)
      end,
    },
    {
      id = 'reconcile_scope',
      desc = 'Reconcile: set the paths to scan',
      keys = { 'p' },
      kinds = { section_reconcile = true, reconcile_file = true, loading = true },
      when = function(_, node)
        return node.kind ~= 'loading' or (node.id or ''):match('^r:') ~= nil
      end,
      run = function()
        local cur = M.join_scope(M.reconcile_scope(ws))
        require('perforated.ui.prompt').input({
          prompt = 'Reconcile paths (space-separated; `\\ ` or quotes keep a space; empty = whole client): ',
          default = cur,
          completion = 'dir',
        }, function(input)
          if input == nil then
            return
          end
          ws.reconcile_scope = M.split_scope(input)
          view.tree.folds['sec:reconcile'] = true
          M.scan_reconcile(view)
        end)
      end,
    },

    -- Quickfix
    {
      id = 'to_qf',
      desc = 'Send to quickfix',
      keys = { 'Q' },
      nomenu = 'layout', -- a key everywhere; in the menu on changelists
      multi = true,
      footer = 60,
      -- in the footer on a changelist or file, not a shelved one (nor on a section)
      footer_when = function(item, node)
        return on_item(item, node) and node.kind ~= 'shelf' and node.kind ~= 'shelved_file'
      end,
      run = function(items, ctx)
        M.to_qf(view, items, ctx, false)
      end,
    },
    {
      id = 'to_loclist',
      desc = 'Send to location list',
      keys = { 'gQ' },
      nomenu = 'layout',
      multi = true,
      run = function(items, ctx)
        M.to_qf(view, items, ctx, true)
      end,
    },
  }
  -- `A`: edit the description from its end (next to `i`; not in the menu).
  for _, a in ipairs(list) do
    if a.id == 'edit_description' then
      table.insert(list, require('perforated.views.change_editor').at_end_action(a))
      break
    end
  end
  -- Files of the recent submitted changelists (as in :P4 changes).
  return vim.list_extend(list, require('perforated.views.changes').file_actions(ws))
end

--- The `.` menus of a changelist and of an opened file, in this order (`'-'` separates
--- groups). Actions not listed (send to quickfix / location list on a file) keep their keys
--- but aren't offered there; describe (`gd`) is in no menu of this view.
M.MENU_LAYOUT = {
  change = {
    { 'submit', 'Submit…' },
    '-',
    'view_change',
    'diff_all',
    'edit_description',
    'yank',
    { 'swarm_copy', 'Copy Swarm URL' },
    'to_qf',
    'get_latest_change',
    'delete_change',
    '-',
    'revert_unchanged',
    { 'revert', 'Revert files' },
    'resolve',
    'move_all',
    '-',
    { 'shelve', 'Shelve files' },
    { 'unshelve', 'Unshelve files' },
    'delete_shelved_change',
    '-',
    { 'new_change', 'Create new changelist' },
    { 'sync', 'Sync entire workspace' },
    { 'switch_client', 'Switch client' },
  },
}

M.MENU_LAYOUT.opened_file = {
  'open',
  'get_latest',
  'get_revision',
  '-',
  'revert_if_unchanged',
  'revert',
  'resolve', -- only on an unresolved file (its `when`)
  { 'move', 'Move to another changelist' },
  'shelve',
  '-',
  'diff',
  'diff_revision',
  '-',
  'history',
  'annotate',
  { 'timelapse', 'Time-lapse view' },
  '-',
  'mark',
  '-',
  { 'new_change', 'Create new changelist' },
  { 'sync', 'Sync entire workspace' },
  { 'switch_client', 'Switch client' },
}
-- Recent submitted changelists and their files: the same menus as in :P4 changes.
M.MENU_LAYOUT.submitted = require('perforated.views.changes').MENU_LAYOUT.submitted
M.MENU_LAYOUT.submitted_file = require('perforated.views.changes').MENU_LAYOUT.submitted_file
-- A shelved file: its operations first, then the client's (like an opened file).
M.MENU_LAYOUT.shelved_file = {
  'diff_shelved',
  'diff_shelved_workspace',
  '-',
  { 'unshelve', 'Unshelve file' },
  { 'delete_shelved', 'Delete shelved file' },
  '-',
  'history',
  { 'timelapse', 'Time-lapse view' },
  '-',
  'mark',
  '-',
  { 'new_change', 'Create new changelist' },
  { 'sync', 'Sync entire workspace' },
  { 'switch_client', 'Switch client' },
}

--- Send nodes (files, CLs, sections) to the quickfix / location list.
function M.to_qf(view, _, ctx, loclist)
  local qf = require('perforated.ui.qf')
  local recs, shelved = {}, {}
  local function add(node)
    if node.item and (node.item.clientFile or node.item.depotFile) and not node.children then
      recs[#recs + 1] = node.item
      shelved[node.item] = node.kind == 'shelved_file' or nil
    end
    for _, ch in ipairs(node.children or {}) do
      add(ch)
    end
  end
  for _, n in ipairs(ctx.nodes) do
    add(n)
  end
  local qitems = {}
  for _, r in ipairs(recs) do
    -- Local path; other clients' files (`//client/path`) and shelved files open from the depot.
    if r.clientFile and r.clientFile:match('^/[^/]') then
      qitems[#qitems + 1] = qf.item(
        r.clientFile,
        ('%-10s %s'):format(r.action or '', r.change and ('CL ' .. r.change) or ''),
        {
          depotFile = r.depotFile,
          change = r.change,
          action = r.action,
          kind = 'client_view',
        }
      )
    elseif not shelved[r] then
      local spec = r.haveRev and (r.depotFile .. '#' .. r.haveRev) or r.depotFile
      qitems[#qitems + 1] = qf.item(
        'perforated://' .. spec,
        ('%-10s %s'):format(r.action or '', r.change and ('CL ' .. r.change) or ''),
        { depotFile = r.depotFile, change = r.change, action = r.action, kind = 'depot' }
      )
    else
      local spec = r.change and (r.depotFile .. '@=' .. r.change) or r.depotFile
      qitems[#qitems + 1] = qf.item(
        'perforated://' .. spec,
        ('%-10s shelved in CL %s'):format(r.action or '', r.change or '?'),
        {
          depotFile = r.depotFile,
          change = r.change,
          kind = 'shelved',
        }
      )
    end
  end
  vim.cmd('wincmd p')
  qf.set({
    title = 'P4 · ' .. (view.ws:client() or view.ws.key),
    kind = 'client_view',
    items = qitems,
    loclist = loclist,
  })
end

-- -------------------------------------------------------------------------------------------
-- Window management
-- -------------------------------------------------------------------------------------------

--- The window showing the view: the current one if it does, else the one it was opened in,
--- else any (in any tab).
---@return integer?
local function view_win(view)
  local cur = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(cur) == view.buf then
    return cur
  end
  if
    view.win
    and vim.api.nvim_win_is_valid(view.win)
    and vim.api.nvim_win_get_buf(view.win) == view.buf
  then
    return view.win
  end
  return vim.fn.win_findbuf(view.buf)[1]
end

function M.update_footer(view)
  local border = view.footer_border and vim.api.nvim_win_is_valid(view.footer_border)
  if view.footer or border then
    -- The view's own cursor: a refresh may finish while another window is current.
    local win = view_win(view)
    local row = win and vim.api.nvim_win_get_cursor(win)[1]
    local chunks = keys.footer(view.actions, row and view.tree:node_at(row))
    if view.footer then
      view.footer:set(chunks)
    else
      pcall(
        vim.api.nvim_win_set_config,
        view.footer_border,
        { footer = chunks, footer_pos = 'right' }
      )
    end
  end
end

--- (Re)attach the key footer to the view's window.
local function attach_footer(view, win)
  require('perforated.views.base').esc_closes(view.buf, win, function()
    M.close(view)
  end)
  -- In a float, the keys go in its border (like other pop-ups): a footer float would sit under
  -- it (footers are layered for normal windows) and cover the last line.
  local float = vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= ''
  view.footer_border = float and win or nil
  if float then
    if view.footer then
      view.footer:detach()
      view.footer = nil
    end
    return
  end
  if view.footer then
    if view.footer.win == win and view.footer:alive() then
      return
    end
    view.footer:detach()
  end
  view.footer = require('perforated.ui.footer').attach(win)
end

--- Open a file from the view: in the window the user came from (previous tab when the view
--- has its own tab) or another file window of its tab, else a new tab. Never in a diff side
--- (`base.file_win`): the file would show as a diff against the other side.
function M.open_file(view, path)
  if not path or not path:match('^/') then
    return notify('no local file', vim.log.levels.WARN)
  end
  local origin = require('perforated.views.base').file_win(view.origin_win)
  if origin then
    vim.api.nvim_set_current_win(origin)
    require('perforated.load').open('edit', path)
  else
    require('perforated.load').open('tabnew', path)
    require('perforated.views.base').code_win(vim.api.nvim_get_current_win())
  end
end

function M.close(view)
  if view.footer then
    view.footer:detach()
    view.footer = nil
  end
  local win = view_win(view)
  if view.kind == 'tab' and win and #vim.api.nvim_list_tabpages() > 1 then
    local tab = vim.api.nvim_win_get_tabpage(win)
    pcall(vim.cmd, 'tabclose ' .. vim.api.nvim_tabpage_get_number(tab))
  elseif
    win
    and (
      vim.api.nvim_win_get_config(win).relative ~= '' -- a float can always go
      or require('perforated.views.base').normal_wins() > 1
    )
  then
    pcall(vim.api.nvim_win_close, win, true)
  else
    vim.cmd('enew')
  end
end

---@param buf integer
---@param kind 'tab'|'float'|'split'
---@return integer win
local function show(buf, kind)
  if kind == 'float' then
    local w = math.floor(vim.o.columns * 0.8)
    local h = math.floor(vim.o.lines * 0.8)
    local win = vim.api.nvim_open_win(buf, true, {
      relative = 'editor',
      row = math.floor((vim.o.lines - h) / 2) - 1,
      col = math.floor((vim.o.columns - w) / 2),
      width = w,
      height = h,
      border = 'rounded',
      title = ' Perforce ',
      title_pos = 'center',
    })
    require('perforated.ui.stack').register(win)
    return win
  elseif kind == 'split' then
    vim.cmd('topleft vsplit')
    require('perforated.ui.win').set_width(0, math.max(60, math.floor(vim.o.columns * 0.35)))
  else
    vim.cmd('tabnew')
    local scratch = vim.api.nvim_get_current_buf()
    vim.api.nvim_win_set_buf(0, buf)
    if scratch ~= buf then
      pcall(vim.api.nvim_buf_delete, scratch, { force = true })
    end
    return vim.api.nvim_get_current_win()
  end
  vim.api.nvim_win_set_buf(0, buf)
  return vim.api.nvim_get_current_win()
end

--- Pick another of the user's clients and show it in this view's window. The switch is
--- checked first (`opened -m 1` with the new client fails as p4 would, e.g. for a client bound
--- to another host); on failure p4's message is shown and the view keeps its client.
---@param view table
function M.switch_client(view)
  local ws = view.ws
  cls.clients(ws, function(list, err)
    if not list then
      return notify('could not list clients: ' .. tostring(err), vim.log.levels.ERROR)
    end
    if #list == 0 then
      return notify('no clients found for ' .. tostring(ws:user()), vim.log.levels.WARN)
    end
    local current = ws:client()
    require('perforated.picker').pick({
      title = 'Switch client',
      items = list,
      format = function(c)
        return ('%s %-32s %s  %s'):format(
          c.client == current and '*' or ' ',
          c.client,
          (c.Host and c.Host ~= '') and ('@' .. c.Host) or '',
          c.Stream or c.Root or ''
        )
      end,
      preview = function(c)
        local out = {
          'Client:  ' .. c.client,
          'Root:    ' .. (c.Root or ''),
          'Host:    ' .. ((c.Host and c.Host ~= '') and c.Host or '(any)'),
        }
        if c.Stream then
          out[#out + 1] = 'Stream:  ' .. c.Stream
        end
        out[#out + 1] = ''
        vim.list_extend(out, vim.split(vim.trim(c.Description or ''), '\n', { plain = true }))
        return out
      end,
      on_choice = function(chosen)
        local c = chosen and chosen[1]
        if not c or c.client == current then
          return
        end
        local target = require('perforated.core.workspace').for_client(ws, c.client)
        target:run({ 'opened', '-m', '1' }, {}, function(res)
          if #res.errors > 0 or (not res.ok and #res.records == 0) then
            local msg = res.errors[1] or vim.trim(res.stderr or '')
            return notify(
              ('cannot switch to %s: %s'):format(c.client, msg ~= '' and msg or 'p4 failed'),
              vim.log.levels.ERROR
            )
          end
          local win = view_win(view)
          if not win then
            return
          end
          local old = view.buf
          local new = M.open(target, { kind = view.kind, win = win })
          new.origin_win = view.origin_win -- files still open where the user came from
          if vim.api.nvim_buf_is_valid(old) and old ~= (views[target.key] or {}).buf then
            pcall(vim.api.nvim_buf_delete, old, { force = true })
          end
          notify('switched to client ' .. c.client)
        end)
      end,
    })
  end)
end

--- Open (or focus) the client view of a workspace.
---@param ws perforated.Workspace
---@param opts { kind: ('tab'|'float'|'split')?, win: integer? }?  win: show it in that window
function M.open(ws, opts)
  local kind = (opts and opts.kind) or require('perforated.config').get().client_view.kind
  local origin = vim.api.nvim_get_current_win()
  local view = views[ws.key]
  if view and vim.api.nvim_buf_is_valid(view.buf) then
    local win = view_win(view)
    if opts and opts.win and win ~= opts.win then
      vim.api.nvim_win_set_buf(opts.win, view.buf)
      win = opts.win
    end
    if win then
      vim.api.nvim_set_current_win(win)
      view.win = win
    else
      view.kind = kind
      view.win = show(view.buf, kind)
    end
    attach_footer(view, view.win)
    -- `:P4` typed inside the view keeps the window files were opened from, and so does `:P4`
    -- from a diff tab (files never open in a diff side).
    if
      vim.api.nvim_win_get_buf(origin) ~= view.buf
      and not require('perforated.views.base').is_diff_win(origin)
    then
      view.origin_win = origin
    end
    M.refresh(view)
    return view
  end

  -- Background checks normally start with the first Perforce file buffer; the view alone
  -- (`:P4` in a fresh Neovim) must catch changes made elsewhere too.
  require('perforated.poll').start(ws)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'hide'
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, 'perforated://client/' .. (ws:client() or ws.key))
  vim.b[buf].perforated_ws = ws.key
  require('perforated.hl').setup()
  view = {
    ws = ws,
    buf = buf,
    kind = kind,
    scope = 'client',
    origin_win = origin,
    reconcile = { state = 'idle' },
  }
  views[ws.key] = view
  view.tree = require('perforated.ui.tree').new(buf)
  view.actions = actions(view)
  view.menu_layout = M.MENU_LAYOUT
  if opts and opts.win and vim.api.nvim_win_is_valid(opts.win) then
    vim.api.nvim_win_set_buf(opts.win, buf)
    vim.api.nvim_set_current_win(opts.win)
    view.win = opts.win
  else
    view.win = show(buf, kind)
  end
  vim.wo[view.win][0].cursorline = true
  vim.wo[view.win][0].wrap = false
  vim.wo[view.win][0].number = false
  vim.wo[view.win][0].relativenumber = false
  vim.wo[view.win][0].signcolumn = 'no'
  vim.wo[view.win][0].foldcolumn = '0'
  attach_footer(view, view.win)
  keys.attach(buf, view.actions, view)

  -- Skeleton first (instant), then data.
  M.update_bar(view, true)
  view.tree:set({
    { id = 'sec:loading', kind = 'loading', text = { { 'loading…', 'PerforatedLoading' } } },
  })
  M.update_footer(view)

  local group = vim.api.nvim_create_augroup('perforated.client.' .. buf, { clear = true })
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = buf,
    callback = function()
      M.update_footer(view)
    end,
  })
  -- Changes made elsewhere (check-out, revert, …) refresh a visible view: only what the
  -- events say changed, or everything (the poll's news, :P4 refresh, events naming nothing).
  local owed = nil
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = 'PerforatedChanged',
    callback = function(ev)
      local d = ev.data or {}
      -- Visible in any tab (the default kind gives the view its own tab).
      if d.ws ~= ws.key or #vim.fn.win_findbuf(buf) == 0 then
        return
      end
      local what
      if (d.files or d.changes) and (not d.source or d.source == 'poll') then
        what = {
          files = d.source == 'poll' and d.files and still_opened(ws, d.files) or d.files,
          changes = d.changes,
          keep_markers = d.keep_markers,
          submitted = d.submitted,
          -- A submitted changelist's new description: the Sync CL line too, if it is that one.
          have = d.submitted and d.change ~= nil and view.data and view.data.have and tostring(
            view.data.have.change
          ) == tostring(d.change) or nil,
        }
      else
        what = d.source == 'poll' and POLLED or d.source == 'refresh' and FRESH or FULL
      end
      if owed then
        owed = merge_what(owed, what)
        return
      end
      owed = what
      vim.defer_fn(function()
        local w = owed
        owed = nil
        M.refresh(view, w)
      end, 150)
    end,
  })
  -- Each background check: files edited since their marker was asked (their local stats
  -- differ, an edit outside Neovim too) are asked again, only those.
  require('perforated.poll').on_probe('client:' .. buf, function(pws)
    if pws == ws then
      M.recheck_touched(view)
    end
  end)
  -- Saving an opened file updates its changed/unchanged marker (one `p4 diff -sa` for it).
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    callback = function(ev)
      local st = require('perforated.buffer').get(ev.buf)
      if not st or st.ws ~= ws or not (st.rec and st.rec.action) then
        return
      end
      if not view.data or not view.data.modified then
        return
      end
      local modified = require('perforated.modified')
      modified.markers(ws, { st.rec }, { fresh = true }, function(set)
        local d = view.data
        if not set or not d or not d.modified or not vim.api.nvim_buf_is_valid(buf) then
          return
        end
        d.modified[st.key] = set[st.key]
        d.overlay = modified.overlay(ws)
        view.tree:set(build(view, d))
      end)
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = buf,
    callback = function()
      views[ws.key] = nil
      require('perforated.poll').on_probe('client:' .. buf, nil)
      if view.footer then
        view.footer:detach()
      end
      if view.reconcile.state == 'running' then
        require('perforated.jobs').cancel(view.reconcile.job)
      end
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })
  -- The footer belongs to the view, not the window: drop it when another buffer takes the
  -- window, restore it when the view comes back.
  vim.api.nvim_create_autocmd('BufWinLeave', {
    group = group,
    buffer = buf,
    callback = function()
      if view.footer then
        view.footer:detach()
        view.footer = nil
      end
    end,
  })
  -- The footer's window closed while the view still shows in another (`:split`, then `:only`
  -- or `:close` on the first): the footer moves there.
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(ev)
      if tonumber(ev.match) ~= view.win then
        return
      end
      vim.schedule(function()
        local win = vim.api.nvim_buf_is_valid(buf) and view_win(view)
        if win and win ~= view.win then
          view.win = win
          attach_footer(view, win)
          M.update_footer(view)
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd('BufWinEnter', {
    group = group,
    buffer = buf,
    callback = function()
      view.win = vim.api.nvim_get_current_win()
      attach_footer(view, view.win)
      M.update_footer(view)
      if view.bar then
        vim.wo[view.win][0].winbar = view.bar
      end
    end,
  })
  M.refresh(view)
  -- FileType last and after the first paint: user/plugin FileType handlers and the runtime
  -- search for ftplugin/syntax files can take several ms (`:h lua-plugin`: "as late as
  -- possible").
  vim.schedule(function()
    if vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].filetype = 'perforated'
    end
  end)
  return view
end

--- Test helper: the view of a workspace.
function M._get(ws_key)
  return views[ws_key]
end

M._actions = actions -- for the generated help (scripts/gen_doc.lua)

--- The `?` help's sections (ui/keys.lua `help_rows`), also used by the generated help.
---@type perforated.HelpSection[]
M.HELP_SECTIONS = {
  {
    'Move around',
    {
      'expand',
      'enter',
      'collapse',
      'next_section',
      'prev_section',
      'goto_pending',
      'goto_submitted',
      'refresh',
      'close',
    },
  },
  { 'Select', { 'mark', 'unmark_all', 'menu', 'help' } },
  { 'Workspace', { 'switch_client', 'scope', 'sync', 'lookup', 'all_submitted' } },
  {
    'Changelists',
    {
      'new_change',
      'edit_description',
      'edit_description_end',
      'view_change',
      'diff_all',
      'submit',
      'move_all',
      'delete_change',
      'yank',
      'swarm_copy',
      'describe',
    },
  },
  {
    'Files',
    {
      'open',
      'diff',
      'diff_revision',
      'revert',
      { 'revert_if_unchanged', 'Revert if unchanged (on a changelist: its unchanged files)' },
      'revert_unchanged',
      'move',
      'history',
      'timelapse',
      'annotate',
    },
  },
  {
    'Shelves',
    {
      'shelve',
      'unshelve',
      'diff_shelved',
      'diff_shelved_workspace',
      'delete_shelved',
      { 'delete_shelved_change', 'Delete shelved files (on a changelist)' },
    },
  },
  {
    'Sync and merge',
    {
      { 'get_latest', 'Sync to latest revision (file, changelist or section)' },
      'get_latest_change',
      'get_latest_attention',
      { 'get_revision', 'Sync to revision… (file) / sync workspace to this CL (changelist)' },
      'sync_to_change',
      'resolve',
      'integrate',
    },
  },
  {
    'Reconcile',
    {
      { 'reconcile_apply', 'Open for add / edit / delete as found (on the header: every file)' },
      'reconcile_apply_all',
      { 'reconcile_diff', 'Diff a found file (have revision, not in depot, deleted locally)' },
      { 'reconcile_open', 'Open a found file' },
      'reconcile_rescan',
      'reconcile_scope',
      'reconcile_cancel',
    },
  },
  { 'Quickfix', { 'to_qf', 'to_loclist' } },
  { 'Submitted files', { 'open_revision', 'diff_file', 'diff_file_revision' } },
}

return M
