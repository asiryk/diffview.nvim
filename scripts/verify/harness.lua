-- Headless verification harness for diffview.nvim.
-- env: DV_PLUGIN (plugin root), DV_REPO (cwd), DV_SCEN (scenario), DV_OUT (dump file), DV_TIME (timing file)
local uv = vim.uv
local api = vim.api
local OUT, TIME, SCEN = vim.env.DV_OUT, vim.env.DV_TIME, vim.env.DV_SCEN

vim.opt.rtp:prepend(vim.env.DV_PLUGIN)
vim.cmd("runtime plugin/diffview.lua")
-- The worktree watcher reacts to the scenarios' own writes with timing-dependent
-- refreshes; only its own scenario turns it on (DV_WATCH=1 forces it everywhere).
require("diffview").setup({
  use_icons = false, watch_index = false,
  watch_worktree = SCEN == "worktree_watch" or vim.env.DV_WATCH == "1",
})
vim.o.swapfile = false
vim.o.shortmess = vim.o.shortmess .. "F"
vim.o.columns, vim.o.lines = 200, 60

-- spawn accounting
_G.__trace, _G.__t0 = {}, uv.hrtime()
local spawns, exits, live = {}, 0, 0
local last_activity = uv.hrtime()
local orig_spawn = uv.spawn
uv.spawn = function(cmd, opts, on_exit)
  local args = vim.deepcopy(opts.args or {})
  spawns[#spawns + 1] = cmd .. " " .. table.concat(args, " ")
  local idx = #spawns
  if vim.env.DV_TRACE then _G.__trace[("%02d spawn %s"):format(idx, args[1] == "-P" and args[5] or args[#args > 2 and 3 or 1] or "")] = (uv.hrtime() - _G.__t0) / 1e6 end
  live = live + 1
  last_activity = uv.hrtime()
  return orig_spawn(cmd, opts, function(...)
    exits = exits + 1
    if vim.env.DV_TRACE then _G.__trace[("%02d exit"):format(idx)] = (uv.hrtime() - _G.__t0) / 1e6 end
    live = live - 1
    last_activity = uv.hrtime()
    if on_exit then return on_exit(...) end
  end)
end

local notes = {}
local orig_notify = vim.notify
vim.notify = function(msg, lvl, o)
  notes[#notes + 1] = { msg = tostring(msg), lvl = lvl }
end

local t0 = uv.hrtime()
local timings = {}
local function mark(name)
  if not timings[name] then timings[name] = (uv.hrtime() - t0) / 1e6 end
end

api.nvim_create_autocmd("User", {
  pattern = "DiffviewDiffBufWinEnter",
  callback = function() timings.last_bufwinenter = (uv.hrtime() - t0) / 1e6; last_activity = uv.hrtime() end,
})

local out = {}
local function put(k, v) out[#out + 1] = { k, v } end

local function lib() return require("diffview.lib") end
local function view() return lib().get_current_view() end

local function ns_names()
  local m = {}
  for name, id in pairs(api.nvim_get_namespaces()) do m[id] = name end
  return m
end

local function dump_buf(bufnr)
  if not bufnr or not api.nvim_buf_is_valid(bufnr) then return "invalid" end
  local names = ns_names()
  local marks = {}
  for _, m in ipairs(api.nvim_buf_get_extmarks(bufnr, -1, 0, -1, { details = true })) do
    local d = m[4]
    d.ns_id = names[d.ns_id] or ("ns?" .. tostring(d.ns_id))
    marks[#marks + 1] = { m[2], m[3], d }
  end
  table.sort(marks, function(a, b)
    return vim.inspect(a) < vim.inspect(b)
  end)
  return { lines = api.nvim_buf_get_lines(bufnr, 0, -1, false), marks = marks }
end

local function rev_str(rev)
  if not rev then return nil end
  return tostring(rev.type) .. ":" .. tostring(rev.commit or rev.stage or "")
end

local function dump_entry(e, with_buf)
  local wins = {}
  if e.layout then
    for _, w in ipairs(e.layout.windows) do
      local f = w.file
      if f then
        wins[#wins + 1] = {
          path = f.path, rev = rev_str(f.rev), binary = f.binary, nulled = f.nulled,
          bufnr = with_buf and f.bufnr or nil,
        }
      end
    end
  end
  return {
    path = e.path, oldpath = e.oldpath, status = e.status, stats = e.stats, kind = e.kind,
    layout = e.layout and e.layout.class.__name, wins = wins,
  }
end

local function dump_diffview(with_buf)
  local v = view()
  local sections = {}
  for _, name in ipairs({ "conflicting", "working", "staged" }) do
    local list = {}
    for _, e in ipairs(v.files[name]) do list[#list + 1] = dump_entry(e, with_buf) end
    sections[name] = list
  end
  put("entries", sections)
  put("panel", dump_buf(v.panel.bufid))
  put("cur_file", v.panel.cur_file and v.panel.cur_file.path)
end

local function dump_history()
  local v = view()
  local entries = {}
  for _, le in ipairs(v.panel.entries or {}) do
    local files = {}
    for _, f in ipairs(le.files) do files[#files + 1] = dump_entry(f) end
    entries[#entries + 1] = {
      hash = le.commit.hash, subject = le.commit.subject, status = le.status, stats = le.stats,
      single_file = le.single_file, nulled = le.nulled, files = files,
    }
  end
  put("history", entries)
  put("panel", dump_buf(v.panel.bufid))
end

local function git(args)
  local r = vim.system(vim.list_extend({ "git" }, args), { cwd = vim.env.DV_REPO }):wait()
  return r.stdout
end

local function finish()
  timings.total = (uv.hrtime() - t0) / 1e6
  for k, v in pairs(_G.__trace) do timings[k] = v end
  put("spawn_count", #spawns)
  put("spawns", spawns)
  put("exits", exits)
  put("live", live)
  put("notes", notes)
  local msgs = api.nvim_exec2("messages", { output = true }).output
  put("messages", msgs)
  put("errmsg", vim.v.errmsg)
  local f = assert(io.open(OUT, "w"))
  for _, kv in ipairs(out) do f:write("== ", kv[1], "\n", vim.inspect(kv[2]), "\n") end
  f:close()
  if TIME then
    local tf = assert(io.open(TIME, "w"))
    tf:write(vim.inspect(timings), "\n")
    tf:close()
  end
  vim.cmd("qa!")
end

-- Wait until pred() holds and there has been no process activity for `quiet` ms.
local function settle(pred, cb, quiet, timeout)
  quiet = quiet or 400
  local start = uv.hrtime()
  local timer = uv.new_timer()
  timer:start(20, 20, vim.schedule_wrap(function()
    local now = uv.hrtime()
    local ok = pcall(pred) and pred()
    if (ok and live == 0 and (now - last_activity) / 1e6 > quiet) or (now - start) / 1e6 > (timeout or 15000) then
      timer:stop(); timer:close()
      if not ok then put("settle_timeout", true) end
      cb()
    end
  end))
end

local function diff_ready()
  local v = view()
  return v and v.ready and v.files and timings.files_updated ~= nil
end

local function hook_files_updated()
  local v = view()
  v.emitter:on("files_updated", function() mark("files_updated"); last_activity = uv.hrtime() end)
end

local function open_diff(args, cb)
  t0 = uv.hrtime()
  vim.cmd("DiffviewOpen " .. (args or ""))
  hook_files_updated()
  settle(diff_ready, cb)
end

-- Record the exact time the file history panel finishes its update.
local function hook_history()
  local FHP = require("diffview.scene.views.file_history.file_history_panel").FileHistoryPanel
  local orig = FHP.update_entries
  FHP.update_entries = function(self, cb)
    return orig(self, function(...) mark("history_done"); last_activity = uv.hrtime(); if cb then return cb(...) end end)
  end
end

local function history_ready()
  local v = view()
  if v and v.panel and v.panel.updating == false and v.panel.entries and #v.panel.entries > 0 then
    return timings.history_done ~= nil
  end
  return false
end

local scen = {}

function scen.open()
  open_diff("", function() dump_diffview(); finish() end)
end

function scen.range()
  open_diff("HEAD~3..HEAD", function() dump_diffview(); finish() end)
end

function scen.refresh()
  open_diff("", function()
    local before = {}
    for _, e in view().files:iter() do before[e.path] = dump_entry(e, true) end
    -- mutate the repo
    vim.fn.writefile({ "added later" }, vim.env.DV_REPO .. "/later.txt")
    vim.fn.delete(vim.env.DV_REPO .. "/new.txt")
    vim.fn.writefile({ "local x = 2" }, vim.env.DV_REPO .. "/dir/c.lua")
    git({ "mv", "a.txt", "a_moved.txt" })
    git({ "add", "dir/c.lua", "later.txt" })
    git({ "reset", "-q", "--", "renamed.txt", "rename_me.txt" })
    timings.files_updated = nil
    vim.cmd("DiffviewRefresh")
    settle(diff_ready, function()
      dump_diffview()
      local reuse = {}
      for _, e in view().files:iter() do
        local b = before[e.path]
        if b then
          local same = true
          for i, w in ipairs(dump_entry(e, true).wins) do
            if not b.wins[i] or b.wins[i].bufnr ~= w.bufnr then same = false end
          end
          reuse[e.path] = same
        end
      end
      put("buffer_reuse", reuse)
      finish()
    end)
  end)
end

-- Files deleted outside nvim (e.g. by an agent), noticed only by :checktime.
-- FileChangedShellPost must refresh the list: no DiffviewRefresh here.
function scen.deleted_outside()
  open_diff("", function()
    local v = view()
    local function visit(path, cb)
      local target
      for _, e in v.files:iter() do if e.path == path then target = e end end
      v:set_file(target)
      settle(function() return v.cur_entry == target end, cb)
    end
    visit("a.txt", function()
      visit("new.txt", function()
        vim.fn.delete(vim.env.DV_REPO .. "/a.txt")
        vim.fn.delete(vim.env.DV_REPO .. "/new.txt")
        timings.files_updated = nil
        vim.cmd("silent! checktime")
        settle(diff_ready, function() dump_diffview(); finish() end, nil, 3000)
      end)
    end)
  end)
end

-- Outside changes to files never opened in a buffer, with no :checktime: only
-- the worktree watcher can see them.
function scen.worktree_watch()
  open_diff("", function()
    local repo = vim.env.DV_REPO
    put("watching", view().worktree_watcher ~= nil)
    timings.files_updated = nil
    vim.fn.delete(repo .. "/new.txt")                     -- untracked, never opened
    vim.fn.writefile({ "edited outside" }, repo .. "/dir/sub/e.md") -- clean tracked file
    vim.fn.writefile({ "created outside" }, repo .. "/created.txt")
    settle(function()
      return timings.files_updated ~= nil
    end, function() dump_diffview(); finish() end, 600, 5000)
  end)
end

function scen.history()
  hook_history()
  t0 = uv.hrtime(); _G.__t0 = t0
  vim.cmd("DiffviewFileHistory")
  settle(history_ready, function() dump_history(); finish() end)
end

function scen.history_file()
  hook_history()
  t0 = uv.hrtime()
  vim.cmd("DiffviewFileHistory a.txt")
  settle(history_ready, function() dump_history(); finish() end)
end

function scen.history_follow()
  hook_history()
  t0 = uv.hrtime()
  vim.cmd("DiffviewFileHistory --follow dir/sub/e.md")
  settle(history_ready, function() dump_history(); finish() end)
end

function scen.history_range()
  hook_history()
  t0 = uv.hrtime()
  vim.cmd("DiffviewFileHistory --range=HEAD~4..HEAD~1 dir")
  settle(history_ready, function() dump_history(); finish() end)
end

-- Kill file history mid-stream (run in a big repo).
function scen.kill()
  vim.cmd("tabnew")
  hook_history()
  t0 = uv.hrtime()
  vim.cmd("DiffviewFileHistory")
  vim.defer_fn(function()
    put("spawn_live_at_close", live)
    vim.cmd("DiffviewClose")
    vim.defer_fn(function()
      put("tabs", #api.nvim_list_tabpages())
      finish()
    end, 2500)
  end, 60)
end

-- Close the diff view while the first update is still running.
function scen.close_early()
  vim.cmd("tabnew")
  vim.cmd("DiffviewOpen")
  vim.defer_fn(function()
    vim.cmd("DiffviewClose")
    vim.defer_fn(function()
      put("tabs", #api.nvim_list_tabpages())
      finish()
    end, 1500)
  end, 5)
end

-- Edit the index buffer of a staged file and write it.
function scen.stage_write()
  open_diff("", function()
    local v = view()
    local target
    for _, e in ipairs(v.files.staged) do if e.path == "b.txt" then target = e end end
    v:set_file(target)
    settle(function() local b = v.cur_layout.b; return v.cur_entry == target and b.file and b.file.bufnr and b.id and api.nvim_win_is_valid(b.id) and api.nvim_win_get_buf(b.id) == b.file.bufnr end, function()
      local win = v.cur_layout.b.id
      api.nvim_set_current_win(win)
      local buf = api.nvim_win_get_buf(win)
      put("index_buf_name", api.nvim_buf_get_name(buf):gsub("^.-/%.git/", ".git/"))
      api.nvim_buf_set_lines(buf, -1, -1, false, { "written from index buffer" })
      vim.cmd("silent write")
      settle(function() return true end, function()
        put("index_after", git({ "show", ":b.txt" }))
        put("status_after", git({ "status", "--short" }))
        dump_diffview()
        finish()
      end, 600)
    end)
  end)
end

-- Stage / unstage via actions.
function scen.actions()
  open_diff("", function()
    local actions = require("diffview.actions")
    local v = view()
    local target
    for _, e in ipairs(v.files.working) do if e.path == "a.txt" then target = e end end
    v:set_file(target)
    settle(function() local b = v.cur_layout.b; return v.cur_entry == target and b.file and b.file.bufnr and b.id and api.nvim_win_is_valid(b.id) and api.nvim_win_get_buf(b.id) == b.file.bufnr end, function()
    api.nvim_set_current_win(v.cur_layout.b.id)
    actions.toggle_stage_entry()
    settle(function() return true end, function()
      put("after_toggle", git({ "status", "--short" }))
      actions.stage_all()
      settle(function() return true end, function()
        put("after_stage_all", git({ "status", "--short" }))
        actions.unstage_all()
        settle(function() return true end, function()
          put("after_unstage_all", git({ "status", "--short" }))
          dump_diffview()
          finish()
        end, 600)
      end, 600)
    end, 600)
    end)
  end)
end


-- Path args relative to a subdirectory cwd.
function scen.open_paths()
  vim.cmd("cd dir")
  open_diff("-- c.lua sub ../b.txt", function() dump_diffview(); put("cwd", vim.fn.getcwd():gsub(".*/repo", "repo")); finish() end)
end

function scen.selected()
  open_diff("--selected-file=b.txt", function() dump_diffview(); finish() end)
end

-- Line-range history from a file buffer.
function scen.history_L()
  vim.cmd("edit a.txt")
  hook_history()
  t0 = uv.hrtime()
  vim.cmd("2,4DiffviewFileHistory")
  settle(history_ready, function() dump_history(); finish() end)
end

-- Restore an untracked file (deletes it) and a tracked file.
function scen.restore()
  open_diff("", function()
    local actions = require("diffview.actions")
    local v = view()
    local function pick(path)
      for _, e in ipairs(v.files.working) do if e.path == path then return e end end
    end
    local target = pick("new.txt")
    v:set_file(target)
    settle(function() local b = v.cur_layout.b; return v.cur_entry == target and b.id and api.nvim_win_is_valid(b.id) end, function()
      api.nvim_set_current_win(v.cur_layout.b.id)
      actions.restore_entry()
      settle(function() return true end, function()
        put("new_exists", vim.uv.fs_stat(vim.env.DV_REPO .. "/new.txt") ~= nil)
        local t2 = pick("a.txt")
        v:set_file(t2)
        settle(function() local b = v.cur_layout.b; return v.cur_entry == t2 and b.id and api.nvim_win_is_valid(b.id) end, function()
          api.nvim_set_current_win(v.cur_layout.b.id)
          actions.restore_entry()
          settle(function() return true end, function()
            put("status_after", git({ "status", "--short" }))
            dump_diffview()
            finish()
          end, 600)
        end)
      end, 600)
    end)
  end)
end


local function cur_buf_dump() return dump_buf(api.nvim_get_current_buf()) end

function scen.help()
  open_diff("", function()
    require("diffview.actions").help({ "view", "file_panel" })()
    vim.defer_fn(function()
      local d = cur_buf_dump(); table.sort(d.lines); d.marks = #d.marks
      put("help", d)
      finish()
    end, 300)
  end)
end

function scen.complete()
  put("open", vim.fn.getcompletion("DiffviewOpen ", "cmdline"))
  put("open_flags", vim.fn.getcompletion("DiffviewOpen --", "cmdline"))
  put("history_flags", vim.fn.getcompletion("DiffviewFileHistory --", "cmdline"))
  put("history_paths", vim.fn.getcompletion("DiffviewFileHistory di", "cmdline"))
  settle(function() return true end, finish)
end

function scen.options()
  hook_history()
  t0 = uv.hrtime()
  vim.cmd("DiffviewFileHistory a.txt")
  settle(history_ready, function()
    require("diffview.actions").options()
    vim.defer_fn(function()
      put("options", cur_buf_dump())
      finish()
    end, 300)
  end)
end

function scen.config()
  -- log_options lost its per-VCS `git` level; support both shapes so older
  -- checkouts stay comparable.
  local per_vcs = require("diffview.config").defaults.file_history_panel.log_options.git ~= nil
  local single = { max_count = 7 }
  require("diffview").setup({
    use_icons = false, watch_index = false,
    keymaps = { view = { { "n", "Q", "<cmd>DiffviewClose<cr>", { desc = "close it" } } } },
    file_history_panel = {
      log_options = per_vcs and { git = { single_file = single } } or { single_file = single },
    },
  })
  local c = require("diffview.config").get_config()
  local lo = c.file_history_panel.log_options
  put("view_q", vim.tbl_filter(function(m) return m[2] == "Q" end, c.keymaps.view))
  put("n_view_maps", #c.keymaps.view)
  put("log_single", (per_vcs and lo.git or lo).single_file)
  settle(function() return true end, finish)
end

function scen.conflict()
  vim.env.GIT_AUTHOR_DATE = "2024-02-01T00:00:00Z"; vim.env.GIT_COMMITTER_DATE = "2024-02-01T00:00:00Z"
  for _, a in ipairs({ { "stash", "-u" }, { "checkout", "-q", "-b", "other", "HEAD~1" } }) do git(a) end
  vim.fn.writefile({ "other side" }, vim.env.DV_REPO .. "/a.txt", "a")
  git({ "commit", "-qam", "other" }); git({ "checkout", "-q", "main" })
  vim.fn.writefile({ "main side" }, vim.env.DV_REPO .. "/a.txt", "a")
  git({ "commit", "-qam", "main" }); git({ "merge", "other" })
  open_diff("", function()
    local actions = require("diffview.actions")
    local v = view()
    api.nvim_set_current_win(v.cur_layout:get_main_win().id)
    actions.next_conflict()
    put("cursor_after_next", api.nvim_win_get_cursor(0))
    actions.prev_conflict()
    put("cursor_after_prev", api.nvim_win_get_cursor(0))
    actions.conflict_choose("ours")
    put("main_lines", api.nvim_buf_get_lines(0, 0, -1, false))
    dump_diffview()
    finish()
  end)
end


function scen.autocmd_error()
  local n = 0
  api.nvim_create_autocmd("User", {
    pattern = "DiffviewDiffBufWinEnter",
    callback = function() n = n + 1; if n == 1 then error("boom from user autocmd") end end,
  })
  t0 = uv.hrtime()
  local ok, err = pcall(vim.cmd, "DiffviewOpen")
  put("cmd_ok", ok)
  put("cmd_err", err and tostring(err):match("boom from user autocmd") or err)
  vim.defer_fn(function()
    local v = view()
    put("view_alive", v ~= nil)
    put("n_files", v and v.files and v.files:len())
    put("errmsg_has_boom", vim.v.errmsg:find("boom", 1, true) ~= nil)
    finish()
  end, 1500)
end

-- :checkhealth runs each check in a vim.async task. Diffview's tasks must not
-- attach to it: health.lua blocks on a git job via Job:sync().
function scen.health()
  vim.cmd("checkhealth diffview")
  local buf = api.nvim_get_current_buf()
  local function lines()
    return vim.tbl_filter(function(l) return l ~= "" and not l:match("^=+$") end,
      api.nvim_buf_get_lines(buf, 0, -1, false))
  end
  settle(function()
    local l = lines()
    return l[#l] and not l[#l]:match("^Checking VCS tools") and table.concat(l, "\n"):find("Checking VCS tools", 1, true)
  end, function()
    put("lines", vim.tbl_map(function(l) return (l:gsub("%(%d+%.%d+[%.%d]*%)", "(VERSION)")) end, lines()))
    finish()
  end, 200, 5000)
end

vim.schedule(function()
  local ok, err = pcall(scen[SCEN])
  if not ok then put("scenario_error", err); finish() end
end)
