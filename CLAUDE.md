# CLAUDE.md

## What this repo is

A personal fork of `sindrets/diffview.nvim`. Upstream HEAD is from 2024-06 and
is effectively unmaintained.

## Commands

```sh
make test                                   # all specs (plenary busted)
TEST_PATH=lua/diffview/tests/functional make test   # subset
```

Specs only cover `stream`. **Nothing in the git adapter, the
render path, or the view layer is covered** — changes there need to be
verified by hand (see "Verifying changes").

## Architecture

`plugin/diffview.lua` registers the commands and does nothing else eagerly;
everything past `require("diffview.bootstrap")` is lazily required.

Commands: `DiffviewOpen`, `DiffviewFileHistory`, `DiffviewClose`,
`DiffviewFocusFiles`, `DiffviewToggleFiles`, `DiffviewRefresh`, `DiffviewLog`.

The open path, which is worth knowing in full because most changes touch it:

```
:DiffviewOpen
  -> diffview/init.lua      M.open()
  -> diffview/lib.lua       M.diffview_open()      parse args, pick adapter
  -> vcs/init.lua           get_adapter()          rev-parse toplevel + git-dir
  -> scene/views/diff/diff_view.lua
       DiffView:init()      builds FilePanel + FileDict
       DiffView:open()      creates the tabpage and window layout
       DiffView:post_open() schedules the first update_files()
  -> vcs/utils.lua          diff_file_list()       tracked/untracked/staged
  -> vcs/adapters/git/init.lua
       tracked_files()      diff --name-status + --numstat (parallel MultiJob)
       untracked_files()    ls-files --others
  -> scene/file_entry.lua   FileEntry.with_layout() -> vcs/file.lua File objects
  -> scene/layout.lua       Layout:open_files()    -> Window:load_file()
                                                   -> File:create_buffer()
```

Key modules:

| path | role |
|---|---|
| `vcs/adapter.lua`, `vcs/adapters/git/` | VCS abstraction; git adapter is where nearly all the cost lives |
| `scene/view.lua` -> `standard_view.lua` -> `diff_view.lua` / `file_history_view.lua` | view hierarchy |
| `scene/layout.lua` + `scene/layouts/diff_{1,2,3,4}*.lua` | window arrangements (`Diff2Hor` is the common one) |
| `scene/window.lua`, `scene/file_entry.lua`, `vcs/file.lua` | a diff side: window <- entry <- file/buffer |
| `ui/panel.lua`, `renderer.lua` | panel buffers and the component render tree |
| `job.lua` | `vim.system()` wrapper: line streaming, retries, fail conditions, logging |
| `async.lua` | diffview's async API, a thin layer over `vim.async` |

## Conventions

**Custom OOP** (`oop.lua`). `oop.create_class("Name", Super)`, instances via
`Class({...})` calling `:init()`, `self:super(opt)` for the parent
constructor. Subclassing a lazily-accessed class needs `Super.__get()`.

**Lazy modules** (`lazy.lua`). `lazy.require("mod")` and
`lazy.access("mod", "Export")` return proxies that load on first index. This
is why most files have a block of `local X = lazy.access(...)` at the top
rather than plain `require`. Keep the pattern — eager requires at module scope
create load cycles.

**Async** (`async.lua`) is a thin layer over `vim.async`. Use it, not
`vim.async.run()` directly:
- `async.void(fn)` / `async.wrap(fn, nparams)` — calling the result starts a
  task *right away* and returns it; the caller may await it or not. In plain
  `vim.async`, a task created inside a task is attached to it and only starts
  at the parent's next checkpoint; the layer avoids that on purpose. This
  holds for foreign tasks too: `:checkhealth` runs each check in a
  `vim.async` task, and `health.lua` blocks on a job with `Job:sync()`.
- `await(x)` — `x` is a task or an object with `:await()` (`Job`, streams).
  Outside a task it blocks with `vim.wait`.
- `async.scheduler()` — yield only if the API is locked (fast event or
  `textlock`, read via FFI in `ffi.lua`); otherwise it returns at once. Plain
  `vim.schedule` would add an event-loop hop to every call.
- Inside tasks, `vim.async.sleep(ms)` and `vim.async.await(1, vim.schedule)`
  are used directly.

**Errors.** A failing task fails whoever awaits it. If nobody awaits it, the
error is reported with `vim.schedule` and a single traceback; the view stays
up.

## Performance invariants

The single most important fact about this codebase: **git process startup
dominates, not the queries**. `git version` — which does no work — costs
~6.5 ms with brew git. So the number of spawns matters far more than what any
one command asks for.

Consequences to preserve:

- **Never add a per-file git call.** `is_binary()` used to shell out to
  `git grep` once per side of every file opened; the verdict now comes from
  `--numstat`'s `-\t-` marker (tracked) or a NUL-byte scan of the file
  (untracked). Do not reintroduce that pattern.
- **`VCSAdapter:exec_sync()` blocks the UI thread** (`utils.job` ->
  `Job:sync()` -> `vim.wait`). It is fine during setup, never in a path that
  runs per file or per keystroke.
- Roughly 58 ms of the open is Neovim itself — buffer creation, treesitter
  attach, scheduler hops — and no git-side change reaches it.

## Verifying changes

Given the near-total absence of test coverage, prove behaviour is unchanged by
diffing observable state against the previous commit rather than eyeballing.

`scripts/verify/` does this. `fixture.sh` builds a deterministic repo,
`harness.lua` runs one headless scenario (open, refresh, file history
variants, staging, restore, conflicts, help, completion, ...) and dumps the
entries, panel lines + extmarks, every spawned process and all messages:

```sh
git archive HEAD~1 | tar -x -C /tmp/base          # the code to compare against
scripts/verify/run.sh base /tmp/base && scripts/verify/run.sh new
scripts/verify/cmp.sh base new                     # empty = no behaviour change
PLUGIN=/tmp/base scripts/verify/bench.sh base && scripts/verify/bench.sh new
```

Add a scenario when a change touches a path no scenario reaches. Patterns the
harness uses:

- **Entry list**: walk `view.files:iter()` and dump path/status/stats/binary.
- **Render output**: dump panel buffer lines plus every extmark
  (`nvim_buf_get_extmarks` with `details = true`) and compare.
- **Highlights**: compare `nvim_get_hl(0, {})` filtered to `Diffview*`.
  Serialize table values properly — `tostring` prints addresses and produces
  fake diffs.

Headless traps that will waste time otherwise:

- `:DiffviewClose` quits headless Neovim when the view is the last tab. Open a
  spare tab first, or use one process per sample.
- `vim.wait(ms, predicate)` inside a `-c` chunk gets aborted when the async
  chain throws, silently skipping the rest of that chunk. Write results from
  inside an autocmd or a `vim.defer_fn` instead.
- stderr interleaves unreliably under `--headless`; write to a file.
- Wrap `vim.uv.spawn` to count real processes. Wrapping `Job.start` misses
  nothing but also proves nothing if a cache can bypass it.
