# TODO — replace hand-rolled code with native Neovim APIs

The plugin requires Neovim 0.13. Every API that 0.13 deprecates has already
been replaced. Nothing on this page is broken today.

**Goal.** Move maintenance to Neovim upstream. Replace hand-rolled code with
a native API when the replacement reduces the code we maintain, even when
behaviour and performance stay the same. Keep a small shim only where Neovim
has a real gap (listed in section 2).

**Constraints that do not change.**
- The spawn count must not change. Measure it with a `vim.uv.spawn` wrapper
  before and after each step.
- Open latency must not get noticeably worse. Measure wall time too.
- Specs cover only `stream` and `pathlib`. Read `CLAUDE.md` "Verifying
  changes" first. Check each step by diffing observable state against the
  previous commit.

Do the steps in order. Each step is one commit (or a small series). The
first steps are the easiest to verify, the last ones are the riskiest.

---

## 1. Steps

### 1.1 `diff.lua` → `vim.text.diff`

**What exists.** `diff.lua` (225 lines) is a Lua port of Myers' diff. Its
only caller is `DiffView:update_files()` (`diff_view.lua:386`). It diffs the
old file list against the new one, so that entries in both lists keep their
buffers. Entries are equal when `path` and `oldpath` are equal.

**Change.** Serialize each entry as one line (`path .. "\0" .. oldpath`) and
call `vim.text.diff(a, b, { result_type = "indices", algorithm = "minimal" })`.
Convert the hunks `{start_a, count_a, start_b, count_b}` into the
NOOP/DELETE/INSERT/REPLACE walk that the caller does now. Delete `diff.lua`.

**Risks.**
- xdiff can choose a different, equally minimal script. The final list is the
  same, but a different set of buffers can be reused. Check that buffers of
  unchanged entries survive a refresh.
- A path that contains `\n` breaks the line format. Use a separator that git
  paths cannot contain, or escape it.

**Verify.** Entry list dump after `:DiffviewRefresh` with files added,
removed and renamed. Buffer numbers of unchanged entries before and after.

### 1.2 `path.lua` → `vim.fs`

**What exists.** `PathLib` (662 lines), used through `utils.path` (`pl`).
Most-used methods: `convert` (47 calls), `join` (32), `absolute` (20),
`is_abs` (17), `root` (14), `is_root` (12), `explode` (11).

**Change.** Map onto `vim.fs`: `normalize`, `joinpath`, `abspath`, `relpath`,
`basename`, `dirname`, `ext`, `root`, `parents`, and `vim.uv.fs_*` for
`stat`/`realpath`/`readlink`. Keep only what has no native equivalent:
`truncate`, URI handling, and `convert` (separator conversion for Windows),
if it is still needed after the swap. The aim is a thin module or none.

**Risks.**
- `convert` exists because `PathLib` has a configurable separator. Check
  whether any caller needs a non-`/` separator on a non-Windows system.
- `vim.fs.normalize` and `PathLib:normalize` differ on edge cases (trailing
  separators, `..`, `~` expansion). Check each caller.

**Verify.** `pathlib_spec.lua` first. Port the specs to the new functions,
and keep the cases that pin down edge-case behaviour. Then the entry list
dump and the file history entries.

### 1.3 `utils` helpers → built-ins

**What exists.** `utils.lua` (1277 lines) has helpers that look like
built-ins but behave differently:

| helper | replace with | check before swapping |
|---|---|---|
| `flatten` (11 callers) | `vim.iter(t):flatten(math.huge):totable()` | skips falsy values, walks only the array part; `Iter:flatten` errors on dict-like tables |
| `str_split` (6) | `vim.split(s, sep)` | empty matches, leading/trailing separators |
| `vec_slice` (14) | `vim.list_slice` | callers that pass **negative** indices |
| `tbl_access` (11) | `vim.tbl_get` | callers that pass dotted string paths |
| `tbl_clone` (4) | `vim.tbl_extend("force", {}, t)` | — |
| `vec_indexof` (14) | none | keep, or inline |
| `merge_sort` (3) | none | **keep.** It is stable; `table.sort` is not. File tree and render-stack order depend on it. |

**Change.** Swap one helper per commit. Delete the helper when it has no
callers left.

**Verify.** Panel render output (buffer lines + extmarks) for a diff view
and a file history view.

### 1.4 `job.lua` + `multi_job.lua` → `vim.system`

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
semantics (the `diff --name-status` + `--numstat` pair on the open path).
There are 18 construction sites outside the two files.

**Change.** Reimplement `Job` on top of `vim.system` and **keep the `Job`
API**, so the 18 callers do not change. Delete the pipe and reader plumbing.
What stays is the line splitter, retry, fail conditions and logging.
`MultiJob` stays a thin parallel wrapper until 1.5, where it can become
child tasks.

**What 0.13's `vim.system` gives us.** `SystemObj:close()` stops the
process: SIGTERM, then SIGKILL after 2 s, and the output ends even if a
descendant process keeps the pipes open. Closing a `vim.async` task that
awaits `vim.system()` stops the process (needed for 1.5).

**Risks.**
- Line streaming must match exactly. `vim.system`'s `stdout` callback gives
  raw chunks. File history parsing depends on the line reader and on
  NUL-delimited records.
- Do not use `text = true`. Output must stay byte-exact for `--numstat`,
  file names with bytes > 0x80 (da23b9a), and blob contents.
- Exit code, signal and retry interplay. `kill(64)` must still be reported
  as a shutdown, not a failure.
- `Job:sync()` is how `VCSAdapter:exec_sync()` blocks during setup. In 0.13,
  CTRL-C during `SystemObj:wait()` raises "interrupted" (and stops the
  process). It used to return a timeout result (code 124). Handle that error.

**Verify.** Spawn count (must not change), entry list dump, file history
entries, a staged-edit `:w` (stdin writer), and closing file history while
`git log` still streams.

### 1.5 `async.lua` + `control.lua` → `vim.async`

**What exists.** `async.lua` (577 lines) and `control.lua` (294 lines:
`Condvar`, `Signal`/`SignalConsumer`, `WorkPool`, `Semaphore`,
`CountDownLatch`). 35 files use them: ~112 `await(...)`, ~71
`async.void`/`async.wrap`, 15 `async.scheduler()`.

**Change.**
- `async.void(fn)` → `vim.async.run(fn)`; `async.wrap(fn, n)` →
  `vim.async.wrap(n, fn)` (argument order is swapped); `await(x)` →
  `vim.async.await(...)`.
- `Semaphore` → `vim.async.semaphore`. `CountDownLatch` → parent task
  waiting for its children. `Condvar`/`WorkPool` → rebuild on
  `vim.async.await(callback)` + `semaphore`, or remove if structured
  concurrency already covers the caller.
- Cancellation: replace `Signal`/`SignalConsumer`, the "cancel update if out
  of focus" logic (0bae1a3) and `job:kill(64)` with `Task:close()` on the
  view's tasks.
- `Job`/`MultiJob` after 1.4: make awaiting them go through `vim.system`
  directly, so `Task:close()` stops the process.

**Gaps that need a shim.**
- `async.scheduler()` has no equivalent. It reads `textlock`, `allbuf_lock`
  and `expr_map_lock` through `ffi.lua` and resumes *immediately* when the
  API is not locked. `vim.async` uses `vim.schedule` internally and has no
  public lock check, so the nearest native form (`await(1, vim.schedule)`)
  adds an event-loop hop every time. Keep `ffi.lua` and a ~30-line scheduler
  shim on top of `vim.async`.

**Risks.**
- Error semantics. Today an error unwinds the whole chain and tears the view
  down (the `async.lua:187` tracebacks in CLAUDE.md). In `vim.async`, an
  unhandled child failure fails the parent and closes the siblings. That is
  close, but `pcall` around an await must become `vim.async.pawait`.
- Cancellation is cooperative. A task notices `close()` only at a checkpoint
  (`await`, `pawait`, `checkpoint`). A long synchronous render loop runs to
  the end first.
- Ownership. A task created inside another task is attached to it, and the
  parent waits for it. Fire-and-forget work started from inside a task needs
  `Task:detach()`, or the parent never finishes.
- `vim.async` first shipped in 0.13. The docs do not mark it experimental,
  but it has no release history yet. Read the 0.14 news for changes.

**Verify.** Spawn count and open wall time before and after. Entry list
dump, render output, file history entries, closing the view mid-update,
closing file history mid-stream, and an error thrown from a
`User Diffview*` autocmd.

---

## 2. Stays hand-rolled: no native equivalent

- `ffi.lua` + the scheduler shim (see 1.5). 0.13 has no public API for the
  lock counters.
- `merge_sort`: Neovim has no stable sort.
- The `Job` line splitter, retry and fail conditions: diffview's own logic
  on top of `vim.system`.
- `oop.lua`: Neovim has no class system.
- `lazy.lua`: `vim._defer_require` is private.
- `logger.lua`: `vim.log` has only the level constants.
- `debounce.lua`: no native debounce or throttle.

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
