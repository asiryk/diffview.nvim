# TODO — native Neovim APIs

The plugin requires Neovim 0.13. Hand-rolled code that duplicated a native
API has been replaced (see the commits after `c6c1f5f`):

| removed | replaced by |
|---|---|
| `diff.lua` (Myers diff) | `vim.text.diff` |
| `path.lua` (`PathLib`) | `vim.fs`, `vim.uv`, `vim.fn` |
| ~30 `utils` helpers | `vim.list_slice`, `vim.deepcopy`, `vim.tbl_get`, `vim.iter`, `vim.split`, `vim.nonnil`, `vim.keycode`, … |
| `job.lua` internals, `multi_job.lua` | `vim.system` |
| `async.lua` runtime, `control.lua` | `vim.async` |

Verify every change with `scripts/verify/` (see CLAUDE.md).

---

## 1. Stays hand-rolled: no native equivalent

- **`async.lua` layer** (~120 lines). Diffview's tasks start right away and
  belong to nobody. Plain `vim.async` attaches a task created inside a task
  to it, defers its start to the parent's next checkpoint and makes the
  parent wait for it. Switching to that model means auditing ~70
  fire-and-forget call sites for ordering changes.
- **`async.scheduler()` + `ffi.lua`**. Resumes at once unless the API is
  locked. 0.13 has no public API for the `textlock`/`allbuf_lock`/
  `expr_map_lock` counters, and `vim.async` has no "am I in a task" check
  (the layer tracks its own task threads).
- **`Job`** on top of `vim.system`: line streaming for file history,
  retries, fail conditions, logging. It passes the environment explicitly:
  without `env` + `clear_env`, `vim.system()` calls `vim.fn.environ()`,
  which fails in the fast events jobs can start from.
- **`utils.flatten`**: `VCSAdapter:exec_sync()` receives nested argument
  lists with falsy holes, which `vim.iter():flatten()` rejects.
- **`utils.merge_sort`**: stable; `table.sort` is not.
- **`oop.lua`**, **`lazy.lua`** (`vim._defer_require` is private),
  **`logger.lua`** (`vim.log` has only levels), **`debounce.lua`**.

## 2. Notes and possible next steps

- **Consider removing Mercurial support, and then the multi-VCS layer.**
  The hg adapter (`vcs/adapters/hg/`, ~1450 lines) is the only non-git
  backend. It has no tests, `hg` is not installed on the dev machine, and
  the harness cannot exercise it, so every refactor there is unverified.
  Removing it touches `vcs/init.lua` (adapter list), `health.lua`, and
  `config.lua` (`hg_cmd`, the `hg` entries in `log_options` and
  `log_option_defaults`), plus the docs (8 mentions in `doc/` and
  `README.md`). With git as the only backend, a second, larger cleanup
  opens up:
  - Fold `GitAdapter` into `VCSAdapter` (`vcs/adapter.lua`, ~400 lines of
    abstract stubs and shared code), and `GitRev`/`GitCommit` into
    `vcs/rev.lua`/`vcs/commit.lua`.
  - Drop the per-VCS indirection: `config_key`, the `[vcs]` level in
    `log_options`, `get_log_options(..., vcs)`, adapter detection in
    `vcs.get_adapter()`.

  Do the hg removal first as its own commit (deletion only, easy to verify
  with the harness), then the folding as a separate refactor.

- **Structured cancellation.** Closing file history still sets a
  `shutdown` flag that the update loop checks, and the stream kills its
  `git log` job. `Task:close()` could replace this only if the update task
  owned the stream and job tasks, i.e. after moving that path to attached
  `vim.async` tasks (see 1). Small gain in lines; do it if that path is
  reworked anyway.
- **Error behaviour changed.** An error in a task nobody awaits (e.g. in a
  `User Diffview*` autocmd) is now reported once and the view stays up.
  Before, it unwound the whole coroutine chain.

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
