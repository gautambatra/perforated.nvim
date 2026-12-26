# perforated.nvim — Developer Guide

This guide has two parts:

- **Part I — Writing Neovim plugins.** What a plugin is, how Neovim finds and loads it, the Lua
  APIs you'll use, and the traps that bite everyone once. It uses this plugin's code as its
  examples, so it doubles as a gentle introduction to the codebase.
- **Part II — This codebase.** The design goals, the architecture, a walk through the main
  flows, a module-by-module reference, the data model, conventions, and the testing and
  debugging tools.

It assumes you can read Lua and know roughly what Perforce is (a [glossary](#29-perforce-glossary)
is at the end). Neovim 0.11.3 is the minimum version (`vim.system` ignores `env` with
`clear_env` before that, so p4 would start with an empty environment); features from 0.12 are
used when present.

---

## Contents

**Part I — Writing Neovim plugins**

1. [What a Neovim plugin is](#1-what-a-neovim-plugin-is)
2. [How Neovim loads a plugin](#2-how-neovim-loads-a-plugin)
3. [The Lua API in one tour](#3-the-lua-api-in-one-tour)
4. [Buffers, windows and tabs](#4-buffers-windows-and-tabs)
5. [Autocommands and events](#5-autocommands-and-events)
6. [Commands and keymaps](#6-commands-and-keymaps)
7. [Highlights, extmarks and decorations](#7-highlights-extmarks-and-decorations)
8. [Floats, splits, winbars and statuslines](#8-floats-splits-winbars-and-statuslines)
9. [Asynchronous work: never block the editor](#9-asynchronous-work-never-block-the-editor)
10. [Configuration conventions](#10-configuration-conventions)
11. [Help files, health checks and integrations](#11-help-files-health-checks-and-integrations)
12. [Performance: startup, memory, rendering](#12-performance-startup-memory-rendering)
13. [Testing a plugin](#13-testing-a-plugin)
14. [Traps we fell into (so you don't have to)](#14-traps-we-fell-into)

**Part II — This codebase**

15. [Goals and design principles](#15-goals-and-design-principles)
16. [Repository layout](#16-repository-layout)
17. [Architecture](#17-architecture)
18. [Walkthroughs: what happens when…](#18-walkthroughs-what-happens-when)
19. [Module reference](#19-module-reference)
20. [Data model](#20-data-model)
21. [Conventions](#21-conventions)
22. [Recipes: adding things](#22-recipes-adding-things)
23. [Testing](#23-testing)
24. [Benchmarks and performance budgets](#24-benchmarks-and-performance-budgets)
25. [Debugging](#25-debugging)
26. [Documentation](#26-documentation)
27. [Continuous integration](#27-continuous-integration)
28. [Known limitations and ideas](#28-known-limitations-and-ideas)
29. [Perforce glossary](#29-perforce-glossary)

---

# Part I — Writing Neovim plugins

## 1. What a Neovim plugin is

A Neovim plugin is **a directory on Neovim's `runtimepath`** (`:set rtp?`). Neovim treats a
few subdirectory names specially:

| Directory | What Neovim does with it |
|---|---|
| `plugin/` | Every `*.lua` / `*.vim` file is **run once at startup** (after your config). |
| `lua/` | Nothing on its own: it's where `require('x.y')` looks (`lua/x/y.lua` or `lua/x/y/init.lua`). |
| `doc/` | Help files (`:h`). `:helptags` builds the index; plugin managers do it for you. |
| `ftplugin/`, `syntax/`, `indent/` | Run when a buffer gets that filetype. |
| `after/` | Same as above but runs later (to override other plugins). |
| `lua/<other>/…` | You can add modules to other plugins' namespaces — e.g. a lualine component in `lua/lualine/components/`. |

A plugin manager (lazy.nvim, packer, vim-plug, or the built-in `packadd` / `vim.pack`) clones
the repository somewhere and adds that directory to `runtimepath`. That's all "installing" is.

This plugin's shape:

```
plugin/perforated.lua          -- runs at startup: defines :P4, <Plug> maps, one autocmd
lua/perforated/…               -- the code, loaded on demand with require()
lua/lualine/components/…       -- an optional lualine component
doc/perforated.txt             -- :h perforated (generated)
```

There's no `init.lua` at the top level and no `setup()` call is needed: the `plugin/` file does
the minimum, and everything else loads when first used.

## 2. How Neovim loads a plugin

**At startup**, Neovim sources your config, then every file in every `plugin/` directory on
the runtimepath. Whatever `plugin/*.lua` does costs startup time for *every* user on *every*
start, even people who never use the plugin that day. So `plugin/` files should only
**register entry points** — commands, mappings, a couple of autocommands — and never
`require()` heavy code at top level.

**Lua modules load on `require()`**. The first `require('perforated.buffer')` finds
`lua/perforated/buffer.lua`, runs it, and caches the returned table in
`package.loaded['perforated.buffer']`. Later `require`s return the cached table. That's the
whole lazy-loading mechanism: put the `require` inside the function that needs the module.

```lua
-- plugin/perforated.lua: cheap. The gate module is only loaded when a file is opened.
vim.api.nvim_create_autocmd({ 'BufReadPost', 'BufNewFile' }, {
  group = group,
  callback = function(ev)
    require('perforated.gate').on_buf(ev)
  end,
})
```

**Plugin managers can defer loading** (lazy.nvim's `event`, `cmd`, `keys`). That's useful for
plugins that only act on demand, but this one must see files as they open (to attach to
them), so the README tells users not to lazy-load it on `cmd`/`keys`. Because `plugin/` is
tiny and nothing else loads outside a workspace, loading at startup costs well under a
millisecond anyway (measured by `make bench`).

**Loading after startup.** If a plugin manager loads the plugin late (`event = 'VeryLazy'`),
files may already be open. `plugin/perforated.lua` handles that: if `vim.v.vim_did_enter` is
1, it runs the handler for every loaded buffer.

**Guard against double loading** with a global flag (`vim.g.loaded_perforated`), and check the
Neovim version up front (`vim.fn.has('nvim-0.11.3')`), returning quietly on older versions.

## 3. The Lua API in one tour

Neovim exposes several layers to Lua. You'll use all of them:

| Namespace | What it is | Example |
|---|---|---|
| `vim.api.nvim_*` | The core API (same as over RPC). Fast, precise, verbose. | `vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)` |
| `vim.fn.*` | Every Vimscript function. | `vim.fn.bufnr(path)`, `vim.fn.confirm(...)` |
| `vim.cmd` | Run an Ex command. | `vim.cmd('tabnew')`, `vim.cmd.redraw()` |
| `vim.o`, `vim.bo[buf]`, `vim.wo[win]`, `vim.go` | Options (global / buffer / window). | `vim.bo[buf].modifiable = false` |
| `vim.g`, `vim.b[buf]`, `vim.w[win]`, `vim.t` | Variables (global / buffer / window / tab). | `vim.b[buf].perforated_ws = key` |
| `vim.keymap.set` | Mappings (a friendly wrapper over `nvim_set_keymap`). | `vim.keymap.set('n', 'q', close, { buffer = buf })` |
| `vim.uv` | libuv: timers, file system, processes, threads. | `vim.uv.new_timer()`, `vim.uv.fs_stat(p)` |
| `vim.system` | Run a process asynchronously (built on libuv). | `vim.system({ 'p4', 'info' }, opts, on_exit)` |
| `vim.schedule` | Run a function on the main loop, soon. | from a libuv callback into the editor |
| `vim.fs`, `vim.json`, `vim.text`, `vim.lsp`, `vim.ui`, `vim.filetype` | Utilities. | `vim.json.decode(line)`, `vim.text.diff(a, b)` |

Some habits that save time:

- **Numbers are handles.** Buffers, windows and tabpages are integers. `0` usually means
  "current". Always check validity (`nvim_buf_is_valid`, `nvim_win_is_valid`) in callbacks
  that run later — the user may have closed things.
- **`vim.bo[buf].x`** only works for buffer options, **`vim.wo[win].x`** for window options.
  Some options are *global-local* (see [§14](#14-traps-we-fell-into)).
- **Set window options with `vim.wo[win][0].x = …`** (`:setlocal`). Plain `vim.wo[win].x = …`
  is `:set`: it also changes the *global* default that every new window and newly shown
  buffer starts from.
- **`vim.fn` returns Vimscript types**: 0/1 for booleans, `''` for "nothing".
  `vim.fn.executable(x) == 1`, not `if vim.fn.executable(x) then`.
- **Type annotations** (`---@param`, `---@class`) are read by lua-language-server; this
  codebase uses them throughout. They're comments — they cost nothing at runtime.

## 4. Buffers, windows and tabs

A **buffer** is text (usually a file). A **window** shows a buffer. A **tabpage** is a set of
windows. One buffer can be in several windows; closing a window doesn't delete its buffer
(unless `bufhidden=wipe`).

**Scratch buffers** hold plugin UI (a tree view, a panel, a popup):

```lua
local buf = vim.api.nvim_create_buf(false, true)   -- unlisted, scratch
vim.bo[buf].bufhidden = 'wipe'                       -- deleted when no window shows it
vim.bo[buf].buftype = 'nofile'                       -- not a file: :w does nothing
vim.bo[buf].modifiable = false                       -- flip to true while you write to it
```

Useful `buftype` values: `nofile` (plugin UI), `acwrite` (writing runs your `BufWriteCmd`
— used for editable specs), `prompt`, `terminal`.

**Virtual files via URIs.** A plugin can own a URI scheme. Register a `BufReadCmd` for the
pattern and fill the buffer yourself when it's opened. This plugin serves any depot revision
as `perforated:////depot/path/file.c#3` (see `uri.lua`): `:e` that name and the plugin runs
`p4 print` asynchronously and fills the buffer when the content arrives.

**Reading and writing lines** is `nvim_buf_get_lines` / `nvim_buf_set_lines` (0-based,
end-exclusive, `-1` = end). One `set_lines` call with the whole content is much faster than
many small ones — except when only a few lines change, where targeted calls win (the
time-lapse view does exactly that; see [§19](#views-timelapselua)).

## 5. Autocommands and events

Autocommands run a callback when an event fires (`BufReadPost`, `BufEnter`, `CursorMoved`,
`WinClosed`, `FocusGained`, …):

```lua
local group = vim.api.nvim_create_augroup('perforated.buffer', { clear = true })
vim.api.nvim_create_autocmd('BufWipeout', {
  group = group,                           -- always use a group: clearable, no duplicates
  callback = function(ev) M.detach(ev.buf) end,
})
```

- **Groups** make autocommands idempotent (`clear = true`) and removable.
- **Buffer-local autocommands** (`buffer = buf`) are deleted with the buffer.
- **One global autocommand that looks up state** is cheaper than one per buffer. This
  plugin installs `FileChangedRO`, `BufWritePre` etc. once and checks
  `require('perforated.buffer').get(ev.buf)` inside.
- **`User` events** are your plugin's own events for others to hook:
  `vim.api.nvim_exec_autocmds('User', { pattern = 'PerforatedStatus', data = {...} })`.
- **Autocommands don't nest by default**: an event triggered *from inside* another
  autocommand's callback does not run its handlers unless the outer one has `nested = true`.
  This caused blank diff panes here once (`BufReadCmd` didn't fire from a `CursorMoved`
  callback) — see [§14](#14-traps-we-fell-into).

## 6. Commands and keymaps

**User commands:**

```lua
vim.api.nvim_create_user_command('P4', function(o)
  require('perforated.commands').run(o)    -- o.fargs, o.bang, o.range, ...
end, { nargs = '*', bang = true, complete = function(arglead, cmdline, pos) ... end })
```

This plugin has a single `:P4 <sub>` dispatcher plus flat aliases (`:P4edit`). Creating ~40
commands at startup was most of `plugin/`'s cost, so the aliases are created on first use via
the `CmdUndefined` event.

**`<Plug>` mappings** are the polite way to offer keys: define `<Plug>(perforated-diff)` and
let users bind their own keys to it. Only install default mappings when asked
(`keymaps = 'default'` here), and only in the buffers they apply to.

**Buffer-local mappings** for your own UI buffers: `vim.keymap.set('n', 'q', fn, { buffer =
buf, nowait = true })`. `nowait` makes a key fire immediately even if a longer mapping starts
with it — *but only against global mappings*; see [§14](#14-traps-we-fell-into).

## 7. Highlights, extmarks and decorations

### 7.1 Highlight groups and colours: a primer

**A highlight group is a named set of attributes**: foreground (`fg`), background (`bg`), a
special colour for underlines (`sp`), and styles (`bold`, `italic`, `underline`, `undercurl`,
`strikethrough`, `reverse`). Text never carries colours itself; it carries group *names*, and
the group decides how it looks. Change the group and every place using it changes.

```lua
vim.api.nvim_set_hl(0, 'MyGroup', { fg = '#e45649', bold = true }) -- define
vim.api.nvim_get_hl(0, { name = 'MyGroup' })                       -- read: { fg = 14964297, bold = true }
```

**Links.** A group can point at another instead of having its own attributes:
`{ link = 'Comment' }`. A plugin should define its own names (`PerforatedStale`) and link them
to standard ones (`DiagnosticWarn`), so it follows any colorscheme automatically. Add
`default = true`: a default definition never overwrites an existing one, so a colorscheme or
the user can restyle `PerforatedStale` and the plugin won't undo it. This plugin keeps all of
them in `hl.lua` (`LINKS`; the few fixed colours, like orange for unresolved, in `COLORS`).

**Where colours come from:**

| Source | What it is | How it names its groups |
|---|---|---|
| The colorscheme | A script (`:colorscheme onedark`) that defines most standard groups. | `Normal`, `Comment`, `DiffAdd`, `CursorLine`… (`:h highlight-groups` lists the UI ones) |
| `'background'` | `dark` or `light`: a hint to the colorscheme, which may pick a palette from it. It doesn't recolour anything by itself (onedark needs its own `set_options('style')`). | — |
| Vim syntax | Regex rules per filetype (`:syntax on`). | language groups like `luaComment`, usually linked to standard ones (`Comment`) |
| Treesitter | A parser per language; highlighting is on per buffer (`vim.treesitter.start`). | *captures*: `@keyword.return.lua`. Undefined, a capture falls back by dropping the last part: `@keyword.return` → `@keyword` |
| LSP semantic tokens | The language server's own classification, per buffer. | `@lsp.type.function.c`, `@lsp.typemod.variable.readonly.cpp`, same fallback |
| Plugins | Signs, virtual text, their windows. | their own names, ideally linked to standard groups |

**Colours: GUI and terminal.** With `'termguicolors'` (the norm today) Neovim sends 24-bit
colours (`fg = '#rrggbb'`); without it, it uses the terminal's 256-colour palette (`ctermfg`,
`ctermbg`). A fixed colour should set both (`hl.lua`'s orange: `#ff8700` / 208).

**How they combine on screen.** A cell can be covered by several highlights: the window's
`Normal`, a whole-line highlight (`CursorLine`, a diff line's `DiffAdd`), syntax or treesitter,
then extmarks (by `priority`). Later layers override only the attributes they *set*: a syntax
group with just an `fg` keeps the diff line's `bg`. That's why a group meant to sit on top of
others should set as little as possible.

**`:colorscheme` resets everything.** It runs `:highlight clear` (all groups back to Neovim's
defaults) and fires the `ColorScheme` autocommand. Anything a plugin defined is gone unless it
re-applies on `ColorScheme`, which `hl.setup()` does. Defining with `default = true` keeps the
colorscheme's own definition of the plugin's groups, if it has one.

**Window highlight namespaces.** Groups live in namespace 0 (global). `nvim_set_hl(ns, …)`
defines groups in another namespace, and `nvim_win_set_hl_ns(win, ns)` makes one *window*
look them up there first, falling back to the global definition for anything the namespace
doesn't define. It's the only way to give one window different colours without touching the
others (Neovim has no per-tab colorscheme: `'background'`, `:colorscheme` and `:syntax` are
global). Behaviour checked in a real terminal for `diff/look.lua`:
- a link resolves through the namespace: a global `luaComment → Comment` link picks up the
  namespace's `Comment`;
- treesitter/LSP fallback does too: `@lsp.type.function.c` uses the namespace's
  `@lsp.type.function`;
- an empty definition (`{}`) means **no colour** (plain text), *not* "use the global one" —
  so a namespace entry can't be removed; start a new namespace instead;
- `'winhighlight'` (per-window remapping, `Normal:MyNormal`) is older and remaps only the
  groups listed. A window namespace replaces it entirely: while a window has one, its
  `'winhighlight'` is ignored, even for groups the namespace doesn't define (verified in a
  real terminal). There is no going back: after `nvim_win_set_hl_ns(win, 0)` (or `-1`) the
  window keeps ignoring `'winhighlight'` — for good on Neovim 0.11, until `'winhighlight'` is
  set again on 0.12. To return, give the window a namespace holding the same mappings as
  links (groups a window namespace doesn't define fall back to the global ones; verified on
  both). A window never given a namespace reports `'winhighlight'`'s internal one from
  `nvim_get_hl_ns({ winid })`, not 0.

**Inspecting.** `:Inspect` (cursor) lists every highlight at a position — syntax, treesitter,
semantic tokens, extmarks. `:hi Name` shows a group, `vim.api.nvim_get_hl(0, { name = 'X',
link = false })` resolves links, `:so $VIMRUNTIME/syntax/hitest.vim` shows them all. To see
what a terminal actually *draws*, see [§13](#13-testing-a-plugin) (replay the terminal
output); `nvim__inspect_cell` is internal and unreliable for this.

**Rules this plugin follows:**
- Own group names, linked with `default = true`; fixed colours only where no standard group
  means the right thing.
- Never change a global colour, `'background'`, `:syntax` or a buffer's treesitter/LSP state:
  the user's other windows show the same buffers. Per-window looks use a window namespace
  (`diff/look.lua`).
- Re-apply on `ColorScheme`; derive colours (`PerforatedUnchanged`, between `Normal` and
  `Comment`) at that point, not at load time.

**Namespaces and extmarks.** An extmark is a mark on a buffer position that moves with edits
and can carry decorations: a highlight over a range, a sign in the gutter, virtual text at the
end of a line or inline, virtual lines above/below, a whole-line highlight.

```lua
local ns = vim.api.nvim_create_namespace('perforated.signs')
vim.api.nvim_buf_set_extmark(buf, ns, row, 0, {
  end_row = row + count - 1,                -- one extmark spans a whole hunk
  sign_text = '+', sign_hl_group = 'PerforatedAdd',
})
vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
```

Uses in this codebase: gutter signs (`signs.lua`), current-line blame (`virt_text`), deleted
lines in time-lapse (`virt_lines`), the diff-tab panel, the slider.

**Decoration providers** are the performance tool: instead of creating an extmark per row up
front (which costs time proportional to the whole list), register a provider that adds
*ephemeral* extmarks only for the rows being drawn. The tree view and the annotate column do
this, so a 5000-row list or a 20k-line annotation renders in a few milliseconds.

## 8. Floats, splits, winbars and statuslines

**Floating windows** (`nvim_open_win(buf, enter, { relative = 'editor', row, col, width,
height, border = 'rounded', title = ' X ' })`) are for popups and menus. `focusable = false`
for ones the cursor should never enter (toasts, the key footer).

**Splits** can also be created with `nvim_open_win`: `{ split = 'right', win = w, width = 50 }`
returns the new window id directly. Prefer that over `vim.cmd('split')` followed by guessing
which window is new.

**Statusline / winbar / tabline** are option strings with `%` items (`%#Group#` switches
highlight, `%=` aligns right). A statusline plugin (lualine) usually owns them; offer a
component or a function (`require('perforated').statusline()`) instead of setting them.

`winbar` and `statusline` are **global-local**: an empty window-local value means "use the
global one". You can't turn off a global winbar for one window by setting `''`.

## 9. Asynchronous work: never block the editor

Neovim runs your Lua on its main thread. Anything slow you do there freezes the editor. The
tools:

- **`vim.system(argv, opts, on_exit)`** runs a process without blocking. `stdout = function(err,
  chunk)` streams output. Callbacks run in a *fast* libuv context where most Neovim API calls
  are not allowed — wrap editor work in `vim.schedule(function() ... end)` (or
  `vim.schedule_wrap`).
- **Timers**: `local t = vim.uv.new_timer(); t:start(ms, repeat_ms, vim.schedule_wrap(fn))`.
  Stop and close timers you own.
- **Threads**: `vim.uv.new_work` runs pure Lua (no Neovim API) on a worker thread. The diff
  engine uses it for large files.
- **Coroutines** can make callback chains read sequentially; this codebase uses plain
  callbacks.
- **`vim.wait(ms, cond)`** processes events while waiting — acceptable in short, bounded
  cases that say what they wait for and stop on Ctrl-C (the check-out waits for an in-flight
  `p4 edit` before a write), never as a general tool.

Rules this plugin follows:

1. Never run `p4` synchronously; never use a shell.
2. Every callback that touches the UI checks that its buffer/window still exists.
3. Results that may arrive late carry a generation number or token so stale ones are
   dropped (`buffer.update` does this with `st.gen`).

## 10. Configuration conventions

Two common styles, both supported here:

- **`require('plugin').setup({ ... })`** — explicit, called from the user's config.
  lazy.nvim's `opts = { ... }` calls it for you.
- **`vim.g.plugin = { ... }`** — no call needed, works before the plugin loads.

Read configuration **lazily** (on first use) and merge it over defaults with
`vim.tbl_deep_extend('force', defaults, user)`. Don't make `setup()` mandatory. Report
unknown keys in `:checkhealth` (catches typos). All of this lives in `config.lua`.

## 11. Help files, health checks and integrations

- **Help**: `doc/<name>.txt` in vimdoc format (`*tag*` targets, `|link|`s). This plugin
  *generates* it from the code (commands, key tables, defaults) with `make doc`, and a test
  fails when it's stale.
- **Health**: a module `lua/<name>/health.lua` with a `check()` function is run by
  `:checkhealth <name>`. Use `vim.health.ok/warn/error/info`. Check the things users get
  wrong: binaries on `PATH`, environment, server reachability, config typos.
- **Integrations**: detect optional plugins without loading them (e.g. check for their files
  on the runtimepath), and degrade gracefully (`picker/init.lua` tries telescope, fzf-lua,
  snacks, mini.pick, then `vim.ui.select`).

## 12. Performance: startup, memory, rendering

- **Startup**: keep `plugin/` minimal; measure with `nvim --startuptime`.
- **Dormancy**: if your plugin only matters in some directories or filetypes, decide that as
  cheaply as possible and remove your autocommands otherwise.
- **Memory**: avoid per-buffer closures and tables that never shrink. Clear per-buffer state
  on `BufWipeout`. `collectgarbage('count')` in a test tells you if memory comes back.
- **Rendering**: one `set_lines` per update; highlights for visible rows only; avoid calling
  `vim.fn` in hot loops (each call crosses into Vimscript).
- **Measure**: `vim.uv.hrtime()` around the code; take the *best* of several runs to filter
  out noise.

## 13. Testing a plugin

The practical approach, used here: **drive a real Neovim from tests**.

- [mini.test](https://github.com/nvim-mini/mini.nvim) runs test files and can spawn *child*
  Neovim processes (`MiniTest.new_child_neovim()`) that you control over RPC:
  `child.cmd('edit x')`, `child.type_keys('gy')`, `child.lua_get('some.expression')`.
- Tests run headless (`nvim --headless`), so they run in CI.
- For external programs, provide fakes (a script on `PATH`) or real test servers.

Part II's [§23](#23-testing) shows how this repository does it.

**What headless tests can't see.** A headless child has no UI attached, and some behaviour only
exists with one: pointer movement (`<MouseMove>`), mouse hit-testing of floats
(`getmousepos()` reports floats only through the UI compositor), and above all *what is drawn*
— colours, which highlight wins in a cell. A test that fakes the missing input can pass while
the real thing is broken (it happened: menu hover, 2026-10-05). For these, also run Neovim in a
real terminal and read the screen back:

```sh
# Run nvim in a pseudo-terminal, send it input, capture everything it draws.
( sleep 1; printf '\e[<35;20;5M' ) |            # SGR mouse motion to column 20, row 5
  timeout 3 script -q -c "stty rows 24 cols 100; nvim --clean -c 'luafile probe.lua'" out.raw
```

`probe.lua` sets up the scene and writes anything it observes to a file (close it: writes are
buffered). To read colours, replay `out.raw` through a terminal emulator library such as
Python's `pyte` and look at the cells (`screen.buffer[y][x].fg` / `.bg`). Let the timeout end
Neovim rather than `:qa`: quitting redraws and scrolls the terminal. SGR mouse input is
`\e[<B;COL;ROWM` (press/motion; `m` = release): `B` = 0 left press, 35 motion with no button.

## 14. Traps we fell into

Every one of these cost at least one bug report. Read them once.

| Trap | What happens | What to do |
|---|---|---|
| Autocommands don't nest | `bufload()` from inside a `CursorMoved` callback didn't trigger `BufReadCmd`: empty buffer. | `nested = true` on the outer autocmd, or do the work directly (`uri.buffer` loads content itself). |
| `readonly` buffers warn on change | Filling a read-only buffer (even from the API) shows `W10: Warning: Changing a readonly file`. | Turn `readonly` off while writing, back on after. |
| `vim.wo[win].x = v` is `:set` | It sets the window *and the global default*: the client view's `number = false` turned line numbers off in every window opened afterwards (only "sometimes", since buffers shown before keep theirs). Aliases (`local wo = vim.wo[win]`) leak the same way. | Always `vim.wo[win][0].x = v` (`:setlocal`); a test checks views leave the globals alone. |
| Global-local options | `vim.wo[w].winbar = ''` doesn't remove a *global* winbar; the window uses the global one. | Give the window its own non-empty value, or budget for the line. |
| `nowait` and buffer-local prefixes | With buffer-local `d` and `dw`, `d` waits `timeoutlen` despite `nowait`. | Avoid buffer-local keys that are prefixes of other buffer-local keys (`gw` instead of `dw`). |
| Tab handles vs numbers | `win_getid(winnr, tabnr)` wants a tab *number*; `nvim_win_get_tabpage` returns a *handle*. They often coincide — until they don't. | Get window ids directly (`nvim_open_win` with `split`). |
| `getcharstr()` blocks RPC | A menu waiting for a key blocks the child Neovim; tests calling `child.lua_get` hang. | In tests, `sleep` then `type_keys`; don't poll the child while it waits for input. |
| `OptionSet` doesn't fire at startup | Option watchers miss the initial values. | Read the initial state explicitly. |
| Removed events | `BufModifiedSet` was removed in Neovim 0.13. | Feature-detect: `vim.fn.exists('##BufModifiedSet')`, fall back to `OptionSet` on `modified`. |
| Write-permission check order | Neovim's `E505` (file is read-only) check runs *before* `BufWritePre`, so a plugin can't make the file writable in time. | Make the file writable optimistically when the edit starts (`checkout.lua`). |
| `unpack()` mid-table | `{ a, unpack(t), b }` only includes the *first* value of `t`. | Build lists with `vim.list_extend`. |
| Shadowing builtins | A parameter named `pairs` broke `pairs()` in the same function. | Don't name things after builtins; selene doesn't catch all of these. |
| Deprecated APIs | 0.13 deprecates `nvim_win_set_height`/`_width` (for `nvim_win_resize`) and `vim.uri_to_bufnr` (for `vim.uri.to_buf`). They still work without a warning, but a later release drops them. | Use the new call where it exists and fall back to the old one: `ui/win.lua`, `lsp.lua`. |
| Version differences | `vim.text.diff` is new; 0.11 has `vim.diff`. `.txt` has no filetype in 0.11. Progress messages need `source` in 0.12. | `(vim.text and vim.text.diff) or vim.diff`; test on the whole version matrix. |
| JSON `level` isn't severity | p4 `{data, level}` messages use `level` for something else (34 for "Diff chunks"). | Only `severity >= 3` is an error. |
| Floats count as windows | `nvim_tabpage_list_wins` includes footer floats. | Filter by `relative == ''`, or count tabs instead. |
| `:only` closes floats | `:only` / `<C-w>o` close every other window, floats included: a plugin's footer or overlay float is gone. | Watch `WinClosed` for the float and re-open it while its owner stays (`ui/footer.lua`). |
| `getcharstr()` swallows pointer moves | With `'mousemoveevent'` on, the terminal reports movement, but a key loop never gets `<MouseMove>`; only `getmousepos()` changes. Headless Neovim produces no movement at all, so a test that fakes the key passes anyway. | Poll `getmousepos()` on a short timer while the loop runs (`ui/float.lua`); verify in a real terminal ([§13](#13-testing-a-plugin)). |
| `{}` in a highlight namespace | `nvim_set_hl(ns, 'X', {})` doesn't undo a definition: it means "no colour", and the window shows plain text, not the global `X`. | Blank on purpose with it; for different settings, create a new namespace. |
| Reading colours back | `nvim__inspect_cell` is internal: it gave different answers for the same cell across runs, and treesitter colours arrive asynchronously. | Replay the terminal output through an emulator (`pyte`) after a short wait ([§13](#13-testing-a-plugin)). |

---

# Part II — This codebase

## 15. Goals and design principles

perforated.nvim integrates Perforce (Helix Core) into Neovim for people who work in large
workspaces (100k–1M files) on a fast LAN server. The non-negotiables:

1. **Never block the editor.** Every `p4` call is asynchronous; timeouts are enforced; the
   connection state machine makes calls fail fast when the server is unreachable.
2. **Dormant outside Perforce.** Outside a workspace, the only cost is one cached directory
   lookup per new directory; no processes, no timers, a single module loaded
   (`perforated.gate`). If the user isn't a Perforce user at all, even that autocmd is removed.
3. **Batch, never loop.** File arguments go through `p4 -x -` (stdin), fstat is coalesced
   across buffers (30 ms window), status queries cover whole changelists or clients in one
   call. Tests assert call counts ("annotate takes exactly N calls") to prevent N+1
   regressions.
4. **Compute locally.** Gutter diffs, inline diffs, time-lapse revisions and "are these
   identical?" checks run in Neovim (`vim.text.diff`, digests from `fstat -Ol`) instead of
   `p4 diff` per file.
5. **Per-session, in-memory state.** No disk caches; several Neovim sessions on one machine
   don't interfere. Revision content is cached in an LRU keyed by server + immutable
   revision.
6. **The user's environment is sacred.** Internal calls neutralise `P4DIFF`, `P4MERGE`,
   `P4EDITOR` (and unset `P4PAGER`) so nothing can launch a program and hang; anything the user
   *asks* to launch (their diff/merge tool) runs with their untouched environment.
   Secrets (`p4 login` input, `P4PASSWD`) never reach logs.
7. **Familiar to P4V users.** P4V's shortcuts are on by default (`<C-d>`, `<C-r>`, `<C-t>`…),
   the time-lapse has a P4V-style slider, and file markers mimic P4V's changed/unchanged
   icons.
8. **Measured.** Budgets for startup, memory and rendering are enforced in CI (`make bench`).

## 16. Repository layout

```
plugin/perforated.lua        startup: :P4 command, lazy aliases, <Plug> maps, BufRead autocmd
lua/perforated/
  init.lua                   public API: setup(), workspace(), statusline()
  config.lua                 defaults, merging, unknown-key detection
  gate.lua                   activation gate: pure-Lua P4CONFIG lookup, dormancy
  commands.lua               :P4 dispatcher, every subcommand, completion
  complete.lua               :P4 argument completion: changelists, depot paths, users (lazy)
  keymaps.lua                <Plug> actions and the opt-in preset
  health.lua                 :checkhealth perforated
  hl.lua                     highlight groups (default links)
  core/
    activation.lua           gate hit → Workspace; environment-only (P4CLIENT) setups
    workspace.lua            Workspace registry and object: run(), info, idle, caches
    conn.lua                 connection state machine: online/offline/auth, login
    login.lua                password prompt, `p4 login` (no timeout), ticket check on focus (lazy)
    queue.lua                global process queue: concurrency, priorities, dedup, pause
    runner.lua               spawn p4 (vim.system), stream JSON, timeouts, cancel
    parse.lua                -Mj -ztag JSON lines, messages vs records, indexed fields
    env.lua                  P4ENVIRO parsing, child environment, p4 binary
    cache.lua                byte-accounted LRU (revision content)
    log.lua                  ring buffer of p4 invocations (:P4 log)
    debug.lua / debug_impl.lua   debug log front end / implementation, timings
    events.lua               User autocmd events
  p4.lua                     typed p4 wrappers: fstat, print, pending changes, edit/add/revert
  p4_batch.lua               print snapshots and prints of several files in one call (lazy)
  p4_cmds.lua                pending changelists, new changelist, edit/add/revert (lazy)
  buffer.lua                 per-buffer state, attach pipeline, base text, diff, signs
  signs.lua                  gutter signs, hunk navigation, reset
  signs_preview.lua          the hunk preview float and its word diff (loaded on first use)
  status.lua                 statusline variables (never calls p4)
  checkout.lua               check-out on first change, add on write
  checkout_ops.lua           the edit/add/revert operations (loaded on first use)
  checkout_prompt.lua        the check-out menu and changelist picker (loaded on first use)
  poll.lua                   stale/unresolved detection (cheap probe, full refresh on news)
  poll_follow.lua            following the plugin's changes: the follow-up refresh, `settled` (lazy)
  poll_news.lua              what the poll's news names: changed files, changelists' shelves (lazy)
  bufenter.lua               BufEnter while the poll runs: has the file moved on disk? (lazy)
  stale_toast.lua            the toast for newly stale opened files (lazy)
  changelists.lua            changelist queries: describe, shelved files, submitted, reopen…
  lists.lua                  quickfix producers: opened files, status, hunks
  uri.lua                    perforated:// buffers (any depot revision)
  diff/
    engine.lua               in-process diff (worker thread for big files) → hunks
    view.lua                 side-by-side diff tab, $P4DIFF launcher, revision specs
    tab.lua                  multi-file diff tab with a file panel
    look.lua                 colours of diff windows (diff.colors / diff.syntax), per window
    count.lua                the number of changes and the cursor's, in a diff's right header
  same.lua                   "are these sides identical?" (digests / diff -sr / diff -sl / content)
  load.lua                   loads workspace files; load errors are warnings when the file loaded
  revs.lua                   helpers for comparison sides (spec / path / empty)
  history.lua                filelog, annotate (+cache), Swarm URL
  timelapse.lua              time-lapse engine (annotate -a → every revision in memory)
  blame.lua                  current-line blame
  modified.lua               changed vs unchanged opened files (p4 diff -sa)
  ops.lua                    shelve/unshelve, submit, sync, delete, move, delete changelist
  resolve.lua                resolve -am, then the merge tool
  integrate.lua              cherry-pick a changelist
  tools.lua                  launching the user's tools (P4MERGE…)
  jobs.lua                   long-running jobs: progress, :P4 jobs, :P4 cancel
  lookup.lua                 g/ — go to a changelist, path or user
  lsp.lua                    experimental in-process LSP server for code actions
  timings.lua                :P4 debug timings report
  ui/
    tree.lua                 foldable tree renderer (decoration-provider highlights)
    keys.lua                 action registry: keymaps, . menu, ? help, footer
    footer.lua               key footer float anchored to a window
    float.lua                single-key modal menu
    stack.lua                pop-ups over pop-ups: accent border on the one in use, the rest dimmed
    scrollsync.lua           scroll-bound windows follow a mouse-wheel scroll of a non-current one
    qf.lua                   quickfix/location-list sink and qf-window keys
    toast.lua                pop-up notifications (placed by kind; activity- and focus-gated)
    toast_history.lua        :P4 messages, the history window (loaded on first use)
    prompt.lua               confirmations and text input (pop-ups, or confirm()/vim.ui.input)
    icons.lua                file icons (mini.icons/devicons) and status glyphs
    bufname.lua              perforated://<what> names for scratch buffers
    progress.lua             progress messages (0.12) + final notification
    win.lua                  window sizing across versions (nvim_win_resize on 0.13+)
  picker/
    init.lua                 picker abstraction over telescope/fzf-lua/snacks/mini/select
    sources.lua              :P4 pick sources
    list.lua                 the plugin's own picker (fallback without a picker plugin)
  views/
    base.lua                 shared scaffolding for tree views
    client.lua               the client view (:P4)
    changes.lua              submitted changelists (:P4 changes)
    change_info.lua          the K popup
    change_editor.lua        changelist description editor
    describe.lua             changelist buffer (:P4 describe)
    history.lua              file history float (:P4 filelog)
    annotate.lua             annotate split (:P4 annotate)
    timelapse.lua            time-lapse view (:P4 timelapse)
    slider.lua               the time-lapse slider window
lua/lualine/components/perforated.lua   lualine component
doc/perforated.txt           :h perforated (generated by make doc)
docs/                        user_guide.md (feature details), migrating.md, integrations.md, this guide, media/ (README images)
scripts/gen_doc.lua          help generator
scripts/dev-workspace.sh     persistent local Perforce sandbox for manual testing
scripts/demo-workspace.sh    demo workspace for screenshots (§26.1; history, nvim config, VHS tape in scripts/demo/)
tests/                       mini.test suites, helpers, fake p4 / merge tool
bench/run.lua                performance budgets
Makefile                     deps, test, bench, lint, fmt, doc, dev-workspace
.github/workflows/ci.yml     lint + test + bench on Linux/macOS × 0.11/0.12/0.13/nightly
.github/workflows/luarocks.yml  publish each v* tag to luarocks.org
```

## 17. Architecture

### 17.1 Layers

```
┌───────────────────────────────────────────────────────────────────────────────┐
│ Entry points      plugin/perforated.lua · commands.lua · keymaps.lua · lsp.lua │
├───────────────────────────────────────────────────────────────────────────────┤
│ Views             views/* (client, describe, history, annotate, time-lapse…)   │
│ UI toolkit        ui/tree · keys · footer · float · stack · qf · toast         │
├───────────────────────────────────────────────────────────────────────────────┤
│ Features          buffer · signs · status · checkout · poll · ops · resolve ·  │
│                   integrate · history · timelapse · blame · modified · same ·  │
│                   diff/* · uri · lists · changelists · jobs                    │
├───────────────────────────────────────────────────────────────────────────────┤
│ p4 wrappers       p4.lua (fstat, print, edit…) · changelists.lua               │
├───────────────────────────────────────────────────────────────────────────────┤
│ Core              workspace ─ conn ─ queue ─ runner ─ parse · env · cache ·    │
│                   log · debug · events                                         │
├───────────────────────────────────────────────────────────────────────────────┤
│ Activation        gate.lua (pure Lua) → core/activation.lua                    │
└───────────────────────────────────────────────────────────────────────────────┘
```

Dependencies point downwards. Views and features never spawn processes themselves; they call
`ws:run()` (directly or through `p4.lua`), which goes through the connection state machine,
the queue and the runner.

### 17.2 The Workspace is the unit of everything

Exactly **one Workspace object exists per Perforce workspace** in a session, keyed by its
*anchor* — the directory containing the `P4CONFIG` file (or the client root for
environment-only setups). Every buffer in that workspace points to the same object
(`vim.b[buf].perforated_ws` holds its key). The Workspace owns:

- `conn` — the connection state machine (online, offline, auth…).
- `info` / `settings` — `p4 info` and `p4 set` results (client, user, root, case handling).
- `fstat` — a cache of fstat records by (case-normalised) local path.
- `clmemo` — changelist metadata learned along the way.
- `sticky_cl` — the changelist chosen last for check-outs (per session).
- a **queue group**, so a login can pause just this workspace's calls.

Every p4 call for the workspace runs with `cwd = PWD = anchor`, so p4 finds the right
`P4CONFIG`. A special **connection** context (no client) handles commands that make sense
outside any workspace (`:P4 describe N`, `:P4 changes`, depot paths).

### 17.3 How a p4 call flows

```
feature ──ws:run(args, opts, cb)──▶ Workspace:run
                                     │ conn:refuse()? → fail fast (offline, cancelled login)
                                     ▼
                                   queue.global():push{ group, priority, key, start, cb }
                                     │ concurrency cap (runner.concurrency, default 4)
                                     │ priorities: interactive 1 > buffer 2 > background 3
                                     │ dedup: same key in flight → share the result
                                     │ paused group (login in progress) → wait
                                     ▼
                                   runner.run{ args, cwd, globals, stdin, timeout, env_mode }
                                     │ vim.system(p4 -Mj -ztag …) ── stdout streamed, JSON lines
                                     │ timeout → SIGTERM, then SIGKILL after 2 s
                                     ▼
                                   parse.classify → { records, warnings, errors }
                                     ▼
                                   conn:observe(res) → 'ok' | 'error' | 'connect' | 'auth'
                                     │ auth → one password prompt (login), then retry
                                     ▼
                                   cb(res)   (on the main loop)
```

### 17.4 Buffers: the attach pipeline

```
BufReadPost ─▶ gate.on_buf ─▶ activation.attach ─▶ bind(ws, buf)
                                                     ├─ ws:attach(buf), ws:ensure_info()
                                                     ├─ buffer.attach(ws, buf)
                                                     │    └─ queue fstat (30 ms batch window)
                                                     └─ poll.start(ws)
fstat batch returns ─▶ buffer.apply(buf, rec)   (cut off: unanswered files keep their status)
      status: clean | opened | binary | new | unmanaged
      opened ─▶ load_base: p4 print base revision (cached if immutable)
             ─▶ update: vim.text.diff(base, buffer) → hunks → signs + status
buffer edits ─▶ nvim_buf_attach on_lines ─▶ debounce 100–500 ms ─▶ update (no p4 call)
```

### 17.5 Views: tree + registry

All list-like views (client view, describe, history, changes) render a **tree**
(`ui/tree.lua`): nodes with `id`, `kind`, `text` chunks, `item` (the domain object) and
optional `children`. Every key in those views comes from an **action registry**
(`ui/keys.lua`): each action has an id, a description, keys, the node kinds it applies to and
a `run` function. The same registry produces the buffer keymaps, the `.` action menu, the `?`
help, the key footer and — via the doc generator — the key tables in `:h perforated`. That's
why keys, menus and help never disagree.

## 18. Walkthroughs: what happens when…

### 18.1 Neovim starts

1. `plugin/perforated.lua` runs: checks the version, creates the `perforated` augroup with one
   `BufReadPost`/`BufNewFile` autocmd, the `:P4` command, a `CmdUndefined` autocmd for the
   `:P4<sub>` aliases, and the `<Plug>(perforated-*)` mappings (cheap string mappings that
   `require` on use).
2. Nothing else loads. `make bench` keeps this under 0.5 ms.

### 18.2 You open a file

1. `gate.on_buf` ignores special buffers (`buftype ~= ''`, URIs). If neither `P4CONFIG` nor
   `P4CLIENT` is set (environment or `P4ENVIRO` file, read in pure Lua), the user isn't a
   Perforce user here: the autocmd is removed for the session (**dormant**).
2. It walks up from the file's directory looking for the `P4CONFIG` file name, caching the
   answer for every directory visited (so the next file in the same tree costs one table
   lookup).
3. On a hit, it checks once that the `p4` binary exists, then calls
   `activation.attach(buf, path, hit)`.
4. `activation` finds or creates the Workspace for the anchor and **binds** the buffer: the
   workspace records the buffer, fetches `p4 set -q` and `p4 info` in the background (once per
   workspace), `buffer.attach` starts the per-buffer pipeline, and `poll.start` begins stale
   detection for the workspace.
5. Environment-only setups (`P4CLIENT` set, no `P4CONFIG` file) need one `p4 info` to learn the
   client root; buffers queue until it answers, then bind if they're under the root.

### 18.3 The buffer gets its status and signs

1. `buffer.attach` records state and queues the path. After 30 ms, **one** `p4 fstat -x -`
   covers every queued buffer of the workspace.
2. `buffer.apply` sets the status: `clean` (in the depot, not opened), `opened` (with an
   action), `binary`, `new` (in the client view but not in the depot), or `unmanaged`.
3. For opened text files, `load_base` prints the base revision (`#have`, or the moved-from
   file for moves) and caches it; `update` diffs it against the buffer and renders one sign
   extmark per hunk.
4. Status variables for statuslines are updated (`status.lua`): `vim.b.perforated_status`,
   `vim.b.perforated_status_dict`, `vim.g.perforated_status`, plus a coalesced
   `User PerforatedStatus` event.
5. Edits re-diff after a debounce: 100 ms up to 50k lines, growing linearly to 500 ms at 500k
   (`buffer.debounce_ms`; a big diff takes longer than a short pause). Big files (above
   `signs.max_lines`) diff on a worker thread, one at a time per buffer: a change made while
   one runs sets `dirty`, and the latest text is diffed once it's back (at 500k lines, 6 s of
   typing ran 13 diffs, up to 3 at once, blocking the main thread for 3.4 s; now 5 diffs and
   1.1 s). Beyond `signs.hard_max` there are no signs at all.

### 18.4 You start typing in an unopened file

1. Files in a `noallwrite` workspace are read-only on disk, so the first change fires
   `FileChangedRO` (for `allwrite` workspaces the plugin watches the `modified` flag instead).
2. `checkout.on_first_change` clears `readonly` (so Vim doesn't show W10), lets the keystroke
   through, and schedules the **check-out menu** (`checkout_prompt.lua`): `<CR>` the sticky or
   default changelist, `c` pick one, `n` new, `A` always, `s` skip (for add: this file, for
   the session), `S` never. Keys typed
   during the first 300 ms (`checkout.prompt_grace`) are treated as typing, not choices, and
   replayed.
3. The choice runs `p4 edit` asynchronously (`checkout_ops.edit`). From the menu's answer
   until the buffer shows the file opened, the buffer is **checking out**
   (`CheckoutState.checking`; for `c` / `n` it's set while the changelist is chosen or
   created). `on_first_change`, check-out on write and the add prompt ignore a buffer that is:
   `i` raises the menu before anything is typed, so the buffer's first real change can come
   after the answer, when its status still says `clean`. When `p4 edit` answers, `pending`
   (what writes wait for) clears and `Changed` is emitted with the files' new records
   (`opened_records`: the buffer's record from before plus `p4 edit`'s action, the changelist
   and workRev; only for a clean answer about a file at its head revision whose type doesn't
   lock (`+l`), else the follow-up `fstat`s it). The poll's follow-up applies them, which sets the
   status to `opened` without another p4 call, and `load_base` draws the signs from the base
   printed while the menu was up (`checkout_ops.prefetch_base`: the have revision is
   immutable, so it waits in the revision cache; with `A` or no menu, alongside `p4 edit`).
   After the answer, a check-out runs no p4 call. `buffer.when_ready` reports that moment,
   and `checkout_ops.settle` waits for it (at most `runner.timeout`) before it clears `checking`,
   closes the busy pop-up (a `toast.task` handed to `jobs.run`) and shows the result, last. The
   caller's `cb` still runs as soon as p4 answers (`:P4 move` and the client view's reconcile
   go on from there). A menu answered after the file got opened (`opened_now`: from outside
   while the menu was up) changes nothing: no `readonly`, no "cancelled". Add on write works
   the same way.
4. If you `:w` while `p4 edit` is in flight, `BufWritePre`
   waits for it (`vim.wait`, up to `checkout.WRITE_WAIT_MS` or else `runner.timeout`; Ctrl-C
   stops it), with a message saying so. The file is made writable optimistically because
   Neovim checks write permission before any write autocmd runs. If the edit is still running
   when the wait ends, `before_write` makes the file read-only again: Neovim checks again after
   `BufWritePre` and refuses the write (E505, on 0.11 and 0.12), so the buffer stays modified,
   `:wq` doesn't quit, and nothing lands in a file p4 may yet refuse to open. The old mode is
   kept in `refused_mode`, and `edit` puts it back if p4 opens the file.
5. `FileChangedShell` for a permission-only change (p4 flipped the permission bit) is
   silenced. Neovim reports it as `mode`, but as `conflict` (W12) when the buffer has unsaved
   edits — the usual case right after a check-out — so the plugin compares the file's mtime and
   size with what it recorded when the buffer was read or written (`BufState.disk`, one
   `stat`): unchanged means only the permissions moved. A real change still asks.

### 18.5 A server outage

1. A call fails to connect. `conn.classify` returns `'connect'`; the state goes `offline` and a
   background probe (`p4 -ztag info -s`) runs with exponential backoff (5 s → 5 min). A call
   that only *timed out* (no connection error in its output) isn't proof: `observe` probes at
   once instead (`conn.checking` while it runs) and only a failed probe goes offline. Heavy
   commands (sync, submit, resolve, reconcile) and commands that change files run as jobs,
   without the call timeout; a hung one stays until it's cancelled, and the probes still find a
   dead connection.
2. While offline, `ws:run` refuses new calls immediately with a clear message, instead of
   letting each one wait for a timeout.
3. When a probe succeeds the state returns to `online`. Coming back from `offline` or
   `offline_auth`, `buffer.retry_pending` asks again for the buffers whose first fstat was
   refused, in one batch.
4. An authentication error pauses the workspace's queue group, shows **one** password prompt,
   runs `p4 login` with the password on stdin (never logged), resumes the group and retries
   the waiting calls. A `login_pending` flag and a login epoch make sure concurrent failures
   produce one prompt, not several.

### 18.6 Stale files

1. `poll.probe` runs `p4 changes -m1 -s submitted <opened + loaded files>` — one indexed query
   — and `p4 opened` (the client's opened-file records) on a timer while Neovim is focused
   (default 30 seconds), on `FocusGained` (throttled to one per `poll.focus_throttle`, 2 s:
   the timer is paused while unfocused, so every real return must check; the short throttle
   only absorbs focus flapping) and when entering a Perforce buffer (throttled). `poll.start(ws)`
   runs when the first Perforce file buffer of a workspace attaches, and when its client view
   opens: `:P4` in a fresh Neovim, with no Perforce file loaded, must still notice changes made
   elsewhere.
2. Only when the first reports a newer changelist than last time, or the second differs from
   the last refresh's opened files (`depotFile|action|change|haveRev`: opened, reverted, moved,
   unshelved or synced elsewhere; a sync moves an opened file's have revision and schedules a
   resolve, with its action and changelist unchanged; a server whose `opened` has no
   `haveRev` compares without it), does `poll.refresh` run the full `fstat -Ro //client/...`
   over opened files, update buffers and statuslines, raise a toast for newly stale files and
   emit `PerforatedChanged` (a visible client view refreshes). While files are unresolved
   (`ws.unresolved_count`), `p4 resolve -n` is asked too and its files compared with the
   opened records marked `unresolved`: a resolve elsewhere changes nothing `opened` shows.
   It reads this client's rows of `db.resolve` through their index (`-Ztrack`, 150 opened
   files: 2 rows, where `fstat -Ro` reads ~150 each of `db.resolve`, `db.revdx` and
   `db.revhx` and `opened` ~150 of `db.working`). However many of these find news, the probe
   runs one refresh.
3. A third query, `p4 changes -s pending -l -c <client>`, is compared with the previous probe
   (`change|desc|shelved`, per changelist in `ws.pending_sigs`): a changelist created,
   deleted, described or shelved elsewhere only emits `PerforatedChanged` (no fstat needed),
   naming the changelists whose shelf came or went (`no_files`). Its answer is kept (`p4.keep_pending`).
4. Reuse: state fetched moments ago answers again (`poll.reuse`, 5 s; 0 = off). Each answer
   carries a `p4.stamp(ws)` taken when it was asked (time and `ws.opened_gen`), and
   `p4.fresh(ws, stamp)` holds while it's younger than `poll.reuse` and no change has bumped
   the generation since, and never while `ws.conn` is `offline`, `offline_auth` or
   `auth_needed` (the request goes on and fails with the reason). Stamped: each `fstat` record (`ws.fstat_at`, from a buffer's fstat or
   a refresh; a merged follow-up answer stamps only the files it asked about), the opened
   files of a full refresh (`ws.opened_stamp`), and this client's pending changelists
   (`ws.pending_kept`, from the probe or `pending_changes`; a new changelist drops it).
   A buffer attaching with a fresh record applies it (`buffer.reuse`, no fstat), `BufEnter`
   skips its fstat (and, while the poll timer runs, also skips it while the file hasn't moved
   on disk since the buffer's last fstat and that is younger than `poll.bufenter_max_age`,
   600 s: the fstat batch keeps each buffer's `st.seen`, `buffer.disk_sig` (mtime, size) taken
   just before it asked, and `bufenter.lua`, loaded on the first such BufEnter, compares the
   file with it. Not `st.disk`: Neovim re-reading a file changed outside moves that. Your own
   save moves `st.seen.sig` (checkout.lua's `BufWritePost`). A moved file is asked about at
   once, past `bufenter_throttle`. The mode isn't compared: `p4 edit` / `revert` elsewhere are
   the probe's `opened` query's to see), and `pending_changes(…, { reuse = true })` / `fstat_opened(ws, { reuse =
   true })` answer from them: the pickers, the check-out and changelist prompts and the
   unshelve target. The client view never reuses (its refreshes follow a change or `<F5>`).

### 18.7 You open the client view (`:P4`)

1. `views/client.lua` opens a tab (or float/split), paints a skeleton instantly, then runs its
   queries in parallel: pending changelists, `fstat` of opened files, your submitted
   changelists (`changes -u <you>`, any client), the Sync CL (`-c <client> changes -m1
   #have`), and `p4 diff -sa` (which opened files changed). Shelved files are fetched as soon
   as the pending list arrives, only for changelists that have them.
2. Each section is drawn as soon as its own query answers (`build()` turns the data into tree
   nodes; the tree renders with one `set_lines`), so a slow query never holds back the rest.
   Until then a section shows what the previous refresh found, or "loading…" the first time.
3. The reconcile section scans (`p4 status`) only when expanded, as a job you can stop. `a`
   removes a file from it only once p4's records confirm it was opened; `a` on the header
   applies the whole scan after a confirm. `d` on a found file (`M.diff_reconcile`) builds the
   diff from the scan's own record (`workRev` is the have revision; an add gets an empty left
   side, a delete an empty right side), with no fstat and no attached buffer needed. `p`'s
   text is parsed by `M.split_scope` (`\ ` and quotes keep spaces), shown back by
   `M.join_scope` and in the header by `M.show_scope`; `ui/prompt.lua`'s `<Tab>` completion
   (`dir` / `file`) escapes a space in what it inserts and reads `\ ` as part of the word. The scan passes `-m`
   (p4 hashes only files whose mtime differs from the have list), unless
   `client_view.reconcile.mtime = false`; a server that answers `Invalid option: -m` gets the
   scan again without it, and `ws.status_no_mtime` keeps it off for the session.
4. Any `User PerforatedChanged` event (check-out, revert, submit…) refreshes a visible view,
   150 ms after the first of a burst (the burst's events are merged). Only what the events
   name is asked again: `files` re-runs the pending changelists, the opened files and
   `diff -sa` of those files (`merge_modified` keeps the other files' markers and drops files
   no longer opened; with `keep_markers`, sent by a revert, no `diff -sa` at all: the files'
   content didn't change, so `merge_modified` keeps every marker and only drops files no
   longer opened; merged events keep markers only if all of them did); `changes` re-runs the pending changelists, the opened files and the
   shelves: `true` every changelist's, a list (`{ '1234' }`) only those changelists'
   (`describe -S -s` of them, merged into the others' previous answer; a listed changelist
   with no shelf left drops out), an empty list none. Shelve, delete shelved and delete
   changelist name their changelist; a description save and unshelve name none (the
   description comes from the pending list, and unshelving changes no shelf). Merged events
   list every changelist they name, `true` winning. The Sync CL and Recent submitted keep their answers;
   `submitted = true` asks Recent submitted again (a submitted changelist's description save
   sends it; when that changelist is the Sync CL, `have = true` asks the Sync CL too). A `poll` event says what it found
   changed (`poll_news.lua`, loaded with the first news): `files`, the files whose opened
   records differ (the view re-checks markers only of those still opened, `still_opened`:
   reverted or submitted ones drop out unasked), or `changes`, the changelists whose shelf
   came or went (a description edit names none), with `submitted` when an opened file or a
   changelist went away or a head revision moved. More than `CHANGED_FILES_MAX` files, or
   no detail, re-runs everything but the Sync CL (`POLLED`: its `changes -m1 #have` reads
   the whole have list, and only a sync moves it). An event naming nothing, a `refresh` event, `<F5>`, the scope
   toggle and the first refresh re-run everything. A query that fails leaves its section's
   previous answer in place (pending changelists and opened files only ever change
   together) and puts `refresh failed: <res.err>` at the top of Pending; every run result
   carries `err`, a one-line reason even for a timeout or an exit with nothing on stderr. `checkout.changed(ws, what)` turns depot paths of opened files into local ones, passes other
   depot paths on as they are (`modified.query` takes them, `merge_modified` matches them by
   the opened records' `depotFile`), and sends no `files` (a full refresh) for more than
   `CHANGED_FILES_MAX` (500) files or a `<dir>/...` path. Unshelve sends the depot files it
   unshelved (it touches no have revision, no shelf and no other opened file: a full
   refresh would re-read the have list and every opened file); submit, sync and integrate
   send nothing (they can change any section). A `what` without `files` (a shelf, a
   description, `changes` only) says no file's opened state changed: the event carries
   `no_files`, and nothing re-reads the opened files for it. Deleting a changelist names the
   files it moved to the default changelist.
   After an event, the view takes its opened files from `poll.settled(ws)`: the poll's
   follow-up to the event ([`poll.lua`](#polllua)) fstats only the files it named, merges
   them into `ws.opened` and updates their buffers, counts and statuslines, and the view
   waits for that answer instead of asking again. A full refresh (the first, `<F5>`, an
   event naming nothing) runs `poll.refresh` itself (no toast: the view shows stale files
   itself; with `runner.timeout`, not the background one the poll's own calls use), and the
   poll's follow-up to the event is skipped. One `:P4 edit` costs the view three p4 calls:
   `changes -s pending`, the follow-up's `fstat` of the file and its `diff -sa`.
   Concurrent `fstat_opened` calls share one (queue key `fstat-opened:<opened_gen>`), but
   not across a change: `p4.opened_changed(ws)` bumps `ws.opened_gen` in
   `checkout.changed` before listeners run, and when the probe sees changes made
   elsewhere, so a call started before a revert isn't the answer after it. A sync runs its
   own `poll.refresh` with `runner.timeout` too, so the view's refresh after it shares that
   one `fstat -Ro`.
   `poll.refresh` emits one too (`source = 'poll'`) when the opened files' state (have/head
   revision, action, changelist, unresolved) differs from its previous refresh, so background
   news reaches the view and the quickfix resolve lists without a timer of their own. It
   keeps a signature per file (`ws.poll_sigs`) and names the files that differ; the
   resolve lists re-check only those.
   Edits outside Neovim change no Perforce record, so no news names them. The changed
   markers come from the workspace's marker cache (`modified.markers`, see
   [`modified.lua`](#modifiedlua)): every answer is kept with the file's local stats taken
   just before p4 compared it and its base revision. Every probe runs `poll.on_probe` hooks:
   a visible view's `recheck_touched` asks the cache about every opened file, which stats
   them (`vim.uv.fs_stat`, no p4 call) and runs `diff -sa` of only those whose stats or base
   moved, and redraws when a marker changed. The view's full refreshes take markers from the
   cache too (with `ws.opened`'s records, in parallel with the opened-files query), and once
   that query's records are in, ask about the files it found that `ws.opened` didn't cover:
   opened elsewhere, or with a different base (`on_opened`; if that fails, the markers are
   unknown rather than "unchanged"). A scoped
   refresh asks its files (`query_stat`) and `remember`s the answers once the opened records
   (their bases) are in. `<F5>` and `:P4 refresh` (`FRESH`) ask every marker anew and refill
   the cache (tools such as `cp -p` keep the mtime). `:P4 refresh`
   emits one (`source = 'refresh'`) after re-checking every open buffer (`buffer.refresh_all`,
   one batched fstat) and the opened files (`poll.refresh`). Other events also make `poll.lua` run one
   `poll.refresh` once they settle, for the counts and statuslines (see `poll.lua` below).

### 18.8 You step through a time-lapse

1. `timelapse.load` runs `filelog -l` (revision metadata) and `annotate -a` of the newest
   revision with content: every line the file ever had, in order, with its revision range.
   The server's cost is walking the revisions (on a scratch p4d, 12k lines × 400 revisions:
   1.7 s for all of them, 0.3 s for the newest 50; the Lua side is ~70 ms), so a history longer
   than `timelapse.window` (50) loads in two parts: `annotate -a file#J,#last` first (lines
   older than J come back with `lower = J`), the view opens on it (`tl.from = J`), then
   `file#first,#J` runs in the background and `stitch` joins the two on revision J. Revision J's
   lines are in both, in the same order, so they pair up; lines that died before J and lines
   born after it never share a revision, so their relative order doesn't matter. A range
   starting at a deleted revision starts at the next one with content, so J is moved there.
   When the caller knows the head (`opts.head`, from the buffer's fstat), the first annotate
   starts alongside `filelog`; it's thrown away if `filelog` shows a different head.
   Closing the view cancels whatever is still running (`loader.cancel()`) and keeps a complete
   time-lapse (`keep`: the last 2, for 10 minutes, ≤ 5 MB of text). Reopening reuses it while
   `filelog`'s revisions up to its last (change, action, digest: `signature`) still match;
   new revisions are annotated alone (`#oldlast,#last`) and stitched on. Lines are stored as
   three parallel arrays (`text`, `lo`, `hi`): 1.9 MB instead of 4.6 MB as a table per line
   for 1 MB of text.
2. Revision N is the lines with `lower ≤ N ≤ upper`. A step computes, in one pass, the buffer
   edits between the two revisions, where the cursor goes and which lines were added or
   removed — then applies only those edits (a few `set_lines` calls). About 2 ms for a 20k-line
   file with 200 revisions.

## 19. Module reference

This section goes through every module. For exact signatures, read the `---@` annotations at
the top of each function; this reference explains roles and non-obvious behaviour.

### Entry points

#### `plugin/perforated.lua`
Startup file. Defines the `perforated` augroup with the `BufReadPost`/`BufNewFile` → gate
autocmd; the `:P4` command (with completion); a `CmdUndefined` autocmd that creates `:P4<sub>`
aliases on first use (the list of subcommands `subs` must match `commands.lua`; a test enforces
it); and `<Plug>(perforated-<name>)` mappings that call `require('perforated.keymaps').run()`.
If loaded after startup, runs the gate for buffers already open.

#### `init.lua`
The small public API: `setup(opts)` (optional; merges into config), `workspace(buf)` (the
Workspace of a buffer) and `statusline()` (reads cached variables only).

#### `commands.lua`
The table `M.commands` maps each subcommand to `{ scope, desc, run, complete }`. `scope`
decides the context: `'none'` (no Perforce needed: log, debug, jobs), `'workspace'` (refused
outside a workspace) or `'connection'` (uses the workspace if there is one, else the
connection context). `M.resolve(scope, cb)` finds the context: the current buffer's workspace,
the workspace of the file's or cwd's directory (through activation, including env-only
setups), or the connection context. `M.dispatch` then runs the command, after
`ctx:ensure_info()` when the context's client and user aren't known yet: a first command in a
fresh Neovim (no Perforce file opened, so nothing has run `p4 info`) would otherwise fail with
"unknown client/user". `parse_file_args` handles `-c CL` and file arguments
(default: the current file). `M.names()` feeds completion and the doc generator; each `desc`
becomes the command's entry in `:h perforated`.

A command's `complete` is a function, or a `perforated.CompleteSpec` table (`flags`, `words`,
`cl` for a changelist argument, `c` / `c_default` for what `-c` takes, `depot`, `files`) that
`complete_args` hands to the lazy `complete.lua` with the flag before the word (`-c`, `-u`).
Changelists come only from known state (`ws.pending_kept` and its `shelved` field, `ws.opened`,
the client view's `data.submitted` if that module is loaded): no p4 call. Depot paths run
`dirs` and `files -e` for the word's directory and users run `users`; each listing is cached
(directories 5 minutes, users per server and user), one call per key at a time, never while
offline. Completion is synchronous, so a missing listing gets `vim.wait` up to
`complete.wait` ms (scheduled callbacks still run inside it; command-line completion has no
textlock); a later answer fills the cache for the next `<Tab>`. Paths are escaped as `\ `.

#### `keymaps.lua`
`M.actions` maps `<Plug>` names to functions (mostly `:P4` subcommands). `M.PRESET` is the
opt-in `<leader>p…` preset; `M.attach(buf)` installs it in Perforce buffers when
`keymaps = 'default'`, never overriding the user's own buffer-local mappings.
`M.attach(buf, only)` limits it to some actions: `attach_explorer(buf)` (a `FileType` autocmd
in plugin/ for oil, netrw, minifiles, NvimTree, neo-tree) maps `M.EXPLORER`, the actions that
need no current file, when `workspace.buf_dir(buf)` is inside a workspace. `buf_dir` is the
directory a buffer stands for: a file's directory, oil's `oil:///path/`, netrw's directory
buffer, else the cwd; `:P4` commands use it to find the workspace when the buffer has none.

#### `health.lua`
`:checkhealth perforated`: Neovim version, `p4` binary and version, `P4CONFIG`/`P4ENVIRO`,
`P4DIFF`/`P4MERGE`, per-workspace server checks (reachability, latency, login state),
config typos (`config.unknown_keys()`), debug log, integrations (pickers, icons), and terminal
focus events (tmux `focus-events`, needed for `FocusGained` polling).

### Configuration and activation

#### `config.lua`
Defaults in one table (every key documented inline — the doc generator dumps it). `get()`
merges `vim.g.perforated` and `setup()` options over defaults on first use and caches the
result; `set()` merges more (tests use it); `reload()` re-reads `vim.g.perforated`;
`unknown_keys()` lists user keys that don't exist in the defaults (for `:checkhealth`).

#### `gate.lua`
The only module loaded outside Perforce. `config_name()` reads `P4CONFIG` from the environment
or the `P4ENVIRO` file (`p4 set` storage) in plain Lua; `env_client()` does the same for
`P4CLIENT`. `lookup(dir)` walks up with `fs_stat` looking for the `P4CONFIG` file and caches
the result for every directory on the way. `on_buf(ev)` is the autocmd handler described in
[§18.2](#182-you-open-a-file); it removes the plugin's autocmds when the user isn't a Perforce
user or `p4` is missing.

#### `core/activation.lua`
Turns gate hits into Workspaces (`config_ws`) and binds buffers (`bind`). Handles
environment-only setups: a single background `p4 info` from the file's directory (state
`unknown → pending → ready | none | retry`), queuing buffers until it answers. One that got no
answer (`runner.cut`, or a connection failure) is `retry`, not `none`: the queued buffers keep
waiting and it asks again after `ENV_RETRY_MS` (30 s, doubling up to `ENV_RETRY_MAX_MS`,
10 min); `resolve` (a command) asks at once. `for_dir(dir)` and
`resolve(dir, cb)` give the Workspace for a directory (used by commands and quickfix entries).

### Core

#### `core/workspace.lua`
The registry (`get_or_create`, `get`, `list`, `for_buf`, `current`, `connection`,
`for_client`) and the Workspace class. `for_client(ws, name)` returns a workspace of mode
`'client'` bound to another of the user's clients (every call gets `-c <name>`, run from the
same anchor); no buffer ever attaches to it and it never goes idle. Switching back to the
original client returns the original workspace.

- `run(args, opts, cb)` — the one way to run p4 for a workspace ([§17.3](#173-how-a-p4-call-flows)).
  Options: `priority`, `key` (dedup), `tagged` (default JSON), `stdin`, `timeout` (0 = none),
  `env_mode` (`'user'` for calls that may launch programs), `globals` (e.g. `-x -`), `probe`
  (skip the offline gate), `force` (run while the group is paused — login), `on_record` /
  `on_spawn` (streaming and cancellation for jobs), `keep_records` (false: data records only
  stream to `on_record`; sync uses it), `cwd` (connection context only). It also
  implements the stale-auth retry: an auth failure from a call that started before a
  successful login is retried quietly instead of prompting again.
- `ensure_info(cb)` — `p4 set -q` (local, run with the user's environment) and `p4 info`,
  once per workspace, shared by concurrent callers.
- `_set_info(rec)` — learns client, root and case handling. When the server is
  case-insensitive (the macOS default), cache keys are lower-cased and buffers attached
  before `info` answered are re-keyed (`buffer.rekey`).
- `client()`, `user()`, `server_key()`, `cwd()`.
- `attach(buf)` / `M.detach(buf)` and `_maybe_idle()` — when no buffer uses a workspace and
  cwd is outside it, heavy state (fstat cache, CL memo, connection timers) is freed; the
  object stays registered and wakes up on demand.

`for_buf(buf)` also honours `vim.b[buf].perforated_ws`, so plugin buffers (views,
`perforated://` revisions) resolve to the workspace they belong to.

#### `core/conn.lua`
The connection state machine (diagram in the file header). `classify(res)` maps a result to
`'ok' | 'auth' | 'connect' | 'error'` by matching known p4 messages. `observe(res, { probe })`
updates the state (a server-side *error* still proves the server is reachable; a timeout
without a connection error probes before going offline). `refuse()` returns a
reason to fail fast (offline, cancelled login). `need_auth(retry)` coordinates a single login
per workspace: queue group paused, `login_pending` set, one `inputsecret` prompt, `p4 login`
via stdin, `epoch` bumped on success, waiters retried. `probe()` and the backoff timer handle
recovery from offline.

#### `core/login.lua`
Loaded with the first login (`Conn:login` forwards to it). `login(conn, cb)`: the password
prompt, then `p4 login` with **no timeout**: with browser-based multi-factor authentication it
waits until the sign-in finishes in the browser (the call timeout used to kill it there, leaving
the workspace `offline_auth`). After `BUSY_MS` (500 ms) still running, a busy pop-up says
"Waiting for the sign-in to finish…" with Ctrl+c (`toast.busy` cancel → the process's
`on_spawn` control; a cancelled login is `offline_auth`, "login cancelled"). A failure says p4's
own words: an error record, stderr, else a lower-severity message (never the runner's `exit N`).
`watch(conn)` runs when a connection becomes `offline_auth` (`Conn:_set`): a FocusGained
autocmd (throttled by `poll.focus_throttle`) runs `check(conn)`, `p4 login -s` (probe, no
prompt, not observed), and a valid ticket brings it back online (`epoch` bumped; pending
buffers retried): a login finished in a terminal, P4V or the browser counts.

#### `core/queue.lua`
A global queue of process jobs: `cap` concurrent jobs (config `runner.concurrency`),
three priority FIFOs (`interactive`, `buffer`, `background`), in-flight de-duplication by
`key` (a second identical request shares the first one's result), and per-group
`pause`/`resume` (a login pauses its workspace only). Sharing never cuts a caller short: a
job still waiting takes the longer timeout (`job.timeout`, read by `start`, so `ws:run`
passes it through the job) and the higher priority of its callers; a running job with a
shorter timeout than a new caller's isn't joined: the new one runs too, and later callers
share it (`waiters[key]` is the newest job; each job keeps its callers in `cbs`). `pending_count()` is used by tests.

#### `core/runner.lua`
`run(spec, cb)` spawns p4 with `vim.system` — no shell, argument list only. Tagged calls add
`-Mj -ztag` and decode JSON lines incrementally in the stdout callback
(`parse.line_splitter`). It enforces timeouts (SIGTERM at the deadline, SIGKILL 2 s later),
supports cancellation (`on_spawn` receives `{ cancel = fn }`) and streaming (`on_record`
receives each record, in a fast context — plain Lua only). With `keep_records = false`, data
records only go to `on_record` and `res.records` stays empty (messages are still kept, so
`res.errors` / `res.warnings` / `res.all` work); `res.count` counts data records either way.
A sync of 100k files uses it: kept, its records peaked at ~80 MB of Lua heap (~33 MB without
them). Every call is recorded in
`core/log` (argv, cwd, duration, outcome) and, when debugging, in the debug log. `cut(res)`:
the run stopped before p4 finished its answer (timed out, cancelled, killed by a signal, or
exited with a failure p4 gave no message for, such as a crash or a dropped connection). The
runner keeps the records that arrived, so such a result can look like a short answer.

#### `core/parse.lua`
p4 output parsers. `json_line` decodes one `-Mj` line; `classify` splits records from
messages (a message has `severity`+`generic`, or `data`+`level` only); only `severity >= 3`
counts as an error. `indexed(rec, names)` unfolds p4's numbered fields (`rev0, change0, rev1…`
and two-level `how0,1`) into arrays. `jsonl` parses a whole output at once; `ztag` is a
fallback parser for the plain `-ztag` text format.

#### `core/env.lua`
`enviro()` parses the `P4ENVIRO` file; `get(name)` reads a p4 setting from the environment or
that file; `config_name()`, `has_env_client()`; `child_env(cwd, mode)` builds the child
environment (`PWD = cwd`; internal mode neutralises `P4DIFF`/`P4MERGE`/`P4EDITOR` and unsets
`P4PAGER`); `p4_bin()` resolves the configured binary.

#### `core/cache.lua`
`lru(max_bytes)` — a doubly-linked, byte-accounted LRU. `content()` is the session-wide cache
of revision content (`<server>|<depotFile>#<rev>`, only for immutable numbered revisions),
sized by `cache.content_mb` (48 MB).

#### `core/log.lua`
A ring buffer (size `log.size`) of every p4 invocation, shown by `:P4 log` and aggregated by
`:P4 debug timings`.

#### `core/debug.lua` and `core/debug_impl.lua`
The front end is tiny because everything on the activation path requires it: while debugging
is off, `dbg.log()` is a boolean check. The implementation (buffered writes every 250 ms,
rotation, snapshots, redaction of secrets) loads only when enabled (config, `PERFORATED_DEBUG`
env, or `:P4 debug on`). `dbg.timing(name, ms)` keeps fixed-size aggregates for
`:P4 debug timings` and is always on (one table update).

#### `core/updated.lua`
Warns once ("restart Neovim") when the plugin's own files change on disk under a running
Neovim: modules already loaded stay old while later `require`s load the new files, and the two
can disagree (a function one calls that the other doesn't have yet). `start()` (from the
workspace's first autocmds) stamps the newest mtime and count of `lua/perforated/**/*.lua`;
`check()` compares on FocusGained, after lazy.nvim's `LazyInstall`/`LazyUpdate`/`LazySync`,
and at the top of `Workspace:run`, at most every `THROTTLE_MS` (5 s; about 85 stats).

#### `core/events.lua`
`emit(name, data)` fires `User Perforated<Name>` (scheduled if called from a fast context).

### p4 wrappers

#### `p4.lua`
Typed wrappers returning parsed data. `key(ws, path)` is the cache key (lower-cased on
case-insensitive servers). `fstat(ws, paths)` batches local paths through `-x -` and returns
records by key plus "missing" reasons (not in view / no such file) per path. All three opened-file
fstats (`fstat`, `fstat_opened`, `changelists.fstat_change`) pass `-Or`, for `resolveAction0`:
how p4 recorded the file's resolve ("merge from", "edit from", "copy from", "ignored"), which the
client view marks (auto-merged, tool-merged, took theirs, kept yours).
`fstat_opened(ws)` is `fstat -Ro -Or //client/...`, shared by concurrent callers until
`opened_changed(ws)` (see [§18.7](#187-you-open-the-client-view-p4)). Local paths passed as p4 file arguments are
escaped with `escape` (`@ # % *` → `%40 %23 %25 %2A`; `add` takes names literally, with `-f`
when they contain wildcards). A `#rev`/`@CL` suffix is cut only from depot paths, or from a
local name that isn't an existing file, so `icon@2x.png` keeps its name. `base_spec(rec)` decides the diff base (`#have`,
or the moved-from file). `cached(ws, spec, snapshot)` gives a revision's lines when they are known
already, without p4. `print(ws, spec)` returns lines, cached when immutable (other specs from `opts.snapshot`, a
`snapshot()`, once printed into it);
`print_batch(ws, specs, opts)` prints several specs in one call and keeps each answer as
`print` would (every cache entry is sized as its bytes plus 40 per line, the Lua strings) (content cache, or `opts.snapshot`),
and a `print` of one of its specs meanwhile waits for it (`batched`), printing alone if the
batch had no answer for it. p4 answers `-x - print` in order and skips what it can't print,
so each header record is matched to the next spec naming it (`#N` by `rev`, `@=N` by
`change`, else the depot path). A snapshot records the content-cache keys printed for it
(`cached`, only ones not cached before); `release(snap)` drops them and its content.
`print_batch` runs with no timeout (its time grows with the files' size), and a cut-off answer
(`runner.cut`) keeps nothing of the file it stopped inside: the files before it ended where
the next header began, the last one may be incomplete.
`pending_changes`, `new_change`, `edit`, `add`, `reconcile_add` and `revert` are forwarders
to `p4_cmds.lua` (run on request, so loaded with the first one). `snapshot`, `release`,
`renew` and `print_batch` are forwarders to
`p4_batch.lua`, which only the diff tab, the identical-files check and the lists (`:P4 hunks`
prints the bases it needs with `print_batch`) use: it
loads with them, keeping its code out of the startup memory (`make bench`). `print` and
`keep` stay here, and `print_batch` reaches the shared state as `p4._batched` and
`p4._keep`. `pending_changes`, `new_change`, `edit`, `add`,
`revert` (all through `-x -`) and `latest_changes` (the poll probe).

#### `changelists.lua`
Changelist queries used by views and operations: `describe` (files, optionally shelved),
`shelved_files`, `shelf` (one `describe -S -s CL`: a pending changelist's header — status,
client, description — and its shelf, shelved files or not), `fstat_change` (`fstat -Ro -Or -e CL
//client/...`: this client's files opened in one changelist, `default` too), `all(fns, cb)`
(runs queries at once and answers when every one has: the pre-checks before a pop-up never
wait on each other), `submitted_changes` (paged, scoped to the client by default; `anywhere` for
every depot), `have_change` (the Sync CL), `clients` (the user's clients, for `gW`), `status` (`p4 status [-m]` for reconcile, with job options),
`reopen`, `opened_by_user` (the "all my clients" scope), `change_status`, and the change spec
helpers used by the description editor (`change_spec`, `save_spec`, `spec_get_description`,
`spec_set_description`). `describe`, `shelved_files`, `shelf` and `change_status` pass an
`err` when p4 didn't answer or was cut off (`runner.cut`), so their callers can tell "no
such changelist" or "no shelf" from "unknown": `:P4 change N`, integrate and delete say they
couldn't read the changelist instead of acting on a wrong answer.

### Buffers, signs, status

#### `buffer.lua`
Per-buffer state (`BufState`, [§20](#20-data-model)) and the pipeline in
[§18.3](#183-the-buffer-gets-its-status-and-signs). Notable details: `ATTACH_CALLBACKS` is one
shared table for `nvim_buf_attach` (no closures per buffer); stale async diff results are
dropped by generation, and only one worker diff runs per buffer (`diffing` / `dirty`);
`debounce_ms(lines)` scales the re-diff pause; `detach` drops the cached fstat of a file that's no longer shown and
isn't opened (found by the memory soak test); `rekey` recomputes keys after the case-handling
is learned; a renamed buffer (`:saveas`) re-attaches for its new path; `find(path)` looks a
buffer up by exact name (`vim.fn.bufnr()` treats its argument as a pattern); when enabled,
blame and the LSP code-action server attach here; `when_ready(buf, cb)` calls back once the
buffer shows its file opened with the base for its signs loaded (or given up on), which a
check-out waits for before reporting.

#### `signs.lua`
`render(buf, hunks)` — one extmark per hunk with `end_row` spreading the sign over the
range. `render_stale` puts a "stale" marker on line 1. `nav` (`]h`/`[h`), `preview` (in
`signs_preview.lua`, loaded on first use; a float
with the hunk's unified diff: in a change hunk old and new lines are paired in order and
`_word_diff` marks the changed words (`PerforatedPreviewText`); token-level `vim.text.diff` over
word / whitespace / punctuation runs, nothing when only whitespace is in common; the file's
filetype only with `diff.syntax`; the line colours are ranged `hl_eol` highlights, since a
`line_hl_group` is drawn over ranged highlights whatever their priority; one preview at a time (the same hunk again enters it, so `BufLeave` is ignored while entering; another hunk replaces it, closing it first so its `<Esc>` mapping is given back before the next one saves the buffer's own); closed by moving, insert mode, leaving the entered float, or `<Esc>` — a temporary mapping
in the file's buffer that gives back a buffer-local `<Esc>` the user had) and `reset` (replace the hunk with the base lines).

#### `status.lua`
Statusline data only — never calls p4. `update(buf)` fills `vim.b.perforated_status_dict`
(status, action, change, have/head, stale, unresolved, added/changed/removed counts, modified,
client, connection) and a ready-made `vim.b.perforated_status` string from `statusline.format`
(`tokens(d)` / `format(d)`; a template, or a function of the dict), skipping updates that
change nothing; `update_ws` fills `vim.g.perforated_status` (workspace markers: stale /
unresolved counts, offline or login needed). Changes are coalesced into one
`User PerforatedStatus` event and a statusline redraw. `is_stale(rec)` is used everywhere.

#### `checkout.lua`, `checkout_ops.lua` and `checkout_prompt.lua`
The check-out flow in [§18.4](#184-you-start-typing-in-an-unopened-file), add-on-write
(`checkout.add_on_write`), and the `edit`/`add`/`revert` operations used by every view and
command (each reports errors, refreshes affected buffers and emits `Changed`). The operations
live in `checkout_ops.lua`, behind forwarders in `checkout.lua` (`checkout.edit` etc.): nothing
runs them until a file is changed or a command is given. Global hooks
are installed once and look up tracked buffers. The add question is scheduled after
`BufWritePost` (`asking[buf]`); a write that quits (`:x` in the last window, `:xa`) reaches
`ExitPre` before it is asked, and Neovim runs scheduled callbacks while it shuts down, where a
menu is never drawn. So `checkout_prompt.hold_quit` (from an ExitPre hook in `checkout.lua`;
loaded only then) takes the pending questions and holds the quit:
Neovim refuses to quit when an ExitPre autocmd closes the window being quit, so it replaces that
window by a split of itself. `ask_then_quit` then asks each in turn (`checkout_prompt.prompt`'s
`on_done`: added / failed / declined) and quits as the user did (`:quit` from one window, `:qa`
from several), unless an add failed. The scheduled question does nothing once `v:exiting` is
set. `checkout.dirs` restricts automatic
behaviour to some directories. `edit` and `add` show a centred busy pop-up (`toast.task`)
until their buffers show the files opened, and report only then (`settle`, §18.4). The write hooks compare the file written (`ev.match`) with the buffer's path: `:w
other.c` doesn't touch the buffer's file, and offers to add `other.c` instead
(`checkout_prompt.add_other`, which fstats it first). `M._session.skip_files` holds the files
the add prompt's `s` silenced for the session, by path (`M._skipped` compares them case-folded
on case-insensitive servers: cache keys fold only once `p4 info` has said so). The prompt (which can ask about a buffer or a
bare path) and changelist picker live in `checkout_prompt.lua` so the activation path doesn't
load UI code.

#### `poll.lua`
Stale/unresolved detection ([§18.6](#186-stale-files)). It tracks focus itself
(`M.focused`, from `FocusLost`/`FocusGained`), so polling pauses in an unfocused Neovim from
the start and the toast module isn't loaded on the activation path. `refresh(ws)` also keeps the fstat
cache honest (drops entries of files no longer opened) and pushes fresh records into loaded
buffers (matched by depot file, or by path for a file that had no record); a buffer whose
file is no longer opened gets its own fstat. With `opts.files` (and `ws.opened` known) it runs
one `fstat` of those files instead of `fstat -Ro` of every opened file (`opened_with`): the
answers are merged into `ws.opened` (a file not opened, or not in the depot, drops out; one
a cut-off answer didn't get to stays as it was), and the named files' buffers take their
records from it. An answer older than the one applied
(`ws.opened_at`: when that refresh was asked) is dropped: a full refresh that started before
a change can end after the quick follow-up to it, and must not undo it. It also follows the plugin's own
changes: one `User PerforatedChanged` listener collects what a burst of events named and
waits for it to settle, `FOLLOW_FILES_MS` (30 ms) when every event named its files,
`FOLLOW_MS` (300 ms) otherwise, then runs one `refresh(ws)`, of those files or of everything,
with `runner.timeout` (an action asked for it), so buffers, counts and statuslines don't wait
for the next poll (which never comes with `poll.interval = 0`). Actions therefore don't
refresh their buffers themselves (`checkout.refresh_bufs` does only for a workspace the poll
doesn't follow, `poll.following(ws)`). It ignores `poll` and `refresh` events and `no_files`
ones, skips a full one when a refresh already started after the newest event (a sync runs
its own), and while one runs, later events only owe one more. `settled(ws, cb)` answers with
the opened files once no event is owed an answer and no refresh runs (the client view and
the resolve lists after a change). The following (`opened_with`, `settled`, the follow-up
and its state) lives in `poll_follow.lua`, loaded with the first change: `poll.refresh` finds
it in `package.loaded` (`begin`/`finish` count refreshes for `settled`), keeping it out of the
startup memory (`make bench`). A refresh that follows a plugin event emits no `poll`
news for the files the events named: their listeners already heard of them (else the client
view would refresh twice). `begin` returns what the events since the last refresh started
named (`named`, path keys and depot paths; `all` when one named nothing), and any other file
whose record differs is still news (`poll_news.opened`'s `known`): a file opened, unshelved or
synced elsewhere while the plugin changed another would otherwise show without its changed
marker until `<F5>`. An event can carry the files' new records (`checkout.changed`'s
`records`, path key → record: `p4 edit` builds them from its own answer); the follow-up then
answers those files without asking p4 (`opts.known` to `opened_with`), and a later event
naming the same file without one makes it ask again (the newest event decides).
`refresh(ws, opts, cb)` passes the opened records to `cb` (nil on failure). The per-buffer `BufEnter` throttle table is cleaned on `BufWipeout` (another soak
test finding).

#### `modified.lua`
"Changed vs unchanged" for opened files: `query(ws, paths)` runs `p4 diff -sa` (p4 compares
locally; no timeout, as p4 reads every file). A failed or cut-off answer (`runner.cut`) is
`nil`, unknown: the view shows no markers and nothing is stored. The marker cache, `ws.markers` (key → `changed`, `stat`, `base`), keeps every
answer with the file's local stats taken just before p4 compared it (`mtime` in ns and size,
`stats`) and its base revision (`p4.base_spec`). `markers(ws, recs, opts)` answers from it:
`valid` keeps the entries whose stats and base still match (an edit anywhere moves the stats,
a sync or resolve the base), one `diff -sa` asks the rest and `store`s them; `opts.fresh`
asks all, `opts.all` (every opened file) drops other entries (`prune`). Its users: the client
view, the opened-files picker and `:P4 opened` (`lists.opened_items`, started with
`ws.opened`, then the files its answer adds), the describe view of a pending changelist,
`:P4 hunks` (prints and diffs only files not known unchanged) and `same.check` (an opened
file against its base: from the cache, else `diff -sr`, whose answers are stored too; a
cut-off one stores only the files it names).
`query_stat` is `query` with the stats taken before it and the time it asked; `remember`
stores such answers once the records are known. A file without stats from before (not in
`ws.opened` yet: the first refresh in a fresh Neovim) is stored only when its mtime is
`SETTLED_S` (2 s) older than the query, so it can't have changed while p4 compared it. A
check-out starts its file's entry with one `diff -sa` of it: storing "unchanged" without asking
would be wrong after `sync -k`, `flush` or on an allwrite client. Idle workspaces and a
case-folding change clear the cache. `overlay(ws)` uses loaded buffers' own diff state for unsaved edits; `is_changed`
combines them (adds/deletes/moves always count as changed); `marker(changed)` returns the `●`
chunk and the row highlight.

#### `blame.lua`
Current-line blame: a debounced `CursorMoved` handler reads the annotation of the file's
revision (cached by `history.annotate`), maps the cursor line to the base line through the
buffer's hunks (`views/base.base_line`), and shows `CL {change} • {user} • {date} • {desc}`
as end-of-line virtual text. One request at a time (`current`): asking for another revision
cancels the one before (after asking, so the same revision keeps sharing its request). A
failed annotate is kept in `failed` (workspace key + spec → time) and not asked again for
`M.FAIL_MS` (5 min); cancellations never call back, so they aren't failures. `forget()`
(from `:P4 refresh`) clears it.

### Diffs and revisions

#### `uri.lua`
`perforated://<depot spec>` buffers. `buffer(ws, spec)` creates or reuses the buffer and
loads it directly (not relying on `BufReadCmd`, which doesn't fire inside other
autocommands); `read(buf)` fills it via `p4.print`, at once when `p4.cached` knows the text already (cached,
or in the snapshot: no frame draws it empty), else asynchronously, sets the filetype from the
depot path, keeps the buffer read-only (with `readonly` off while writing, to avoid W10) and
refreshes diff mode in windows showing it, lining the sides up again (`diff.view.align`, once more on the next tick: the new content's filler lines settle on the first redraw; skipped when a window has closed by then).
While a read runs the buffer is empty (nothing of it is diffed) and a "Loading <spec> …" float
sits in the middle of each window showing it (`place_notes`: below the winbar, which a
`relative = 'win'` float's row 0 is on; kept in step on BufWinEnter, WinResized, WinClosed and
BufWipeout, all scheduled; closed when the content or the failure arrives). Revision buffers outlive their views (`bufhidden=hide`), so
reusing one of a *mutable* spec (`@=CL` shelves, `#head`, `@label`) reads it again, keeping the
old text until the new arrives; only numbered revisions (`#N`) are reused as they are.
`buffer(ws, spec, snapshot)` takes a `p4.snapshot()` (the diff tab's): its first print of a
mutable spec is kept there (`print` with `opts.snapshot` answers from it), and a buffer that
holds that snapshot's content (`b:perforated_snapshot` = its id) isn't read again. The
snapshot reaches the read that `bufload`'s BufReadCmd runs through `first_snapshot[buf]`.
`when_loaded(buf, fn)` calls `fn` once the buffer has its content (at once if it isn't
loading): the single-file diff closes its "Opening diff view…" with it.

#### `diff/engine.lua`
In-process diffs: `hunks(base, cur)` via `vim.text.diff` (`result_type = 'indices'`, myers +
indent heuristic), `hunks_async` on a worker thread for big inputs, `to_hunks` normalising
into `{ type, a_start, a_count, b_start, b_count }`, `summary` (added/changed/removed counts).

#### `diff/view.lua`
`:P4 diff`: `resolve_spec(rec, rev)` understands `#N`, `#head`, `@CL`, `@=CL` (shelved) and
`prev`; `pair(ws, left, right)` opens a native side-by-side diff in a tab (`q` or `:q` in either
side closes the whole tab; fires `User PerforatedDiffOpen/Close`). Every diff window gets a
winbar header from `side_label` (a side's optional `label`, else derived: `@=N (shelved)`,
`(workspace)`), set through `diff/count.lua`, which adds the change count. `diff_when_loaded(wins,
after)` turns diff mode on (`diffthis`) once no window shows a revision still loading (`pair`,
its `<F5>`, the diff tab's file switch): a diff with an empty side draws the other one all added,
unfolded, until the text arrives (a flash; a screenful on a slow server). Meanwhile both sides
show as they are; `after` (colours again, `align`) runs when it comes on, unless the windows show
other buffers by then; `clear_header` drops
it (and stops the count) before the window shows another buffer or closes, because Neovim
remembers window-local options per buffer and the user's file would keep it.
`change_keys(tab, buf)` maps `Ctrl+1` / `Ctrl+2` (`[c` / `]c`) in a diff side through
`tab_key`, unless `keys.p4v = false`. `side_win(win)` hides a diff side's sign column (window-local; `clear_header` restores it
with the winbar, before the window shows another buffer or closes). `align(ref, other,
place)` lines up the two sides: scroll-bound windows only follow a window that scrolls, so a
side shown at a remembered position, or filled later, would stay out of line until the cursor
went there. `place = 'top'` (how every diff opens, and `<F5>`) puts both at line 1, with the
lines only the other side has above it in view; a table from `place(ref, other)` puts both back
(the diff tab keeps one per file it has shown). It runs again on the next event-loop turn (diff
folds settle on the first redraw) and from `uri` when a revision arrives. Until then that side is
empty and so isn't scroll-bound: Neovim would drag the other side down to line up with it. `align`
tells `ui/scrollsync.lua` where it left the windows (`settled`), so its own scrolling isn't taken
for the mouse wheel's. `pair` refreshes on `<F5>`; `info.left` says what its left side is now.
`tab_key(tab, buf, lhs, fn)` maps keys that act only inside one diff tab, so `q` works in the
user's own file there and does its usual job everywhere else; `external` launches the user's `$P4DIFF` with their
environment (a terminal tab for terminal tools, detached for GUI tools). Identical sides give
a message instead (`same.lua`).

#### `diff/count.lua`
The number of changes in a diff and the cursor's, at the right of the right side's header:
`change 2 of 5`, `after change 2 of 5`, `5 changes`, `no changes`. `attach(win, base, opts)`
sets the header `base` and counts; `opts.quiet` (the left side: `header(…, left = true)`) counts
without showing it, since the sides move together. The label is worked out in the side with the
cursor: the two number the same place differently where one has lines the other hasn't.
`detach(win)` stops (from `clear_header`). Users: `diff/view.lua`'s `header` (single diffs and
the diff tab's sides) and time-lapse's incremental diff (`◆`, its only header).
`blocks(win)` finds where changes start by running `]c` in the window from line 1 (its view
restored, `cursorbind`/`scrollbind` off meanwhile so the other side doesn't follow), then where
each ends with `diff_hlID`; lines only the other side has after the last line (`diff_filler`)
are a change at the last line. It costs about the changes, not the file's length (a line-by-line
walk took 56 ms on 20k lines). A count runs on `DiffUpdated` (diff opened, a revision arrived, an
edit, `<F5>`), once per burst and 300 ms later in Insert mode; `CursorMoved` and `WinEnter`
only look the line up among the blocks (`label`, a binary search) and set the winbar when its
text changes. The blocks and the shown text live in window variables (`w:perforated_count_*`).
Budget: `make bench` "diff count".

#### `diff/tab.lua`
`M.open` makes the tab's snapshot before the identical-files check (a refresh renews the open
tab's, `state.renew`), starts printing the first file's sides into it (the focused one, or
the first: `alone`, so the check's own print of them joins those runner jobs) and passes it
to `same.check` with `keep_kb = diff.prefetch.max_kb`. A shelf against the workspace is
answered by one `diff -f -sl` (see `same.lua`). `same.check` prints the depot sides
of content comparisons with `p4.print_batch`, `same.BATCH` (50) specs a call, sharing one
byte `budget` across the calls: content within it is kept (snapshot or content cache), the
rest only compared. With no tab to show (every file identical), the snapshot is released.

The multi-file diff tab: a file panel plus a native diff pair; files load when selected
(`move_to`, from `CursorMoved` and `state.step`: a move after `M.SELECT_MS` (50 ms) of
stillness shows its file at once, closer moves restart a timer and only the last one shows;
`state.step` counts from the file pending, and `show_entry`, the direct path for a revert or
refresh, drops it) (the
files after the shown one print ahead with `p4.print_batch`, into the tab's `p4.snapshot()`,
so shelved and `#head` sides print once for the tab's life, revisits and tab switches
included). `prefetch(i)` looks at the next `diff.prefetch.files` entries and asks for those
not yet asked for (`asked`), up to `max_kb` in all; an entry over `file_max_kb` is left to
print when shown. Sizes are estimates on the entry (`size`): describe's `fileSize` for
shelves and submitted changelists, the local file's size for opened files, `file_max_kb`
when unknown. Closing the tab calls `p4.release` and deletes the revision buffers it loaded
(`created`: not loaded before) that no window shows. `<F5>` (`state.refresh`, the panel's
`refresh` action and a key in both sides) re-runs the opener's `reload` (each opener sets
`opts.reload`; `change_again` picks what a changelist re-queries: a shelf's files, the opened
files of one of your pending changelists, a submitted changelist as it was, another client's
files as listed) with `{ into = state }`: `M.open` then hands the new files to
`state.replace` instead of opening a tab (or closes the tab when nothing differs).
`replace` renews the snapshot (`p4.renew`: mutable specs print again, the cached revisions
stay owned), frees revision buffers no longer listed, runs `:checktime` on the workspace
buffers, re-renders and shows the same file (`depot_file`, else the label) or the one now in
its row. A failed re-query ends through `notify(..., opts)`, which clears `refreshing`;
`<Tab>`/`<S-Tab>` step the diffed files; in the panel
`j`/`k`/`<Down>`/`<Up>` move over every file row (`rows`: the diffed files, then the rows of
`files` sections) with wrap-around, and the `CursorMoved` handler moves any other motion to the
nearest file row; a row of a `files` section leaves the diff as it was; `q` (any window) and `:q` (any of the three windows) close the
whole tab. The panel's keys are an action registry (`panel_actions`, also `M._panel_actions` for
`make doc`) attached through `keys.attach` with a small stand-in tree: `node_at` gives a
`{ kind = 'file', item = entry }` node on the file rows (`row_entry`), and nothing elsewhere. That brings `?`,
the `.` menu and a footer (`ui/footer.lua`, updated on `CursorMoved`). `o` opens the file in
the window the tab was opened from (or another file window there, else a new tab; never a diff
side: `base.file_win`), `r` reverts
entries with `client_file` (opened files of this workspace only) and re-renders the panel
without the file. Panel lines put the name before its folder (`panel_line`). Shelf-vs-workspace puts the shelf left, the workspace file
right. Before opening, `one_sided` takes out the files with nothing to diff: deleted files
(action `delete`, `move/delete`) to "Deleted (N):", files without a left side (add, branch,
a first revision) to "New Files (N):"; both are `files` sections, whose rows the cursor can
rest on (`o`, `r`). Every remaining pair is checked with `same.check`: identical files go to
an "Identical (N):" section; if none is left to diff, the tab doesn't open and the pop-up
lists the sections. `M.open`'s `opts.extra` adds more listed-only sections below it:
`open_shelf_vs_workspace` runs `p4 where` on the shelved files and `fstat -Ro` (opened files)
in parallel and passes every opened file the shelf doesn't hold as "Not in Shelf (N):" (named
in the pop-up instead when every shelved file is identical). Sources: `open_change` (pending, shelved, submitted), `open_opened`
(`:P4 diff -a`), `open_shelf_vs_workspace`. `opts.focus` (a depot path, matched against
the entries' `depot_file`) picks the diffed file shown first: `D` on a file row in the client
view (whose `diff_all` takes the file's changelist row from `cl_node_of`: the parent, or in
"Needs attention" the `cl:<client>|<change>` node), `:P4 changes` and describe.

#### `diff/look.lua`
How diff windows look (`diff.colors`, `diff.syntax`), done entirely with window highlight
namespaces (primer: [§7.1](#71-highlight-groups-and-colours-a-primer)), so nothing global
changes and other tabs keep their theme. Two namespaces: `ns_code` for the diff sides and
`ns_ui` for the file panel. `build()` fills them from the current groups (`nvim_get_hl(0,
{})`):
- **No syntax** (`syntax = false`): every group not in `KEEP` (UI groups by name prefix: line
  numbers, cursor line, selection, search, diff colours, diagnostics, LSP references, spell,
  winbar, signs, `Perforated*`…) is set to `{}` — no colour, so the text is plain and the diff
  line backgrounds still show. Treesitter and LSP keep running on the buffer, so the same file
  in another window stays coloured.
- **The plugin's palette** (`colors = 'perforated'` or a table of overrides over `PALETTE`,
  onedark's light style): UI groups and the classic syntax groups from the palette; treesitter
  and LSP captures map onto those by their first component (`CAPTURE`: `@keyword.return` →
  `Keyword`, `@lsp.type.class` → `Type`, variables plain). The panel always gets syntax
  colours, since its tree uses them for its own UI.
- `colors = 'colorscheme'` with `syntax = true` sets no namespace at all.
- **The "Loading …" note** (`uri.lua`) is a float of its own, and a float doesn't share its
  window's namespace: with the palette it took the global colours (a dark box in a light
  window). A third namespace, `ns_note`, holds only `Normal`/`NormalFloat` in the palette's
  `note_fg`/`note_bg`; `note_ns(win)` gives it for a window showing `ns_code` with a palette.
  The note then drops its `winhighlight` (whose targets resolve in the global namespace even
  when the float has its own). `apply` restyles notes already open (`uri.restyle_notes`).

`apply({ [win] = 'code' | 'ui' })` is called by `diff/view.lua` (both sides) and
`diff/tab.lua` (sides and panel), and again by the diff tab after every file switch with
`{ rebuild = false }`: switching runs `:diffoff` / `:diffthis`, which fire `OptionSet`, and a
user's hook there may reset the window's namespace. It rebuilds first, picking up groups plugins created since
(about 3 ms for 1300 groups, benchmarked), and the `ColorScheme` autocmd rebuilds after a
theme switch. A namespace's entries can't be removed (`{}` means "no colour"), so each settings
combination gets its own namespaces. The windows close with their tab, so a namespace never
outlives the diff.

#### `same.lua`
`check(ws, pairs, cb)` answers "identical?" for many pairs, cheaply: depot-vs-depot by digest
(one `fstat -Ol` for all specs), opened-file-vs-its-base by `p4 diff -sr` (one call, no timeout), any
other revision (a shelf's `@=CL` too) vs a saved workspace file by one `p4 -x - diff -f -sl`
(`same`/`diff`/`missing` per file, opened or not: p4 checks the local file against the
revision's digest, so no content comes back; measured, 940 bytes from the server for a 23 MB
shelved file, against 23 MB for `print`), and only otherwise by content. `diff -sl` answers
name the client file, not the revision, so a second revision against the same file, and any
file it doesn't answer (not on the client, not in its view, the revision not found), falls
back to content; specs already printed by then are reused (`printed`). `or_open(ws, left, right, open)` either says "identical" or opens;
it starts the single-file diff's "Opening diff view…" (`diff.view.start_busy`, also started
earlier by `diff.view.open` and the client view's file diff), which `diff.view.pair` closes
once both sides have their content (`uri.when_loaded`) and the identical answer closes at once.

#### `load.lua`

Opens workspace files: `buf(path)` (bufadd + bufload) and `open(cmd, path)` (`edit`, `tabedit`,
`tabnew`). Neovim can raise an error for a file it did load (a damaged undo file, E823; a
failing autocmd): if the file is loaded, that is a warning and the action goes on; otherwise the
error is raised. Use these rather than `vim.fn.bufload` / `:edit` for the user's files.

#### `revs.lua`
Helpers for comparison sides (`{ spec }`, `{ path }`, `{ empty }`): `lines` (content),
`diff` (identical-check, then a diff pair), `open` (a revision or file in a new tab), `where`
(depot → workspace paths in one call), `unified` (unified diff lines for inline diffs).

### History, annotate, time-lapse

#### `history.lua`
`filelog(ws, path, opts)` (paged, follows branches with `-i`, returns flat revision records
including the "branched from" source), `annotate(ws, spec, opts)` (`annotate -c -i -u -q`: one
call gives each line's changelist, user and date; with `descriptions = true` it also runs
`filelog -l -i` for descriptions; results for numbered revisions are cached, 8 entries, with
in-flight sharing; both calls run with no timeout. A cut-off annotate is a failure, and one
whose descriptions couldn't be fetched (`filelog` and the `describe` of the rest failed) is
shown but not cached. It returns `{ cancel }`: a cancelled
caller's `cb` is never called, and once every caller sharing the request has cancelled, its
p4 calls are killed (`on_spawn` controls) and the next ask starts afresh; the annotate view
cancels on close and on `~` / `<BS>`), and the Swarm URL (`swarm.url` or the `P4.Swarm.URL` server property)
with `swarm(ws, change)`, which copies a changelist's review URL. A property query that
failed isn't remembered (only an answer, even "none", is kept for the session).

#### `timelapse.lua`
The time-lapse engine ([§18.8](#188-you-step-through-a-time-lapse)): `load` (filelog +
`annotate -a`, size guard `timelapse.max_bytes`, the newest `timelapse.window` revisions first;
returns a loader whose `cancel()` stops it), `parse` (line arrays `{ text, lo, hi, bytes }`,
joining chunked long lines), `stitch(a, b, j)` (joins an annotate of ..j with one of j..),
`lines(list)` (arrays from `{ text, lo, hi }` items, for tests and the bench), `keep(tl)` /
`kept()` (closed time-lapses for a quick reopen), `signature`, `loaded(tl, n)` (whether n is
in yet), `revision(tl, n)` (lines and their indices, LRU of 8),
`changes(tl, n)` (added lines and deleted lines grouped by where they'd sit), `range(tl, a, b)`
(for range mode), `transition(tl, from, to, lnum)` (buffer edits + cursor anchor + changes in
one pass), `anchor`, `step`.

### Operations

#### `ops.lua`
The checks before a confirmation run at once (`changelists.all`): submit asks
`fstat_change` (the stale / unresolved warnings, fresh) with `shelf` (description, shelf count);
delete asks `shelf` (status, client, description, shelf) with `fstat_change` (the files to move
or revert), plus a `describe -s` only for another client's changelist (`change.allow_force`),
whose opened files only it sees; re-shelving a whole changelist asks `shelved_files` with
`opened -c`. A shelf that couldn't be read stops the shelve: `shelve -f` would otherwise
replace it without the "Replace?" question.
The default changelist can't be shelved: `shelve_default` asks `fstat_change(default)` for
the depot paths (all, or those of the given files), confirms, opens `change_editor.new` with
`files`, whose `p4.new_change` sends them in the spec's `Files:` field (p4 moves them with the
same `change -i`; it accepts only depot paths there), then shelves the new changelist. Submitting
the default changelist takes its description from `change_editor.compose` (the float, no p4
call; `submit -d` keeps every line).
Shelve (`shelve -f`, plus `-a leaveunchanged` with `shelve.unchanged = 'leave'` and
`--parallel=threads=N` with `shelve.parallel`; the report counts the files p4 named minus its
"unchanged, not shelved" records, and notes unchanged files whose older version `-f` kept in the
shelf; confirmation before replacing; when a whole changelist is re-shelved and
one `opened -c` shows the shelf holding files no longer opened in it, a third choice "replace
all" runs `shelve -r` and the prompt lists those files), delete shelved files, unshelve (into the
shelf's own changelist when it's yours, else a picked one; `-f` only after confirming, and
only for the files p4 refused, from its "Can't clobber writable file" messages: the others are
unshelved already, and their records count once; a refused file's record doesn't) — each
with a centred busy pop-up; shelve and unshelve show theirs from the start (`toast.task`), while
they check the shelf or find the target, hidden while the confirmation or picker is up and shown
again for p4's work; they move file content, so they run through `jobs.run`, like every command
that changes files;
submit (a confirmation float with warnings about stale/unresolved/shelved files; failures to
quickfix; "Submitting CL N…" from the command on like shelve's, hidden for the float or the
description editor; a quiet job, so the busy pop-up and the result replace the job's
pop-ups), sync (confirmation with an on-request **Preview** via `sync -n`; runs as a job,
with `keep_records = false`: each file's path and action go into two arrays as the records
stream in, for the counts, the reload and the can't-clobber check;
reloads unmodified buffers without prompts; afterwards can't-clobber files, files named by
other errors and every unresolved file go to quickfix, and `after_sync` shows a centred pop-up
whenever something didn't go as asked (files p4 wouldn't overwrite, other errors; "must
resolve" and "up-to-date" are expected) or files need resolving, offering to resolve now; the
job's result message counts each kind), sync to a changelist and its picker, delete (closes the
buffer), move (renames the buffer and keeps unsaved edits), delete a pending changelist
(moving or reverting its files and deleting its shelf first; "Deleting CL N…" from the command
on, hidden for the confirmation). Messages of the form
`<file> - <reason>` become quickfix items (`file_items`; paths may hold spaces and ` - `, so it
splits before the wanted reason, then after the revision, then at the last ` - `).

#### `resolve.lua`
`run(ws, paths)`: `resolve -am` (p4 takes clean merges), then `resolve -n -o` to find the
remaining conflicts; for each content conflict, base and theirs are printed to temp files and
the merge tool (`merge.tool` or `$P4MERGE`) runs as `tool base theirs yours merged`. The temp
files sit under a folder naming the role and revision, then the depot path (`_merge_path`:
`<tmp>/theirs #7/server/main/src/file.cpp`; tools show paths). For p4merge (`tools.exe`: the
program after `NAME=value` words and `env`) `_titles` puts `-nb -nl -nr -nm` titles first:
depot paths and revisions, "source"/"target" when theirs is another file (an integrate); the
target's depot path and have revision come from one `fstat`, fetched with the two prints. Exit 0
with a changed result → `resolve -af` (accepted as an edited merge, "edit from", like p4's
`ae`), then the result is written over the file (through the buffer when loaded), made
writable first: p4 leaves an integrated file read-only. Not `-ay` after writing: that
records "ignored", and submit then refuses an integrated file ("tampered with after
resolve"). A
failing tool's error line (`tools.error_line`: the first output line with an error word, else
the last, skipping the shell's "Aborted (core dumped)"; stderr for a GUI tool, the terminal
screen for a terminal one) is added to the reason.
Everything else goes to quickfix, where `R` retries. The loop checks the job's
`cancel_requested` before each file (`:P4 cancel`); an open tool isn't killed, and the files after
it go to quickfix as "resolve cancelled". A failed `resolve -n -o` is reported as an error, never
read as "no conflicts" (which counted every attempted file as merged). It runs as a quiet job
(`jobs.start(ws, title, { quiet = true })`: listed in `:P4 jobs`, stoppable, but without the
start and result notices; `resolve -am` has no call timeout: it fetches revisions and merges
locally). Instead a centred `toast.busy` pop-up shows while p4 works (closed before the merge
tool runs) and `report` shows the outcome in a centred `float.menu` that waits for a key
(the files merged automatically / with the tool / left, with reasons, six per section sorted
then "… and N more"; `c` opens quickfix; plain
`vim.notify` with `toast.backend = 'notify'`). No merge logic in the plugin.

#### `integrate.lua`
Cherry-pick: the source is the changelist's common directory; the target is a path or
`-b branch` (remembered per session; `default_target` offers the client's stream where its files
are: one `where` of the source's directory in the client, its depot path less the client-relative
tail, `mapped_root`. A virtual stream, any number of levels deep, maps its parent's files: its
name isn't in the client view, "File(s) not in client view". Nothing mapped: the stream's name).
For a path,
`source_root(src, tgt)` cuts the source to the target's depth so relative paths line up
(`//s1/app/src` into `//s2/...` integrates `//s1/...@=CL` → `//s2/...`; `@=CL` keeps it to the
changelist's files), with `-F`: in a stream client p4 otherwise refuses any path integrate
between streams ("Must use a stream view to merge into //s2"); outside streams it's ignored.
The changelist comes from `checkout_prompt.pick_change` with
`copy_desc`, which adds "+ new changelist with CL N's description…" (the editor pre-filled,
`change_editor.new(ws, { desc })`, in normal mode); `pick_change` reports `created`, and a
changelist created for an integrate that doesn't happen is deleted (`change -d`). Target files
behind head (`_stale`: one `fstat -x -` of the preview's targets, haveRev < headRev) are named
in the confirmation (`_ask`): p4 syncs one that isn't opened as part of the integrate
(`otherAction sync`), so only Integrate/Cancel; one opened at an older revision adds "sync the
stale files / the whole workspace first". `sync_first` runs `ops._run_sync` without its
question, with an `after` hook in place of the result pop-up (`after_sync(…, quiet)` returns
the unresolved files and problems), resolves the integrate's own files (`resolve.run`), stops
if one is left or p4 couldn't update one, else `go` starts over from the preview. Preview
(`integrate -n`; an error there reports "integrate failed") to quickfix, confirm, integrate
under a busy pop-up ("Merging CL N…"), then resolve. When the resolve leaves nothing (and
wasn't cancelled or failed: `resolve.run`'s third callback argument), `qf.done` marks the preview
list " · integrated" and closes its window; a file left unresolved brings resolve's own list
instead. Without a changelist, pick one
from a source path's history.

#### `jobs.lua`, `ui/progress.lua`
Long-running operations register as jobs: `:P4 jobs` (a live float that updates twice a second
with the file count, last file and elapsed time; `x` stops a job) and `:P4 cancel`.
The float closes once it loses focus however that happens: `WinLeave`/`BufLeave` on its buffer,
and, for a move that fires neither (`noautocmd`, another plugin), each render's check that it is
still the current window and still shows its buffer.
`start(ws, title)` returns run options (`timeout = 0`, `on_spawn`, `on_record`) to pass to
`ws:run`. `on_record` counts files: a record naming one (`clientFile` or `depotFile`) unless
it names the same file as the last counted one (`resolve -am` streams three records per file;
messages name none). `start`'s `total` (from `jobs.run`'s `opts.total`: `file_cmd` without a
`<dir>/...` path, `reopen`, resolve of chosen files) shows `done/total files`. For a sync it reads `totalFileCount` and
`totalFileSize` from the first record and adds up each file record's `fileSize` (messages have no
`action`, so they don't count as files); `percent(job)` is then files done out of the total,
which goes to `progress.update` as the progress message's `percent`. Jobs without totals keep
the plain count. With pop-ups (the default) a job reports a pop-up when it starts and one with its
result, and nothing in between; with `toast.backend = 'notify'` it also shows Neovim 0.12's
progress messages (with `source`) while running. `start(ws, title, { quiet = true })` (resolve)
has no progress item at all (`job.prog = false`): the caller shows its own pop-ups, and the
twice-a-second tick and `finish` skip it. A test keeps a quiet job alive across ticks: the
resolve tests finish before the first tick, which once let a crash there through.

`jobs.run(ws, title, args, opts, cb)` runs a command that changes files as a quiet job. These
never use the call timeout: killing one leaves the work half done, so the user stops it instead.
It shows the pop-up (`busy`, after `delay` ms for commands that are usually quick, or the
caller's `task`) and handles every way of stopping the command in one place: a warning built from
`verb` and `effect`, then `res.stopped` for the caller, which reports nothing more but still
refreshes, because part of the work may be done.

`toast.busy(msg, { cancel = fn })` adds the `Ctrl+c to cancel` line, and `task.resume(fn)` adds it
to a pop-up that's already open. While such a pop-up is visible, `<C-c>` is a global normal-mode
mapping that stops the newest one (a pop-up that outlives the command doesn't offer it: deleting
a changelist's shelf is stopped with `:P4 cancel`); `user_cancel_map` saves the user's global mapping and
`mapset` restores it when the last pop-up closes. Being global, it loses to the buffer-local
`<C-c>` of prompts and pickers. Insert mode is left alone on purpose: `<C-c>` is a common way to
leave it, and auto-checkout shows its pop-up while you type.

#### `tools.lua`, `lookup.lua`
`tools` reads settings like `P4MERGE` the way p4 does (`p4 set -q`) and launches the user's
tools with their environment (terminal tab or detached GUI). `run` passes `on_exit(code, err)`
the tool's error line on failure, and logs a GUI tool's whole stderr. Its exit code goes
through `exit_code(res)`: death by a signal counts as 128 + signal, as a shell reports it —
`vim.system` gives code 0 and signal 6 for a tool that aborts when `sh -c` execs it (bash does
for a single command), which had looked like a clean exit. `no_display()` says why a GUI tool can't open a window
(Linux/BSD without `$DISPLAY` or `$WAYLAND_DISPLAY`, e.g. a tmux server started outside the
desktop session): `run` then calls back with code -1 instead of launching, and the external
diff reports it. The external diff (`diff/view.lua`) counts a GUI tool's exit 1 as "files
differ" unless stderr has an error line (`error_line(text, true)`): Tk tools such as tkdiff
also exit 1 when they can't open a window. `lookup` (`g/`) routes a number to describe, a path to history, a bare word to a
user's changelists (`views/changes.lua` with `{ user, anywhere = true }`: every depot, not the
client's view). `lookup.action(ws)` is the one registry action for it (`g/`, P4V `<C-g>`)
that every view's key list includes (`base.nav` for describe and history; client, changes,
annotate, time-lapse directly); `lookup.map(buf, ws, map?)` maps the same keys (user overrides
and `keys.p4v` applied) in windows outside the registry: diff sides (scoped to the diff tab
through `view.lookup_keys`), the diff tab's panel, the `K` pop-up, revision buffers (mapped in
`uri.read`, however the buffer was opened) and perforated quickfix lists.

### UI toolkit

#### `ui/tree.lua`
The tree renderer. `set(roots)` replaces content; `render()` walks visible nodes (fold state is
tree state by node id, not Vim folds), builds all lines and one `set_lines`, keeps the cursor
on the same node, and records per-row highlight ranges that a **decoration provider** turns
into ephemeral extmarks for visible rows only. Prefixes (`M.INDENT`, 4 columns per level, + `▶`/`▼` + mark; a leaf
has no placeholder, so its text starts where a sibling folder's triangle does) are built
once per distinct combination. `on_open` supports lazy children (inline diffs, reconcile).
Also: `node_at`, `row_of`, `open`/`close`/`toggle`, `collapse_at_cursor`, `jump_section`
(skipping spacer rows), marks for multi-item actions.

#### `ui/keys.lua`
The action registry ([§17.5](#175-views-tree--registry)). `keys_of(action)` applies user
overrides (`keys = { <id> = {...} | false }`, `keys.p4v = false`). `old` lists an action's
earlier keys after a rename: `mapped_keys(action)` adds them to the keymaps, but `keys_of`
(the help, footer and menu) leaves them out, and overriding the action's keys drops them. `applies(action, node)`
checks `kinds` and `when`. `attach(buf, actions, view)` creates one raw keymap per key (raw
`nvim_buf_set_keymap` is faster than `vim.keymap.set`); keys shared by several actions
dispatch to the first that applies to the node under the cursor (so `r` reverts a file but
rescans on the reconcile section). A doubled key (`dd`) gets no mapping of its own, which would
make every `d` wait 'timeoutlen': the `d` mapping reads the second key with `getcharstr()`, and
only on a node where no single-key `d` action applies (a changelist), so a diff on a file
still starts at once. `dispatch(a, view, selected, lhs)` runs nothing while
a question is on its way (`prompt.held()`), and wraps `run` in `prompt.begin(lhs)` (see
`ui/prompt.lua`). `nomenu = 'layout'` keeps an action out of the generic menus but lets a
menu layout list it (`Q`/`gQ` on changelists, `m` in the file menus). A mouse key (`<RightMouse>` → menu) first moves the cursor to the
clicked line (`cursor_to_mouse`), since the mapping replaces Vim's own cursor move; a click
outside the view does nothing. `menu` (the `.` menu), `help` (`?`; with a view's sections,
`help(actions, title, sections)`: `help_rows` groups the actions under section titles, in
the order given, merges rows with the same keys within a section — `gs` on a file, a
changelist, a section — worded by the first entry or its `{ id, text }`, and lists unplaced
actions under "Other"; the client view's are `M.HELP_SECTIONS`, also used by `make doc`;
an action's alternative keys are joined by `M.KEY_SEP`, ` · `, each key in `PerforatedKey` and
the `·` in `PerforatedDim`),
`footer` (chunks for the key footer, keys in `PerforatedBarBold`, descriptions in
`PerforatedBarText`; an action's
`footer_when(item, node)` narrows where it's shown without changing where the key works —
the client view's `Q` only on changelists and files that aren't shelved, `gS` and `W` only
off them — and `footer_desc` is a shorter label, or a function for one that changes, like
`W`'s "all my clients" / "this client"). Keys of actions that take several items (`multi`) are also mapped in visual mode:
`selection(view)` turns the selected rows into nodes and `dispatch(a, view, selected)` runs
the action on those that apply (instead of the marks), dropping a node whose ancestor is also
in the list, so a changelist selected with its files counts once. `menu_items` builds the `.` menu: valid actions in definition order, unless the view
has a `menu_layout` for the node's kind (the client view's `M.MENU_LAYOUT.change` and
`.opened_file`). A layout
lists action ids, `'-'` separators and `{ id, label }` renames; it's authoritative (actions it
leaves out keep their keys but aren't offered), invalid entries are skipped and separators
never lead, trail or double up. Each item's `hint` is the action's Ctrl keys in words
(`ctrl_label`: `<C-S-t>` → `Ctrl+Shift+T`), which `float.menu` shows in an aligned right-hand
column.

#### `ui/footer.lua`
A one-line, non-focusable float anchored to the bottom of a view window, in `PerforatedFooter`
(→ `PerforatedBar`: black on gdu's blue `#2479d0`, cterm 16 on 32, fixed in `hl.setup`
(`default`, so themes and users can override); `PerforatedBarBold`
for keys and headings, `PerforatedBarText` white for values and descriptions), updated on cursor
moves (per-window statuslines are hidden with `laststatus=3`, so a float is used instead).
Only for normal windows: it sits at zindex 40, under any float (default 50), so a view shown
in a float puts the same keys in the float's border footer instead (`base.finish`, and the
client view's `attach_footer`, since one client view can move between float, tab and split).
`:only` (and `<C-w>o`) closes floats too: the footer keeps its last content, and a `WinClosed`
for its float that it didn't close itself (`close` forgets the float first) puts it back on the
next turn while the view window stays; a wiped buffer is made again in `place`. `alive()` is
the view window only (and not detached). When the footer's own window closes while the client
view still shows in another (`:split`, then `:only` in the new one), the client view's
`WinClosed` handler moves the footer there.

#### `ui/stack.lua`
Pop-ups over pop-ups. `register(win, { modal, group })` after a float sets its
`'winhighlight'`; `update()` (on `WinEnter`, a registered window closing, and each
(un)registration) gives every registered window one state: **active** (the newest open modal
float, i.e. an action menu, which reads keys without taking focus; else the current window's
pop-up) swaps its border for `PerforatedFloatBorderActive`, or the group in
`register(win, { border })` (the input prompt: `PerforatedInputBorder` → `DiagnosticWarn`,
prominent); **dim** (another pop-up is
active) gets the dim namespace; **plain** (no pop-up in use) restores its own
`'winhighlight'`. Active and plain only set `'winhighlight'` on a window never dimmed; one
that has been gets a namespace made of the `'winhighlight'` string instead (`ns_of`, its
`From:To` pairs as links, one per distinct string), since 0.11 never honours
`'winhighlight'` again once a window had a namespace. `group` makes several windows one pop-up (the picker's filter, list and
preview). The dim namespace sets *every* group defined at build time to
the text colour blended 55 % towards the float background, without a background (selection
and cursor line vanish), plus the float's own background and a fainter border: a window
namespace replaces `'winhighlight'`, so it must carry those too. Built on first use and after
`:colorscheme` (~1.5 ms for ~1300 groups). Toasts and the hunk preview don't register.

#### `ui/scrollsync.lua`

`watch(win)` marks a scroll-bound window (`diff.view.diffthis` marks every diff side: diff
tab, `:P4 diff`, time-lapse; annotate marks its two windows). Neovim syncs `'scrollbind'`
windows only when the *current* window scrolls (`do_check_scrollbind` at the end of a
Normal-mode command), but the mouse wheel scrolls the window under the pointer. One global
`WinScrolled` handler: a marked, bound window in the current tab that isn't current and moved
→ `noautocmd` into it, `CTRL-Y CTRL-E` (the second scroll triggers Neovim's diff-aware sync of
the others; the first only records the window), back with `noautocmd`, and a no-op `<Esc>`
there so Neovim compares the next scroll against that window. `own` holds every bound
window's `topline:topfill` after our sync: WinScrolled reports changes since the last event,
so our sync and the user's next wheel scroll can arrive together, and only a window that
moved since counts. Pitfalls found on the way (each verified in a real terminal): `:syncbind`
uses equal line numbers, not the diff's, and sets `did_syncbind`, which skips the *next* sync
(the user's next scroll); scrolling the current window by the event's `topline` delta drifts
through filler lines (they change `topfill`, not `topline`); `line('w0')` scrolls a window to
its cursor. Headless tests can't show the scroll-back of a current window with its cursor out
of view (no UI redraw), so `tests/test_scrollsync.lua` covers the wiring and the real-terminal
check covers the rest.

#### `ui/float.lua`
`menu(opts)` — a single-key modal menu that waits with `getcharstr()` (events keep
processing). A `<LeftMouse>` chooses the item under it (hit-tested against the menu's screen
rectangle, since `getmousepos()` ignores non-focusable floats); a click elsewhere cancels,
and a `<RightMouse>` there is fed back (`feedkeys`) so the view's mapping opens the menu of
the line it hit. A highlighted item (`PerforatedMenuSel`, one extmark moved in place) follows
`j`/`k`/`<Up>`/`<Down>`/`<C-n>`/`<C-p>` (unless an item claims the key) and the mouse
pointer; `<CR>` chooses it, and it starts on the item `<CR>` already chose (a default).
Hover: `mousemoveevent` is switched on while the menu is open (restored after) so the terminal
reports pointer movement, but `getcharstr()` swallows those reports instead of returning
`<MouseMove>` (verified in a real terminal); they do update `getmousepos()`, so a 40 ms timer
that lives only while the menu is open follows the pointer and redraws only when the item
under it changes. `M.selected` exposes the highlight for tests, which move the pointer by
stubbing `getmousepos()` (headless Neovim has none).
An item `{ separator = true }` draws a full-width rule; an item's `hint` goes in a
right-hand column, aligned across items. Supports multi-key choices (`gS`: a prefix waits for the rest), hidden `aliases`
per item, and a *grace period* during which keys are captured for replay (for the check-out
prompt, which can pop up mid-typing).

#### `ui/prompt.lua`
Questions, following `toast.backend` like messages do. `confirm(msg, choices, default)` has
`vim.fn.confirm`'s signature and result: a centred `float.menu` (the `&` letter in either
case, `<CR>` = default, `<Esc>` = 0), or `vim.fn.confirm` itself with the notify backend.
`input(opts, on_confirm)` has `vim.ui.input`'s: a centred one-line float (`<CR>` accepts, `''`
is an empty answer, `<Esc>`/`<C-c>`/leaving cancels with nil, `<Tab>` completes when
`opts.completion` is set), or `vim.ui.input` with the notify backend. Never call
`vim.fn.confirm` / `vim.ui.input` directly, and always call these through the module at call
time: tests replace them (`require('perforated.ui.prompt').confirm = function() return 1 end`).

**Keys typed ahead of a question.** An action that asks p4 before its question leaves the
view live meanwhile, so a key typed for the question would run another action (`s`, then `r`
for "Replace", reverted the file under the cursor). Three guards:
- `hold(what)` → `release`: a question is on its way. Until it is released (or after
  `HOLD_MAX_MS`), `keys.dispatch` runs no action and says why (`held()` gives `what`). Release
  it first thing in p4's callback, before asking (every path: also when it gives up).
  `ops.shelve`, `shelve_default`, `delete_change` and `submit` hold. A long job before a
  question (unshelve's "overwrite writable files?", integrate's preview) doesn't: the view
  would be unusable for its length; the other two guards cover those.
- `confirm` passes `toast.confirm_grace` (300 ms) to `float.menu` as `grace`; the menu returns
  the keys pressed then for replay and `confirm` drops them. On the notify backend it drops
  the typeahead before `vim.fn.confirm` instead. (`H.child` sets the grace to 0: tests answer
  at once.) `ops.submit`'s own menu passes it too.
- `begin(lhs)` (from `keys.dispatch`, with the key that started the action) → `finish`:
  while the action runs, and while a hold it started is on, `M.opener` names its key's
  letters, and `confirm` gives a choice with one of them (Cancel aside) another letter: `y`
  if free, else a free letter of its label, else a digit (`Revert (&y)` for `vim.fn.confirm`).
  So `r` twice doesn't revert, and `dd` then `d` doesn't delete.

A question asked from a p4 callback (a scheduled callback) blocks the event loop's other
callbacks, and RPC requests too: a test can't inspect it while it's open, so tests stub
`confirm` for those (the menu asked from a keymap can be inspected).

#### `ui/bufname.lua`
`set(buf, name)` names a scratch buffer `perforated://<name>`, adding ` (2)`, ` (3)`, … when
another buffer has that name (Neovim refuses a name in use, which would leave the buffer
unnamed). Every buffer the cursor can enter gets one, so `:ls`, a statusline or a buffer
picker shows what it is: `description/<CL>` (or `new`), `change/<CL>` (the full spec),
`changelist/<CL>` (`K`), `files/<title>` (the diff tab's panel), `help/<title>`, `jobs`,
`timings`, `input`, `picker/<title>` (its list and preview `…/list`, `…/preview`) and
`hunk/<file>`; the views name theirs through `views/base.lua`. Pop-ups the cursor never
enters (toasts, the footer, menus) stay unnamed. None of these start with `perforated:////`,
so the revision `BufReadCmd` leaves them alone.

#### `ui/qf.lua`
The quickfix sink: `set(spec)` makes one `setqflist` call with a title and a
`context = { perforated = true, kind }`; entries carry `user_data`; a `quickfixtextfunc`
aligns columns; perforated lists get buffer-local keys in the qf window (`d` diff,
`r` revert (old `x`), `gm` move, `R` resolve, `<F5>` (or the old `gr`) re-run the producer) plus syntax for the changed-file markers.
Entries of kind `unresolved` end with a dimmed `RESOLVE_HINT` ("· R resolves", added by the
text function, not stored). `prune_resolved()` runs 300 ms after the last `User
PerforatedChanged`: for every list of kind `unresolved` / `sync_attention` in the quickfix
history it checks the entries' files the events named (all of them after an event naming
none, none after `no_files` ones) and drops those no longer unresolved, matching entries by
buffer. Unresolved files are opened files, so the check reads `poll.settled` (the follow-up's
answer to the change); only for a workspace the poll doesn't follow, or an event naming no
workspace, it fstats them (one call per workspace); when the current list is left with no entries its
window is closed (`cclose`), so an empty window doesn't keep the focus and the space.
`done(id, suffix)`: a list whose job is over (an integrate's preview once all its files are
resolved) gets the suffix on its title, stays in the history (`:colder`), and its window closes
if it is still the current list.

#### `ui/toast.lua`
Pop-up notifications, non-focusable, centred horizontally, placed by kind (`place`):
`center` for things the user waits on (busy), `action` (the default) near the top for the
result of what they just did, stacking down, and `background` above the statusline for
polling news and finished jobs, stacking up; `_restack` lays out each group. The dismissal
countdown starts at
the user's first keypress (so a toast can't vanish unseen), toasts raised while unfocused wait
for `FocusGained`; visible ones move to a tab the user switches to (`_follow`, on TabEnter: a float belongs to its tab); history for `:P4 messages`. `notify(msg, level, { place })` is how every module
tells the user something (never `vim.notify` directly): a toast titled by level (errors get
`PerforatedToastErrorBorder`, info `PerforatedToastInfoBorder`), long lines wrapped, or
`vim.notify` when `toast.backend = 'notify'`. Safe from fast (luv) callbacks. `show(title,
lines, level, { detail, place })` is the lower-level call (stale-file toasts: a dimmed details line).
`busy(msg)` is a "working on it" pop-up with no countdown and no history entry; it returns the
function that closes it (the diff tab's "Opening diff view…"). `task(msg)` is a busy pop-up for
an action that also asks questions: `pause()` hides it for a confirmation or picker, `resume()`
shows it again, `done()` closes it (with `backend = 'notify'` the message is sent once).

#### `ui/icons.lua`
File icons from mini.icons or nvim-web-devicons (detected via runtime files, without loading
them) and status glyphs in Nerd Font or ASCII style (overridable via `icons.glyphs`).

### Pickers

#### `picker/init.lua`, `picker/sources.lua`, `picker/list.lua`
`pick({ title, items, format, preview, preview_buf, multi, on_choice })` over telescope, fzf-lua,
snacks.picker, mini.pick, the plugin's own list or `vim.ui.select` (auto-detected, or
`picker = '…'`). `backend()` picks the first installed picker plugin, else `fallback()`: the
own list, or `vim.ui.select` with `toast.backend = 'notify'`; a backend that errors (e.g. a
picker plugin that fails to load: LuaJIT then leaves a marker in `package.loaded`, so it
still looks installed) falls back the same way. `once()`
guarantees `on_choice` runs exactly once, even with backends that report cancel and choice
in odd orders. `picker_mode` (default `'normal'`) opens telescope (`initial_mode`) and snacks
(`focus = 'list'`) with the list focused. `preview` returns lines; `preview_buf(item, buf)`
fills the backend's preview buffer itself and may do it later (telescope, snacks, mini.pick
and the own list call it; snacks after `ctx.preview:reset()`, which may swap the window's
buffer, so the buffer is read after it). The changelist pickers use
`change_info.previewer(ws)`. Sources for `:P4 pick {pending|opened|submitted|users}`, and `revision(ws, rec, title, on_rev)`:
one file's history (`filelog`, have revision marked), used by `ops.pick_revision` (the client view's
"Sync to revision…", `:P4 sync %#`) and "Diff against revision…". Without `this` it leaves out
the revisions of the file this one was renamed from (filelog lists those too, and their `#N`
are another file's).

`ops.sync_to_revision(ws, path, rev)` syncs one file to a revision. It asks `fstat` first: on a
file opened at a later revision, `p4 sync file#N` answers "is opened at a later revision - not
changed" but sets the have revision to N all the same (`workRev` stays), so signs and diffs
would show everyone's changes since as the user's. There it offers revert + sync instead.

`list.lua` is the plugin's own picker: a filter line (a `prompt` buffer), the list and an
optional preview, as focusable floats, so Neovim's own motions and mouse clicks work in the
list. Filtering is fuzzy and built to stay within a frame:
- `matchfuzzy` on plain strings, without positions — asking for positions (`matchfuzzypos`)
  converts one list per match to Lua, which cost as much as the match itself; matching
  tables by key is about twice as slow as strings. Results map back to items through a
  text → index table built once (duplicates handled separately).
- Each extra character only narrows: the query searches the longest earlier query's matches
  (a cache per query typed), so only the first keystroke searches everything.
- Matched characters are highlighted by a decoration provider for the rows being drawn,
  computing their positions then (one string each).
- `TextChangedI` + a 15 ms debounce filter once per burst; `<CR>` reads the filter line
  itself, since typed-ahead keys run before `TextChangedI` fires.
- It calls `hl.setup()`: `:P4 pick` can open outside any workspace.
- The selected row is an extmark (`line_hl_group = PerforatedMenuSel`, under the match
  highlights) moved with the cursor, not `'cursorline'`: configs often turn `'cursorline'` off
  in windows that aren't current, which hid the selection while typing a filter.
- Opened from insert mode (the check-out prompt fires on the first keystroke), it
  `stopinsert`s unless `picker_mode = 'insert'`; otherwise `j`/`k` would type into the list.

Verified in a real terminal (filtering, wrap-around, double-click, clicking outside); tests
drive it headless with keys.

### Views

#### `views/base.lua`
Shared scaffolding: `tab(name)` / `float(name, title)` create the window and scratch buffer;
`nav(view, title, { run = { kind = action_id } })` returns the standard navigation actions
(fold, `<CR>`, refresh, close, help, menu); `enter(view, run)` is the `<CR>` action alone (the
client and changes views, which build their own lists, add it): a row with children folds or
unfolds, a row whose kind is in `run` runs that action (`… more` → `more`, describe's
`diff_line` → `open_line`, which has no key of its own), any other row opens the action menu;
`finish(view)` attaches keys, the footer (or a float's own footer line) and sets the filetype
after the first paint; `esc_closes(buf, win, close)` maps `<Esc>` to close while the view is in
a float and removes it otherwise (the client view calls it each time it is shown, since one
view moves between float, tab and split); `date`, `first_line`; `base_line(hunks, lnum)` maps a buffer line to
its base line through hunks (used by annotate and blame), and `base_map(hunks, n)` maps every
line in one pass (annotate's render). `code_win(win)` gives a window that shows code (time-lapse,
diff sides, files opened from views) the user's global `number` / `relativenumber`: new tabs
copy the options of the plugin view they were opened from.

#### `views/client.lua` (the biggest module)
The client view ([§18.7](#187-you-open-the-client-view-p4)). `o` opens a file in
`view.origin_win` through `base.file_win`, which skips floats, plugin views and diff sides (a
file `:edit`ed into a diff side shows as a diff, and Neovim restores diff mode when a file that
window showed in the diff comes back); `:P4` from a diff tab doesn't make its window the
origin. `file_node` renders a file row
(action, icon, path, `#have/#head`, stale/unresolved badges, the `●`/dimmed changed marker,
and in "Needs attention" the changelist). The top bar (client, stream, user, server,
connection) is the window's winbar, so it doesn't scroll: `update_bar(view, loading)` builds
one plain string (`%#Group#` items only, no `%{}`, so drawing it runs no Lua; `%` in names
doubled; `%<` before the server address, cut first; `%=` fills the rest blue) and sets it on
every window showing the view, as `vim.wo[win][0]` (local to the view's buffer in that window:
another buffer there gets the window's global value back), and only when it changed. `build`
and the first paint call it; `BufWinEnter` puts it on a window the view comes into.
`build(view, data)` assembles the sections: Sync CL, Pending (per changelist, with shelves; a changelist starts open unless it has more
files than `client_view.expand_limit` (0 = no limit), and `view.cl_files` — each changelist's
files at the last build — re-opens one (and the Pending section) when a file appears in it that
wasn't there before, overriding a collapse in `tree.folds`), Needs attention, Workspace reconcile (lazy,
scoped by `client_view.reconcile.paths` or `p`, runs as a job), Recent submitted (the latest
`client_view.submitted_limit`, then a `submitted_all` row: `<CR>` there or `gn` in the section
opens `views/changes.lua` with `{ user, anywhere = true }`), with blank spacer rows between
sections. `refresh(view, what)` runs the queries in parallel and redraws as each
answers (coalescing refreshes: one in flight, the rest merged into one more); `what` limits
it to what an event named ([§18.7](#187-you-open-the-client-view-p4)). `switch_client(view)` (`gW`) picks
another of the user's clients, checks it with `p4 -c <client> opened -m 1` (p4's message on
failure) and shows it in the same window through `workspace.for_client`. `actions(view)` defines every key of the view, and `M.MENU_LAYOUT` the order and grouping
of the `.` menu on changelists and opened files. A `BufWritePost`
hook updates one file's changed marker; a `PerforatedChanged` hook refreshes the visible view.
`d` on a file never opened in this session (`diff_file`) gives the new buffer the view's own
record of it (the same fstat fields) through `buffer.apply`, so the diff opens without waiting
for the buffer's own fstat. Only a buffer that can't attach yet (a workspace known only from the
environment, waiting for `p4 info`) is waited for, on a 20 ms timer for up to `DIFF_WAIT_MS`
(3 s); a newer `d` replaces a waiting one.

#### `views/describe.lua`
`:P4 describe N`: header, description, files and shelved files (after `describe -s`, a pending
changelist's shelf and, for this client's, `fstat_change` — workspace paths and bases — are
asked at once; markers from the cache, `modified.markers`); `<Tab>` expands a file's
unified diff inline (two prints, computed only when expanded; files above 20k lines say "use
`d`"). Pending changelists of this client diff against the workspace file; shelved files
against their base (`w` workspace, `gH` head). Actions include submit, delete, integrate,
sync-to-CL, copy the Swarm URL, quickfix of the files.
`S` unshelves (`ops.unshelve`): the shelved file(s) under the cursor or marked, or the whole
shelf from the header / Shelved section, for any user's or client's shelf; the `K` pop-up
(`change_info.lua`) has `S` for the whole shelf.

#### `views/history.lua`
`:P4 filelog`: a float listing revisions (with a "branched from" section), paged (`gn` or
reaching the end), `<CR>` opens the action menu (`base.enter`); `rev_actions(ctx)` is shared with the picker
and quickfix presenters (`history.presenter`), including `gD` "Diff against revision…" (the
other revision from `picker.sources.revision`, which marks the row's own one "(this one)"). The
float also has marks (`m`/`u`) with `D` diffing the two marked, and a visual-mode `D` diffing
the first and last selected rows; `diff_two` puts the older (lower changelist) on the left. A
directory's history is its changelists.

#### `views/annotate.lua`
`:P4 annotate`: a scroll- and cursor-bound split left of the file with the changelist, user
and date on every line, coloured by age (`PerforatedAge1..10`, a gradient derived from
`Comment` → `DiagnosticWarn` or `annotate.gradient`). Local edits show "Not submitted"
(mapped through the buffer's hunks). `~` re-annotates the revision before the line's change
(following a branch back to its source), `<BS>` returns; `d` diffs that change; `Q` lists the
lines from that changelist. Highlights come from a decoration provider. The file actions
(`gh`, `t`) take the file and revision from `file_of(view)`: the annotate's answer, or the
spec asked for while that is still on its way (`view.ann` is nil until then); the line
actions need the drawn lines, so they wait for it.

#### `views/timelapse.lua` and `views/slider.lua`
The time-lapse view: a read-only buffer with the file's filetype, stepping with incremental
buffer edits; decorations for added lines (`line_hl_group`), deleted lines (`virt_lines`), an
optional age gutter; modes *single*, *incremental diff* (a left window with revision ◆,
diffed against ●) and *range* (everything changed since ◆). The **details panel** ("Slider
Revision:") sits on the right (`timelapse.info_position = 'right'`, stacked fields) or at the
bottom (two columns, a rule line as separator). The **slider** (`slider.lua`) is a three-line
window above: its own title winbar (so a global winbar can't steal a line), the track with a
tick per revision and the handles, and labels (changelists or revisions) placed by
bisection so they never crowd. Windows are created with `nvim_open_win({ split = … })`. While the
older history is still loading (`tl.from > tl.first`), the track left of `#from` is dashed
(`┄`, ticks `┊`) and the title says so; `go` / `go_a` refuse revisions before `from` with a message, and
`on_more` redraws the decorations once the rest is stitched on. `open_buf` passes the buffer's
head (fstat) so the first annotate starts with `filelog`; the BufWipeout handler, set up
before loading, cancels the loader and keeps the time-lapse.

#### `views/changes.lua`, `views/change_info.lua`, `views/change_editor.lua`
`:P4 changes` (submitted changelists, paged; a changelist row expands, on first `l`, into its
files with one `describe -s` (`submitted_file` rows: `d` diffs `#rev-1` ↔ `#rev` through
`describe._sides`); an expanded row reloads its files after a refresh. `expandable(view, node)`,
`diff_file(ws, f)`, `file_actions(ws)` (open, diff, diff against revision…) and
`MENU_LAYOUT` (`submitted`, `submitted_file`; entries an action list lacks are skipped, so
the client view's extra groups vanish in `:P4 changes`) are shared with the client view's
"Recent submitted"); the `K` popup (full description, files,
shelved files; `fetch` gets them, `render` builds lines + highlights, `show` opens the float,
and `previewer(ws)` puts the same content in a picker's preview buffer: a placeholder, then
the content once fetched, cached per changelist for that picker, and written only while the
buffer still previews that changelist; `i` (or the older `C`) turns the same float into the description editor, `A` does too with
the cursor at the end, and a save or cancel comes back to the popup); the description editor (a float with only the description; `:w`/`<C-s>` save; `at_end`
puts the cursor after the last non-blank line's end, in insert mode, for `A`, whose action
each view derives from its `i` one with `at_end_action(a)` (`nomenu`, no footer, listed in
`?`; it sets `M._at_end` for the `edit` call the action makes);
only the Description field of the spec is replaced, so the file list can't be edited by
accident; submitted changelists use `change -u`, with an opt-in `-f` retry). `open_float`'s
`on_save(desc, saved)` starts the save and the caller calls `saved(ok)` when p4 answers: the
float may be gone by then (bufhidden=wipe wipes its buffer), so the result touches the buffer
only if it's still valid, and checks the window shows it rather than trusting its own `closed`
flag (a window closed from outside never sets it). A failed save whose float was closed without
discarding reopens the float with the text (`saved` returns true). One save at a time; the
footer says `saving…` meanwhile.

### Other

#### `lists.lua`
Quickfix producers: `opened_items` (grouped by changelist, with changed markers),
`status_items` (stale/unresolved), `buffer_hunk_items` and `all_hunk_items` (hunks across every
opened file: one fstat, one batched print for uncached bases, in-process diffs).

#### `lsp.lua` (experimental)
An in-process language server (`vim.lsp.start{ cmd = function(dispatchers) ... end }`) that
answers `textDocument/codeAction` with Perforce actions for the file and line; commands run
client-side via `vim.lsp.commands`. Loaded only when `lsp.enabled` is set.

#### `timings.lua`, `hl.lua`
`:P4 debug timings` report; highlight links (`LINKS`, re-applied on `ColorScheme`;
`PerforatedUnchanged` is derived halfway between `Normal` and `Comment`; `PerforatedCount`,
a changelist's non-zero opened-file count, links to `PerforatedModified`; `COLORS` holds the
few fixed colours, e.g. `PerforatedUnresolved` orange `#ff8700`, also `default`).

#### `lua/lualine/components/perforated.lua`
A lualine component showing `require('perforated').statusline()`.

## 20. Data model

**Workspace** (`core/workspace.lua`)

| Field | Meaning |
|---|---|
| `key`, `anchor`, `mode` | identity; `mode` is `'config'`, `'env'` or `'connection'` |
| `info`, `settings` | `p4 info` record; `p4 set -q` values |
| `root`, `icase` | client root; server is case-insensitive |
| `conn` | the connection state machine |
| `buffers` | set of attached buffers |
| `fstat` | fstat records by key (only shown or opened files) |
| `clmemo` | changelist → `{ user, client, time, desc }` |
| `opened`, `opened_count`, `stale_count`, `unresolved_count` | from the last poll refresh |
| `sticky_cl`, `sticky_desc` | last chosen changelist (session) |
| `idle`, `swarm_url`, `reconcile_scope`, `integrate_target` | misc session state |

**BufState** (`buffer.lua`): `buf`, `ws`, `path`, `key`, `status`, `rec` (fstat record),
`base` / `base_text` / `base_spec`, `loading` (the base is being printed), `ready_cbs`
(`when_ready` callers), `hunks`, `gen`, `timer`, `status_sig`.

**fstat record** (p4's own fields): `depotFile`, `clientFile`, `haveRev`, `headRev`,
`headChange`, `headType`, `headAction`, `type`, `action` (set when opened), `change`,
`unresolved`, `otherOpen`, `movedFile`, `movedRev`, locks.

**Hunk** (`diff/engine.lua`): `{ type = 'add'|'change'|'delete', a_start, a_count, b_start,
b_count }`, 1-based; for deletions `b_start` is the line *after which* lines were removed.

**Tree node** (`ui/tree.lua`): `{ id, kind, text = { {str, hl}, … }, item, children?, open?,
on_open? }`; `depth` and `parent` are set when rendered. `kind` is what actions match
(`opened_file`, `change`, `shelf`, `shelved_file`, `submitted`, `have_cl`, `section`,
`reconcile_file`, `describe_file`, `diff_line`, `rev`, `spacer`, …).

**Action** (`ui/keys.lua`): `{ id, desc, keys, p4v?, kinds?, when?, run, multi?, footer?,
footer_when?, footer_desc?, nomenu?, old? }`. A tree node may carry `line_hl`, a highlight for the
whole row to the window's edge (the client view's header bar: `hl_eol` from the decoration
provider).

**Sides**: `perforated.DiffSide` = `{ buf } | { spec } | { empty }` for diff windows;
`perforated.RevSide` = `{ spec } | { path } | { empty }` for comparisons and content.

**Annotation** (`history.lua`): `{ depotFile, rev, change, count, cls = {line → CL},
meta = {CL → {user, time, desc, client}} }`.

**Timelapse** (`timelapse.lua`): `{ depotFile, revs = {n → rev record}, first, last, head,
from, text = {…}, lo = {…}, hi = {…}, bytes, sig, key, cache }` (`from`: the oldest revision
loaded so far; `first` once the whole history is in).

## 21. Conventions

**Style.** stylua formats everything (`make fmt`; config in `.stylua.toml`), selene lints
(`make lint`). Line length ~100. Module pattern: `local M = {}` … `return M`. Local helper
functions above their use. Type annotations (`---@param`, `---@return`, `---@class`) on public
functions.

**Comments** explain *why*, not *what* — especially non-obvious Neovim or p4 behaviour ("p4
sends X as a warning on stderr with exit 0, so…"). Every module starts with a header comment
describing its role; keep it current.

**Requires.** Core modules may be required at the top of a file; feature and UI modules are
required inside functions when they aren't needed on the activation path. The memory benchmark
("Lua memory: active workspace") catches accidental eager loading. Code in a module that loads
with every workspace (`checkout`, `signs`, `toast`, `poll`, `buffer`, `p4`…) but runs only on a
user action belongs in a module loaded on first use, behind a one-line forwarder:
`checkout_prompt`, `checkout_ops`, `signs_preview`, `ui/toast_history`. A test in `test_m1.lua`
checks that these stay unloaded until used.

**User messages.** `require('perforated.ui.toast').notify(msg, level)` (a pop-up, or
`vim.notify` with `toast.backend = 'notify'`), never `vim.notify` directly; short, plain
language; errors at
`vim.log.levels.ERROR` include p4's own message. Anything that concerns several files goes to
quickfix with p4's reason as the entry text.

**Confirmation.** Destructive or broad actions confirm first (revert, delete, sync, submit,
delete shelved, replacing a shelf) with `require('perforated.ui.prompt').confirm` (Cancel as
default) or a float menu; text questions use `ui.prompt.input`. Never `vim.fn.confirm` or
`vim.ui.input` directly: they'd bypass `toast.backend`.

**State after operations.** Operations call `checkout.changed(ws, what)` (fires `User
PerforatedChanged`, which refreshes visible views) and refresh affected buffers. Pass `what`
when the operation touched only some files (`files`) or only changelists (`changes`), so the
client view re-runs only those queries; leave it out when anything may have changed.

**Failed is not empty.** A query that failed (`res.ok` false: offline, logged out, p4's error)
must not be shown as an empty result ("nothing to submit", "nothing to show"). Pass the reason
on (`res.errors[1]`, which for a refused call is the connection's own message) and warn with
it: the list builders in `lists.lua` call `cb(items, err)`, and `qf.set{ err = … }` (or a
producer's `err`) warns and keeps the list on screen.

**Cut off is not short.** A run that timed out or died has `res.errors` empty and may have
some records (`runner.cut(res)`). What its records name is true; what they leave out is
unknown, never "not there": not "unchanged" (`modified.query`), not "not opened" (the poll's
probe), not cached. Check `cut` wherever a missing entry would be read as a negative answer.
Commands whose time grows with the size of the files p4 reads (`diff -sa`, `-sr`, `-sl`) run
with no timeout (`timeout = 0`): a fixed limit would cut them off on a slow disk.

**Never widen a path without asking.** A wildcard the user typed is run as given; when the
plugin would turn a directory into `<dir>/...` it asks first (`widen_dirs` in
`commands.lua`), offering the path as given too. Code that takes paths must accept
`<dir>/...` entries: `checkout.bufs_for` matches the buffers under one, and
`checkout.changed` turns one into a full refresh.

**Async safety.** Callbacks check buffer/window validity; long operations are jobs (stoppable);
no synchronous waits except one bounded `vim.wait` (a write waits for an in-flight `p4 edit`).

**Commit messages.** Imperative subject, a body explaining what changed and why. No
co-author / AI attribution trailers.

## 22. Recipes: adding things

**A `:P4` subcommand**
1. Add an entry to `M.commands` in `commands.lua`: `scope`, a `desc` written as help text (it
   becomes `:h perforated`), `run(ctx, opts, args)`, optional `complete`.
2. Add its name to `subs` in `plugin/perforated.lua` (a test compares the two lists).
3. Test it (a real-p4d test if it talks to the server).
4. Describe it in `docs/user_guide.md` (and in the README's command table if it's one of the
   most used); run `make doc`.

**A key in a view**
1. Add an action to the view's `actions(view)` list: `id`, `desc`, `keys`, `kinds` (node kinds
   it applies to), optional `when(item, node)`, `run(items, ctx)`, `multi` if it accepts marked
   items, `footer = N` to show it in the footer (`footer_when` to narrow where).
   In the client view, add its id to a section of `M.HELP_SECTIONS` (else it lands under
   "Other" in `?`).
2. Avoid buffer-local key prefixes of existing keys (see [§14](#14-traps-we-fell-into)).
   Use the client view's key when the action exists there (`gh` history, `i` edit
   description, `dd` delete changelist): one key per action across views. When you rename a
   key, keep the old one in `old` for a while.
3. `make doc` — the key tables in `:h perforated` come from these registries.

**A config option**
1. Add it with its default and a comment to `config.lua`.
2. Add it to the README's configuration block (and to `docs/user_guide.md` where the feature is
   described).
3. `make doc`. `:checkhealth` will accept it automatically (it compares against the
   defaults).

**A new p4 query**
Prefer a function in `p4.lua` or `changelists.lua` that returns parsed data. Batch file
arguments with `globals = { '-x', '-' }, stdin = paths`. Pick a priority (interactive for
things the user is waiting on). Use a `key` if identical requests may overlap. Assert the call
count in a test.

**A new view**
Use `views/base.lua`: `tab()`/`float()`, a `ui/tree` for lists, `base.nav()` plus your actions,
`base.finish(view)`. Don't give `<CR>` to an action of your own: it means unfold, load more or the
menu in every view. A row that points somewhere (a diff line) names its action in
`base.nav(view, title, { run = { kind = id } })`, so `?` lists `<CR>` once. Set `vim.b[buf].perforated_ws` (so commands from the view use its
workspace) — `base.finish` does it. Expose `M._actions = actions` so the doc generator can
list its keys, and add it to `scripts/gen_doc.lua`.

## 23. Testing

### 23.1 Running tests

```sh
make deps                          # mini.nvim, telescope/plenary (picker tests), p4 + p4d
make test                          # the whole suite
make test FILE=tests/test_m4.lua   # one file
make lint                          # stylua --check + selene
make bench                         # performance budgets
```

`make deps` downloads the official `p4` and `p4d` binaries into `.deps/p4bin` (the release is
pinned in the Makefile), plus mini.nvim.

Tests and benchmarks make their scratch directories (child `HOME`s, p4d servers, workspaces)
with `H.tmp()` under `tests/.tmp` (or `$PERFORATED_TEST_TMP`). `make test` and `make bench`
empty `tests/.tmp` when they start, so after a failure the last run's files are still there to
look at. A p4d directory is ~1MB, and a full run makes over a thousand of them. Don't run two
suites in the same checkout at once: each would delete the other's files.

### 23.2 How the tests work

- `tests/run.lua` runs mini.test over `tests/test_*.lua`. Under GitHub Actions each failure is
  also printed as an `::error` annotation, so failures show on the run summary.
- `tests/minimal_init.lua` puts the repository and mini.nvim on the runtimepath; it's used by
  both the runner and every child Neovim.
- **Child Neovims.** Almost every test starts a fresh child with `H.child(opts)`
  (`tests/helpers/init.lua`): a temporary `HOME`, `P4ENVIRO` and `P4TICKETS` so the
  developer's Perforce setup can't leak in (every `P4*` variable of your shell is scrubbed),
  optional fake-p4 rules, extra environment, and a config table (`vim.g.perforated`). The test
  then drives the child: `child.cmd`, `child.type_keys`, `child.api.*`, `child.lua(code)`,
  `child.lua_get(expr)`.
- **Waiting.** Everything is asynchronous, so tests wait for conditions:
  `H.wait(child, 'lua expression', ms)` polls until truthy. Never assert immediately after an
  action that runs p4.

### 23.3 Two kinds of Perforce

**A real server** (`tests/helpers/p4d.lua`). `P.new()` creates a throw-away `p4d` in *rsh
mode* — `P4PORT=rsh:p4d -r <root> …` — so there's no daemon and no ports: each p4 command
spawns p4d on a private database. `server:client(name, root, user)`, `server:p4config(dir,
client)`, `server:submit_files(client, root, files, desc)` and `server:p4(args, opts)` set up
scenarios (another user "bob" submitting makes your files stale, and so on). Most feature tests
use this: they test real p4 behaviour, not our assumptions about it.

**A fake `p4`** (`tests/bin/p4`, a Lua script run by `nvim -l`). Rules in a file
(`$FAKE_P4_RULES`) match the command line and return records, stdout/stderr, exit codes,
delays, hangs (`hang`, `hang_after` for a slow command that streams output first), and state
changes (`touch`/`unless` model "logged in" etc.). Every call is logged
(`$FAKE_P4_LOG`) with argv, cwd, stdin and key environment variables, so tests can assert the
exact calls — e.g. that internal calls neutralise `P4DIFF`, or that there's exactly one
`p4 login`. Used for connection states, auth races, runner behaviour, streaming and
cancellation, and benchmarks.

The other fake is `tests/bin/fake-merge` (a merge tool that writes a chosen result and exit
code).

**macOS in miniature.** `PERFORATED_P4D_CASE=insensitive` runs p4d with `-C1`
(case-insensitive, the macOS default) and `PERFORATED_TEST_TMP` puts test workspaces under a
mixed-case path. CI runs this leg on Linux.

### 23.4 Test files

| File | Covers |
|---|---|
| `test_activation.lua` | dormancy, gate, workspaces, command list vs plugin/, aliases, completion |
| `test_complete.lua` | `:P4` argument completion: changelists, depot paths (cache, wait limit), users, flags, offline |
| `test_runner.lua`, `test_parse.lua`, `test_cache_queue_config.lua` | core units |
| `test_conn.lua` | offline/backoff, auth: one prompt, stale-auth retry, login races, a slow (browser) sign-in, Ctrl+c, ticket recovery on focus |
| `test_engine.lua` | diff engine: hunk types, ranges, async = sync |
| `test_debug.lua` | debug log, redaction |
| `test_integration.lua` | real p4d end to end: fstat, info, expired login |
| `test_m1.lua` | check-out prompt and modes, signs, hunks, revert, diff, stale detection |
| `test_m2.lua`, `test_m2_pickers.lua` | client view, changelists, diff tab, pickers, `:P4 changes` |
| `test_m3.lua` | describe, history, annotate, blame, lookup, Swarm |
| `test_m4.lua` | shelve, submit, sync (+jobs, preview, resolve prompt), resolve, delete, move, integrate, delete changelist, reconcile (scope, spaces, diff/open, apply all) |
| `test_m5.lua` | time-lapse: every revision equals `p4 print`, stepping, anchoring, slider, modes, panel |
| `test_m6.lua` | `:P4 debug timings`, the memory soak test, p4vc's removal |
| `test_lsp.lua` | code actions |
| `test_docs.lua` | `doc/perforated.txt` is up to date |

### 23.5 Writing a good test here

- **Real p4d when behaviour depends on the server**; the fake when you need exact control
  (failures, timing, call counts).
- **Assert outcomes on the server** (`p4 opened`, `p4 describe`) and in the UI (buffer lines,
  window names, extmarks), not just "no error".
- **Regression tests should fail without the fix.** Most bug fixes in history were verified by
  stashing the fix and watching the new test fail.
- **Blocking menus**: a float menu or `vim.fn.confirm` blocks the child. Stub `confirm`
  (`child.lua('vim.fn.confirm = function() return 1 end')`) or, for float menus, `lua_notify`
  the action, sleep, then `type_keys`. `H.stub_menu(child)` replaces `ui.float.menu`: each
  call is recorded in `_G.menus` (title, header, keys) and answered with its first choice, so
  a test can check what a pop-up said (resolve's and sync's results) without blocking.
- **Windows vs tabs**: footers and other floats count as windows; count tabs or filter.
- **Neovim versions**: behaviour differs across 0.11/0.12/0.13/nightly (filetypes, events); make
  assertions version-agnostic (e.g. compare with `vim.filetype.match` in the child).

### 23.6 The memory soak test

`test_m6.lua` opens and wipes 1000 workspace files (after a 20-file warm-up), then compares the size of **every table
reachable from the plugin's modules** (and their functions' upvalues) before and after. No
table may grow by more than 50 entries — a leak shows up by name (e.g.
`perforated.poll:_reset^last_enter +980`). A loose byte bound (600 KB beyond what a control run
shows Neovim itself using) backs it up. It found real leaks — the poll throttle table and the
fstat cache — the first time it ran.

## 24. Benchmarks and performance budgets

`bench/run.lua` (`make bench`, also in CI) measures and fails when a budget is exceeded:

| Metric | Budget |
|---|---|
| Startup cost of `plugin/` (`--startuptime`, best of 9) | 0.5 ms |
| Gate lookup in a dormant directory | 0.3 ms |
| Lua memory: active workspace / per attached buffer | 260 KB / 2 KB |
| Sign refresh, 10k lines, 100 hunks (UI part) | 5 ms |
| Attach: gate + activation (synchronous part) | 0.3 ms |
| Client view: render 5000 rows / first paint | 15 ms / 16 ms |
| Annotate: parse / render 20k lines | 20 / 25 ms |
| Time-lapse step, 20k lines × 200 revisions | 5 ms |
| Diff look: build the highlight namespaces, ~1300 groups | 10 ms |
| Stacked pop-ups: build the dim namespace, ~1300 groups | 10 ms |
| Picker: open 500 items (with preview) | 16 ms |
| Picker: slowest keystroke typing a filter into 5000 items that all match (worst case; the C matcher alone takes 7–10 ms) | 25 ms |
| Sync results, 100k files: none / one that p4 couldn't overwrite (summary, changed files, buffers to reload) | 100 / 120 ms |

Timings take the **best of several runs** (and, for pure-Lua loops, the best of three fresh
Neovim processes) to filter out machine noise; budgets are about the plugin's cost, not the
CI machine's mood. The two **memory** figures are taken with the JIT compiler off: its traces
count as Lua memory and differ from run to run (about ±13 KB per reading), which made CI fail at
random. The time-lapse benchmark also prints a breakdown (transition / edits /
decorate).

## 25. Debugging

**For users and for you:**

- `:P4 log` — every p4 command the plugin ran, with timing and outcome.
- `:P4 debug on [level]` (or `PERFORATED_DEBUG=1` / `=trace` before starting Neovim, or
  `debug = { enabled = true }`) — a diagnostic log at `stdpath('log')/perforated.log` (shared
  by all sessions; each line carries the pid). `:P4 debug open`, `:P4 debug clear`.
- `:P4 debug snapshot` — writes the current state (workspaces, buffers, queue, recent calls)
  to the log: ask users for this in bug reports.
- `:P4 debug timings` — p4 calls per command and the plugin's own timings.
- `:checkhealth perforated` — environment, server, config typos, integrations.
- `:P4 jobs` — what's running now.

**A sandbox.** `make dev-workspace` (or `scripts/dev-workspace.sh`) creates a persistent
Perforce server and workspace in `.dev/` (gitignored): `cd .dev/ws && P4CONFIG=.p4config nvim
src/parser.cpp`. `scripts/dev-workspace.sh --bob` makes another user submit a change so your
opened file goes stale; `--reset` starts over.

**A demo workspace** with a year of history, for screenshots and recordings: see §26.1.

**Reproducing bugs headlessly.** The fastest loop is a throw-away test file
(`tests/test_dbg.lua`) that builds the scenario with `P.new()` and `H.child()`, then prints
what you need: `child.cmd_capture('messages')`, buffer lines, `core.log` entries,
`tostring(child.get_screenshot())` for the actual screen (text and highlight attributes). Run
it with `make test FILE=tests/test_dbg.lua` and delete it afterwards.

**Inspecting live state** from a running Neovim:
`:lua =require('perforated.buffer').get()` (this buffer's state),
`:lua =require('perforated').workspace()` (its workspace),
`:lua =require('perforated.core.queue').global()` (the queue),
`:lua =vim.b.perforated_status_dict`.

**CI failures.** Failed tests appear as annotations on the run. For full logs:
`gh run view <id> --log-failed`.

## 26. Documentation

- `README.md` — the overview: highlights, quick start, a few bullets per feature (each linking
  to the user guide), configuration, keymaps, the most used commands, troubleshooting. Keep it
  short: a feature's details go in the user guide, not here. Keep the
  configuration block in sync with `config.lua` (a quick script comparing the two is in the
  history).
- `docs/user_guide.md` — every feature in detail, one section per README feature section.
- `doc/perforated.txt` — generated by `make doc` from the code; never edit by hand.
  `tests/test_docs.lua` fails when it's stale.
- `docs/migrating.md` — from vim-vp4 and vim-perforce.
- `docs/developer_guide.md` — this file.
- `docs/media/` — images for the README (the tour GIF). Recorded, not drawn: see §26.1.

### 26.1 The demo workspace, screenshots and recordings

The README's images come from a scripted Perforce workspace, recorded with
[VHS](https://github.com/charmbracelet/vhs), so they can be re-made whenever the UI changes.

**The workspace.** `make demo-workspace` (or `scripts/demo-workspace.sh`) builds a small C++
calculator in `/tmp/perforated-demo` (`DEMO_DIR`); your client is
`/tmp/perforated-demo/gautam_ws`. The server runs as a daemon on `localhost:1666`
(`DEMO_PORT`), so the client view shows a plain address rather than an rsh command line with
your home directory. What's in it:

- Seventeen changelists over a year by gautam (you), aadya, ryan and mira, so history,
  annotate's age colours and time-lapse have something to show.
- Two pending changelists: "Parser: modulo operator" (with an opened-but-unchanged file) and
  "Lexer: hex literals (0x1F)" (shelved), plus edits and an add in the default changelist.
- `src/lexer.cpp` is stale; `src/parser.cpp` is unresolved with a real conflict;
  `tests/test_parser.cpp` is unresolved but merges cleanly, so `R` can be filmed without a
  merge tool.
- ryan has `src/main.cpp` open (the check-out warning), and `TODO.txt` and `CMakeLists.txt`
  are for reconcile to find.
- A `compile_flags.txt`, so clangd finds the headers in `include/`.

| Command | Does |
|---|---|
| `scripts/demo-workspace.sh` | Create it and start the server (a no-op if it exists) |
| `--reset` | Rebuild it from scratch: run it before every take |
| `--stale` | mira submits to a file you have open, so it goes stale (for the notification) |
| `--stop` / `--start` | Stop / restart the server |

The history lives in `scripts/demo/`: `steps.txt` lists the changelists, and each line of the
files under `files/` is tagged with the steps it exists in (`@S-|` from step S, `@S-E|` until
E, `@P|` only in your pending edits; the full syntax is at the top of the script). Changelists
are backdated with `p4 change -f`. To add a scenario, add a step and tag the lines it
changes; a pending edit that must stay unresolved needs the later step to touch the same
lines, one that should merge cleanly a distant part of the file.

**A clean Neovim.** `scripts/demo/nvim.sh`, run inside the workspace, starts Neovim from
`scripts/demo/init.lua`: this checkout, tokyonight, lualine and icons, with the default
keymaps. Plugins and state live in `.deps/demo-nvim` (they survive `--reset`), and it sets
`P4CONFIG` and puts `.deps/p4bin` on `PATH`, so your own config and p4 setup aren't involved.

**Recording.** Install VHS (`go install github.com/charmbracelet/vhs@v0.10.0`, which puts it
in `~/go/bin`), `ttyd` and `ffmpeg`, and optionally `gifsicle`. A Nerd Font is needed for the
icons (the tapes use DejaVuSansM Nerd Font Mono). Then, from the repository root:

```sh
vhs scripts/demo/hero.tape     # → .deps/demo/hero.gif and hero.mp4
gifsicle -O3 --lossy=80 --colors 128 .deps/demo/hero.gif -o .deps/demo/hero-small.gif
```

A tape resets the workspace and starts Neovim between `Hide` and `Show`, then types the
keystrokes, so every take is the same. `scripts/demo/hero.tape` (about 30s: check-out, the
client view, a diff) is the template. The README's tour (`docs/media/tour.gif`, about a
minute) was recorded the same way with the maintainer's own Neovim config: a copy of the tape
that starts plain `nvim` with `P4CONFIG=.p4config` and `.deps/p4bin` on `PATH`.
Its captions (one per feature, in a band added under the video, so they cover nothing) are
added afterwards with ffmpeg: `pad` for the band, one `drawtext` per caption with a fade, applied
to VHS's GIF at 25 fps, then `mpdecimate`, a palette, and the gifsicle command above. Start from
VHS's GIF, not its MP4: the MP4's compression noise nearly doubles the GIF.

**Writing a tape:**

- Try the keystrokes by hand first, in the demo Neovim.
- Pause 2–3s after each action, and half a second on a typed `:P4 …` before `Enter`, so
  viewers can follow. Keys like `Ctrl+D` don't show: type the command the first time.
- Keep `Set Framerate 20`. VHS's default 50 fps is more than it can capture at 1400×760, and
  the result plays too fast (29s of tape came out as 17s).
- Wait at least 1.5s after starting Neovim before `Show`, or the GIF opens on a black frame.
- Search for a line (`/test_parser`) instead of `14G`: line numbers in the client view
  shift as the tape opens files.
- With a personal config: vim-rooter changes the working directory (open files relative to
  it), a different `shiftwidth` misindents typed lines (`-c 'setl sw=2 sts=2'`), and
  diagnostic signs win over the gutter sign, so type only valid code.

**Checking a render.** Look at it rather than trusting the tape: a contact sheet of one frame
per second shows every step at once,

```sh
ffmpeg -i .deps/demo/hero.mp4 -vf "fps=1,scale=700:-1,tile=5x6" -frames:v 1 sheet.png
```

and `ffprobe -show_entries format=duration .deps/demo/hero.mp4` confirms the length.

**Publishing.** README images go in `docs/media/`. Shrink GIFs with gifsicle and keep each
under ~3MB, since every re-recording stays in the repository's history. A GIF autoplays on
GitHub; an MP4 only plays inline if it's uploaded as a GitHub attachment, and doesn't
autoplay.

## 27. Continuous integration

`.github/workflows/ci.yml` runs on every push to `main` and on pull requests:

- **lint** — stylua `--check` and selene.
- **test** — Ubuntu and macOS × Neovim 0.11.3, 0.12.7, 0.13.0 and nightly, plus a Linux leg with a
  case-insensitive server and a mixed-case temp path. Each leg runs `make deps` (cached),
  `make test`, then `make bench`. The nightly legs can fail without failing the run, so an
  upstream break shows as a warning.

A green `main` matters: the plugin is installed straight from `main` by lazy.nvim.

**Releases.** Tag a green commit `vX.Y.Z` (annotated), push the tag, and publish a GitHub release
with notes. Pushing the tag also runs `.github/workflows/luarocks.yml`, which publishes the
version to luarocks.org as `perforated.nvim` (for rocks.nvim) with
`nvim-neorocks/luarocks-tag-release`: the rockspec is generated, shipping `lua/` and the runtime
directories that exist (`plugin/`, `doc/`). The key is the repository secret `LUAROCKS_API_KEY`
(passed to the action as `LUX_API_KEY`). A tag from before the workflow existed is published with
`gh workflow run luarocks.yml -f tag=vX.Y.Z`.

## 28. Known limitations and ideas

- **Integrate** is tested with path pairs and between sibling streams from a stream client;
  `-b` branch specs need real-world checking.
- **Time-lapse** refuses files above `timelapse.max_bytes` instead of falling back to printing
  each revision.
- **Windows** isn't supported (Linux, macOS, WSL are).
- **README GIFs** are still to be recorded.
- The macOS / Neovim 0.11 CI runner occasionally runs pure-Lua loops much slower in one
  process; the benchmarks tolerate it by taking the best of three processes.

## 29. Perforce glossary

| Term | Meaning |
|---|---|
| **Depot** | The server-side file store; paths look like `//depot/main/src/a.c`. |
| **Client / workspace** | A mapping from depot paths to local files (`p4 client`), plus the files you have. |
| **P4CONFIG** | A file name (e.g. `.p4config`) that p4 looks for in the current and parent directories to find `P4PORT`, `P4USER`, `P4CLIENT` for that tree. |
| **P4ENVIRO** | The file where `p4 set` stores settings. |
| **Have / head revision** | The revision you synced (`#have`) / the newest on the server (`#head`). |
| **Stale** | Have < head: someone submitted a newer revision. |
| **Changelist (CL)** | A numbered set of changes. *Pending* (yours, not submitted; `default` is the unnumbered one) or *submitted*. |
| **Open for edit / add / delete** | Tell the server you're changing a file (`p4 edit` etc.); files are read-only until then in `noallwrite` workspaces. |
| **Shelve** | Store your pending changes on the server without submitting (`@=CL` refers to shelved content). |
| **Resolve** | Merge server changes into your opened file before submitting (after a sync or unshelve). |
| **Integrate** | Copy changes between branches (cherry-pick a changelist with `@=CL`). |
| **Revision specs** | `file#3` (revision 3), `file#head`, `file@123` (as of changelist 123), `file@=123` (shelved in 123), `file@label`, `file@2026/09/01`. |
| **`-ztag` / `-Mj`** | Tagged output (key/value records) / as JSON lines — how this plugin reads everything. |
| **`-x -`** | Read file arguments from stdin (batching without command-line limits). |
| **fstat** | Per-file metadata (have/head, action, changelist, type, digest…). |
| **Swarm** | Perforce's code-review web app. |
| **P4V** | The Perforce GUI. |
