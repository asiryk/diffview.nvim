# TODO — follow-ups to the Neovim 0.13 floor

The plugin now requires Neovim 0.13. Every API that 0.13 deprecates has
already been replaced: `vim.F.if_nil`, `nvim_win_set_{width,height}`, and the
`buffer` key in the autocmd functions. Nothing on this page is broken today.
It is all cleanup that 0.13 makes possible.

Read `CLAUDE.md` first, especially "Verifying changes". Specs cover only
`stream` and `pathlib`, so every item below must be checked by hand by
diffing observable state against the previous commit.

---

## 1. Planned: simplifications that 0.13 makes possible

These are agreed and low risk. Do them first.

### 1.1 `utils.set_local` → `nvim_set_option_value{ operation = … }`

`lua/diffview/utils.lua` (`list_like_options` + `M.set_local`). The function
works around `vim.opt_local[...]:append/prepend/remove` misbehaving on
`winhighlight`, `listchars` and `fillchars` by joining and editing comma
strings by hand, all inside `nvim_win_call`. 0.13's `operation` field
("set" | "append" | "prepend" | "remove") on `nvim_set_option_value` handles
these options natively and takes `win = id, scope = "local"`, so
`nvim_win_call` is not needed either.

Already checked on 0.13.0: `operation = "append"` and `"remove"` on `winhl`,
`"prepend"` on `fillchars`, and a table value
(`{ "DiffAdd:X", "DiffChange:Y" }`) with `"append"` all give the expected
string.

- Callers: `scene/window.lua` (4 calls), `ui/panel.lua:302-303`. Only
  `scene/views/diff/file_panel.lua:37` uses a non-"set" method
  (`prepend`).
- Keep the `method` spelling in the public `WindowOptions` / `ListSpec`
  shape. It comes from user config (`win_config.win_opts`), so map
  `method` → `operation` internally.
- Verify: dump `vim.wo[win]` for every option the panels and diff windows
  touch (`winhl`, `fillchars`, `scrollbind`, `cursorbind`, `foldmethod`, …),
  after open, after a file switch, and after close/restore
  (`Window.winopt_store`). Compare against the previous commit.

### 1.2 Drop the `nvim_buf_call` wrapper in `Panel:init_buffer`

`lua/diffview/ui/panel.lua`, around line 377. It wraps
`nvim_exec_autocmds({ "BufNew", "BufFilePre" }, { buf = … })` in
`nvim_buf_call` so the autocmds run in the panel buffer. Since 0.13,
`nvim_exec_autocmds({ buf = … })` already runs in the target buffer.

- Verify: register a probe autocmd in the `diffview_panels` augroup. Do it
  *after* `require("diffview.ui.panel")`, because that module creates the
  group with `clear = true` and wipes anything registered earlier. Record
  `args.buf` and `bufname("%")`. Before this change the panel events report
  `buf=DiffviewFilePanel cur=DiffviewFilePanel`.

### 1.3 Fire `BufWritePre`/`BufWritePost` by buffer, not by name

`lua/diffview/vcs/adapters/git/init.lua`, `GitAdapter:stage_index_file`
(around lines 1645 and 1682). It uses
`nvim_exec_autocmds("BufWritePre", { pattern = bufname })`. Use
`{ buf = file.bufnr }` instead, so handlers get the right `args.buf` and,
since 0.13, run in that buffer. This matters for format-on-save style
handlers. It works today only because the call happens from `BufWriteCmd`
while the index buffer is current.

- Verify: `:DiffviewOpen` in a repo with a staged file, edit the index
  (`:0:`) buffer, `:w`. Then `git show :<file>` must contain the edit and
  `modified` must be false. Also check that a probe `BufWritePre` autocmd
  sees `args.buf == file.bufnr`.

### 1.4 Remove trailing `{}` opts arguments

0.13 makes `opts` and every parameter after it optional in the Lua API
bridge. About 8 call sites, e.g. `nvim_create_augroup(name, {})`,
`nvim_echo(chunks, false, {})`, `nvim_buf_delete(bn, {})`,
`nvim_get_option_info2(name, {})`, `nvim_set_hl(0, g, {})`. Keep `{}` where
the empty table *means* something: `nvim_set_hl(0, g, {})` clears a group,
so leave that one as it is. Cosmetic only.

### 1.5 Link the dim groups to the new `Dimmed` highlight

`lua/diffview/hl.lua`, around lines 361 and 411. `DiffviewDim1` copies
`Comment`'s fg, and `DiffviewDiffDeleteDim` links to `Comment`. 0.13 adds
`Dimmed`, which links to `Comment` by default. With this change nothing
looks different out of the box, but colorschemes that style `Dimmed` would
apply. One small difference: `Dim1` currently copies the fg only, so a link
also brings in `Comment`'s italic/bold. Decide whether that is acceptable or
keep the fg-copy against `Dimmed` instead.

- Verify: dump `nvim_get_hl(0, {})` filtered to `Diffview*`, serialized
  properly (see CLAUDE.md), with `--clean` and with your colorscheme.

### 1.6 Delete dead helpers

`utils.clear_prompt` and `utils.input_char` have zero callers.

---

## 2. Deferred: possible, but not worth doing yet

### 2.1 Replace `async.lua` + `control.lua` with `vim.async`

**What exists.** The plugin has its own coroutine runtime: `async.lua`
(577 lines) and `control.lua` (294 lines: semaphore, signals, events).
35 files use it, with ~112 `await(...)` calls, ~71 `async.void`/`async.wrap`
calls, and 15 `async.scheduler()` calls. `Job`, `MultiJob` and futures
implement a `Waitable` interface, so they can be awaited directly. 0.13 ships
`vim.async`: `run`, `await`, `pawait`, `wrap`, `semaphore`, `sleep`,
`timeout`, `iter`, `checkpoint`, `is_closing`, with structured concurrency
and cancellation.

**Gains**
- Removes ~870 lines of hand-maintained concurrency code, the riskiest code
  in the repo to touch.
- Real cancellation. Closing a task cancels its children, and closing a task
  that awaits `vim.system()` stops the process. Today, cancellation is
  manual: `SignalConsumer`/shutdown signals, the "cancel update if view
  becomes out of focus" logic from 0bae1a3, and `job:kill(64)` in the file
  history stream.
- The runtime is maintained upstream.

**Risks**
- `async.scheduler()` has no equivalent. It reads Neovim's `textlock`,
  `allbuf_lock` and `expr_map_lock` through FFI (`ffi.lua`) and resumes
  *immediately* when the API is not locked, calling `vim.schedule` only when
  needed. A naive port schedules every time, which adds an event-loop hop
  per call. CLAUDE.md already attributes about 58 ms of the open to Neovim
  internals, including scheduler hops, so a latency regression is likely.
  Keep `ffi.lua` and a thin scheduler shim either way.
- Error semantics differ. Today an error anywhere unwinds the whole chain
  and tears the view down (the `async.lua:187` tracebacks in CLAUDE.md).
  `vim.async` reports errors through its scheduler and its parent/child
  rules. Paths that rely on today's behaviour, or on `pcall` around an
  await, could start failing silently or differently.
- `Waitable` has to be re-adapted. Every `await(job)` / `await(multi_job)`
  / future becomes a `vim.async.await(nparams, fn)` adapter, or the objects
  must expose something `vim.async` can wait on.
- No coverage. Nearly every awaited path is in the git adapter or the view
  layer, which have no specs.
- `vim.async` is new in 0.13. Expect API churn in 0.14.

**Effort.** Large, several days. Most of the time goes into verification,
not edits. An incremental port is plausible in principle, since both
runtimes meet at plain callbacks (`async.wrap` ↔ `vim.async.wrap`), but
running the two side by side has not been tried. Any attempt must measure
open latency (spawn count via a `vim.uv.spawn` wrapper, plus wall time)
before and after.

**Recommendation.** Wait until `vim.async` has gone through one release, and
do 2.2 in the same effort, because the cancellation gains need both.

### 2.2 Replace `job.lua` + `multi_job.lua` with `vim.system`

**What exists.** `Job` (546 lines) wraps `vim.uv.spawn` with pipes and adds:
- buffered *or* line-streaming stdout readers (`\r?\n` split, with partial
  lines carried between chunks);
- a stdin writer (`writer`, used for `update-index --index-info`);
- `retry` with `on_retry` listeners (git calls use `retry = 2`) and pluggable
  fail conditions (`check_status`, `fail_on_empty`);
- logger integration (`log_opt`);
- `sync()` via `vim.wait`, `kill(code, signal)`, and the `Waitable` interface
  for `await`.

`MultiJob` (257 lines) runs jobs in parallel with shared retry and fail
semantics. This is the `diff --name-status` + `--numstat` pair from the open
path. File history streams `git log` output line by line through the
`on_stdout` line reader and kills the job on shutdown. There are 18
construction sites outside the two files.

**Gains**
- Perhaps 250–350 fewer lines. Retry, fail conditions, logging and the
  `Waitable` adapter must still be written on top, so the saving is mostly
  pipe and reader plumbing.
- On close/kill, 0.13's `vim.system` sends SIGTERM, then SIGKILL after 2 s,
  and the output ends even if a child process keeps the pipes open.
- Paired with 2.1: closing a `vim.async` task stops the process.
- **No performance gain.** `vim.system` also uses `uv.spawn`. The cost is in
  process startup, so spawn count is what matters, and it stays the same.

**Risks**
- The line-streaming semantics must match exactly. `vim.system`'s `stdout`
  callback gives raw chunks, so the partial-line buffering has to be
  re-implemented. File history parsing depends on it, and on NUL-delimited
  records.
- `text = true` changes newline handling. Byte-exact output matters for
  `--numstat`, file names with bytes > 0x80 (da23b9a), and blob contents.
- Exit code, signal and retry interplay (e.g. `kill(64)` being reported as a
  shutdown, not a failure).
- `Job:sync()` is how `VCSAdapter:exec_sync()` blocks during setup. `vim.system():wait()`
  also blocks, but in 0.13 CTRL-C makes it fail with "interrupted" where it
  used to time out. Error handling must cover that.
- The git adapter has no tests.

**Effort.** Medium, about a day, plus verification: the entry list dump,
file history entries, a staged-edit `:w`, the spawn count (must not change),
and killing file history mid-stream.

**Recommendation.** Do it together with 2.1, or right after it. On its own,
the gain is only fewer lines.

### 2.3 Replace `utils` helpers with built-ins

**What exists.** `utils.lua` (1360 lines) has many helpers that look like
built-ins but behave differently:

| helper | closest built-in | difference that matters |
|---|---|---|
| `vec_slice` (14 callers) | `vim.list_slice` | accepts **negative** indices |
| `flatten` (11) | `vim.iter(t):flatten(math.huge):totable()` | skips falsy values, walks only the array part; `Iter:flatten` errors on dict-like tables |
| `tbl_clone` (4) | none (`vim.deepcopy` is deep) | shallow copy |
| `str_split` (6) | `vim.split(s, sep)` | edge cases with empty matches and leading/trailing separators |
| `merge_sort` (3) | `table.sort` | **stable**. `table.sort` is not, and file tree and render-stack ordering depend on stability. **Keep it.** |
| `vec_indexof` (14), `tbl_access` (11) | none / `vim.tbl_get` | `tbl_access` accepts dotted string paths |

**Gains.** A few dozen lines at most, and slightly less to read.

**Risks.** Subtle changes in the render output or sort order that nobody
notices until a specific repo hits them. Each swap needs a caller audit.

**Effort.** Small per helper, but the audit and render-diff verification
cost more than the lines saved.

**Recommendation.** Skip, apart from the dead helpers in 1.6. Revisit a
helper only when touching its callers for another reason.

---

## 3. Checked against 0.13 — no action needed

- Not used anywhere: `BufModifiedSet`, `vim.uri_*`, `rpcnotify`/`rpcrequest`,
  `ctx*()`, `vim.treesitter.get_captures_at_pos`, `vim.hl.on_yank`,
  `v:echospace`.
- `vim.o` and `nvim_set_option_value` now expand `~` and `$VAR`. This does
  not apply to `winbar` (which carries file paths) or `statusline`. Both
  were tested on 0.13.0 with `$FOO` and `~/x`.
- Autocmds with an empty non-nil pattern are no longer treated as having no
  pattern. Every pattern the plugin passes is a fixed, non-empty string.
- 0.13 forbids changing the window layout during `DiffUpdated`. The plugin
  registers no `DiffUpdated` handlers.
- `%=` and `%<` now apply inside statusline item groups. The winbar strings
  use no item groups.
- `ffi.lua` still reads Neovim's `textlock`, `allbuf_lock` and
  `expr_map_lock` counters through FFI. 0.13 still has no public API for
  them, so keep it.
