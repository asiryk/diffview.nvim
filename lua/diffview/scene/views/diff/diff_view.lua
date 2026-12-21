local async = require("diffview.async")
local lazy = require("diffview.lazy")
local oop = require("diffview.oop")

local CommitLogPanel = lazy.access("diffview.ui.panels.commit_log_panel", "CommitLogPanel") ---@type CommitLogPanel|LazyModule
local EventName = lazy.access("diffview.events", "EventName") ---@type EventName|LazyModule
local FileDict = lazy.access("diffview.vcs.file_dict", "FileDict") ---@type FileDict|LazyModule
local FileEntry = lazy.access("diffview.scene.file_entry", "FileEntry") ---@type FileEntry|LazyModule
local FilePanel = lazy.access("diffview.scene.views.diff.file_panel", "FilePanel") ---@type FilePanel|LazyModule
local RevType = lazy.access("diffview.vcs.rev", "RevType") ---@type RevType|LazyModule
local StandardView = lazy.access("diffview.scene.views.standard.standard_view", "StandardView") ---@type StandardView|LazyModule
local config = lazy.require("diffview.config") ---@module "diffview.config"
local debounce = lazy.require("diffview.debounce") ---@module "diffview.debounce"
local utils = lazy.require("diffview.utils") ---@module "diffview.utils"
local vcs_utils = lazy.require("diffview.vcs.utils") ---@module "diffview.vcs.utils"
local GitAdapter = lazy.access("diffview.vcs.adapters.git", "GitAdapter") ---@type GitAdapter|LazyModule

local api = vim.api
local await = async.await
local fmt = string.format

local M = {}

---@class DiffViewOptions
---@field show_untracked? boolean
---@field selected_file? string Path to the preferred initially selected file.

---@class DiffView : StandardView
---@operator call : DiffView
---@field adapter VCSAdapter
---@field rev_arg string
---@field path_args string[]
---@field left Rev
---@field right Rev
---@field options DiffViewOptions
---@field panel FilePanel
---@field commit_log_panel CommitLogPanel
---@field files FileDict
---@field file_idx integer
---@field merge_ctx? vcs.MergeContext
---@field initialized boolean
---@field valid boolean
---@field watcher uv_fs_poll_t # UV fs poll handle.
---@field worktree_watcher? uv_fs_event_t # Recursive watcher on the working tree.
---@field worktree_debounce? ManagedFn
---@field update_started_at? number # Wall-clock start of the last update's git queries.
local DiffView = oop.create_class("DiffView", StandardView.__get())

---DiffView constructor
function DiffView:init(opt)
  self.valid = false
  self.files = FileDict()
  self.adapter = opt.adapter
  self.path_args = opt.path_args
  self.rev_arg = opt.rev_arg
  self.left = opt.left
  self.right = opt.right
  self.initialized = false
  self.options = opt.options or {}
  self.options.selected_file = self.options.selected_file
    and vim.fs.relpath(self.adapter.ctx.toplevel, self.options.selected_file)

  self:super({
    panel = FilePanel(
      self.adapter,
      self.files,
      self.path_args,
      self.rev_arg or self.adapter:rev_to_pretty_string(self.left, self.right)
    ),
  })

  self.attached_bufs = {}
  self.emitter:on("file_open_post", function(...) return self:file_open_post(...) end)
  self.valid = true
end

function DiffView:post_open()
  vim.cmd("redraw")

  self.commit_log_panel = CommitLogPanel(self.adapter, {
    name = fmt("diffview://%s/log/%d/%s", self.adapter.ctx.dir, self.tabpage, "commit_log"),
  })

  if config.get_config().watch_index and self.adapter:instanceof(GitAdapter.__get()) then
    self.watcher = vim.uv.new_fs_poll()
    self.watcher:start(
      self.adapter.ctx.dir .. "/index",
      1000,
      ---@diagnostic disable-next-line: unused-local
      vim.schedule_wrap(function(err, prev, cur)
        if not err then
          if self:is_cur_tabpage() then
            self:update_files()
          end
        end
      end)
    )
  end

  if config.get_config().watch_worktree and self.adapter:has_local(self.left, self.right) then
    self:watch_worktree()
  end

  self:init_event_listeners()

  vim.schedule(function()
    self:file_safeguard()
    if self.files:len() == 0 then
      self:update_files()
    end
    self.ready = true
  end)
end

---Refresh when anything in the working tree changes outside nvim. Without it
---only files loaded in a buffer are noticed (FileChangedShellPost). On Linux
---libuv ignores `recursive` and only the top-level directory is watched.
function DiffView:watch_worktree()
  local uv = vim.uv
  local handle = uv.new_fs_event()
  if not handle then return end
  local toplevel = self.adapter.ctx.toplevel

  ---@return number? # ctime in seconds
  local function ctime(path)
    local st = uv.fs_stat(path)
    return st and st.ctime.sec + st.ctime.nsec * 1e-9
  end

  -- Latest ctime among changed paths since the last refresh. A deletion leaves
  -- no file to stat, but it changes the parent dir's ctime.
  local changed_at

  self.worktree_debounce = debounce.debounce_trailing(200, false, vim.schedule_wrap(function()
    local t = changed_at
    changed_at = nil
    if self.closing or not self:is_cur_tabpage() then return end
    -- A refresh that started after every change already saw them all: our own
    -- writes (:w, restore) and :DiffviewRefresh would otherwise refresh twice.
    if self.update_started_at and t < self.update_started_at then return end
    self:update_files()
  end))

  local ok = handle:start(toplevel, { recursive = true }, function(err, filename)
    if err or not filename then return end
    -- The git dir is covered by the index watcher, and churns on every git call.
    if filename == ".git" or filename:find("^%.git/") or filename:find("/%.git/") then return end
    local abs = toplevel .. "/" .. filename
    local t = math.max(ctime(abs) or 0, ctime(vim.fs.dirname(abs)) or 0)
    changed_at = math.max(changed_at or 0, t == 0 and math.huge or t)
    self.worktree_debounce()
  end)

  if ok then
    self.worktree_watcher = handle
  else
    handle:close()
    self.worktree_debounce:close()
    self.worktree_debounce = nil
  end
end

---@param e Event
---@param new_entry FileEntry
---@param old_entry FileEntry
---@diagnostic disable-next-line: unused-local
function DiffView:file_open_post(e, new_entry, old_entry)
  if new_entry.layout:is_nulled() then return end
  if new_entry.kind == "conflicting" then
    local file = new_entry.layout:get_main_win().file

    local count_conflicts = vim.schedule_wrap(function()
      local conflicts = vcs_utils.parse_conflicts(api.nvim_buf_get_lines(file.bufnr, 0, -1, false))

      new_entry.stats = new_entry.stats or {}
      new_entry.stats.conflicts = #conflicts

      self.panel:render()
      self.panel:redraw()
    end)

    count_conflicts()

    if file.bufnr and not self.attached_bufs[file.bufnr] then
      self.attached_bufs[file.bufnr] = true

      local work = debounce.throttle_trailing(
        1000,
        true,
        vim.schedule_wrap(function()
          if not self:is_cur_tabpage() or self.cur_entry ~= new_entry then
            self.attached_bufs[file.bufnr] = false
            return
          end

          count_conflicts()
        end)
      )

      api.nvim_create_autocmd(
        { "TextChanged", "TextChangedI" },
        {
          buf = file.bufnr,
          callback = function()
            if not self.attached_bufs[file.bufnr] then
              work:close()
              return true
            end

            work()
          end,
        }
      )
    end
  end
end

---@override
function DiffView:close()
  if not self.closing then
    self.closing = true

    if self.watcher then
      self.watcher:stop()
      self.watcher:close()
    end

    if self.worktree_watcher then
      self.worktree_watcher:stop()
      self.worktree_watcher:close()
      self.worktree_debounce:close()
    end

    for _, file in self.files:iter() do
      file:destroy()
    end

    self.commit_log_panel:destroy()
    DiffView.super_class.close(self)
  end
end

---@private
---@param self DiffView
---@param file FileEntry
DiffView._set_file = async.void(function(self, file)
  self.panel:render()
  self.panel:redraw()
  vim.cmd("redraw")

  self.cur_layout:detach_files()
  local cur_entry = self.cur_entry
  self.emitter:emit("file_open_pre", file, cur_entry)
  self.nulled = false

  await(self:use_entry(file))

  self.emitter:emit("file_open_post", file, cur_entry)

  if not self.cur_entry.opened then
    self.cur_entry.opened = true
    DiffviewGlobal.emitter:emit("file_open_new", file)
  end
end)

---Open the next file.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
---@return FileEntry?
function DiffView:next_file(highlight)
  self:ensure_layout()

  if self:file_safeguard() then return end

  if self.files:len() > 1 or self.nulled then
    local cur = self.panel:next_file()

    if cur then
      if highlight or not self.panel:is_focused() then
        self.panel:highlight_file(cur)
      end

      self:_set_file(cur)

      return cur
    end
  end
end

---Open the previous file.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
---@return FileEntry?
function DiffView:prev_file(highlight)
  self:ensure_layout()

  if self:file_safeguard() then return end

  if self.files:len() > 1 or self.nulled then
    local cur = self.panel:prev_file()

    if cur then
      if highlight or not self.panel:is_focused() then
        self.panel:highlight_file(cur)
      end

      self:_set_file(cur)

      return cur
    end
  end
end

---Set the active file.
---@param self DiffView
---@param file FileEntry
---@param focus? boolean Bring focus to the diff buffers.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
DiffView.set_file = async.void(function(self, file, focus, highlight)
  ---@diagnostic disable: invisible
  self:ensure_layout()

  if self:file_safeguard() or not file then return end

  for _, f in self.files:iter() do
    if f == file then
      self.panel:set_cur_file(file)

      if highlight or not self.panel:is_focused() then
        self.panel:highlight_file(file)
      end

      await(self:_set_file(file))

      if focus then
        api.nvim_set_current_win(self.cur_layout:get_main_win().id)
      end
    end
  end
  ---@diagnostic enable: invisible
end)

---Set the active file.
---@param self DiffView
---@param path string
---@param focus? boolean Bring focus to the diff buffers.
---@param highlight? boolean Bring the cursor to the file entry in the panel.
DiffView.set_file_by_path = async.void(function(self, path, focus, highlight)
  ---@type FileEntry
  for _, file in self.files:iter() do
    if file.path == path then
      await(self:set_file(file, focus, highlight))
      return
    end
  end
end)

---Get an updated list of files.
---@param self DiffView
---@param callback fun(err?: string[], files: FileDict)
DiffView.get_updated_files = async.wrap(function(self, callback)
  vcs_utils.diff_file_list(
    self.adapter,
    self.left,
    self.right,
    self.path_args,
    self.options,
    {
      default_layout = DiffView.get_default_layout(),
      merge_layout = DiffView.get_default_merge_layout(),
    },
    callback
  )
end)

---Update the file list, including stats and status for all files.
DiffView.update_files = debounce.debounce_trailing(
  100,
  true,
  ---@param self DiffView
  ---@param callback fun(err?: string[])
  async.wrap(function(self, callback)
    async.scheduler()

    -- Never update unless the view is in focus
    if self.tabpage ~= api.nvim_get_current_tabpage() then
      callback({ "The update was cancelled." })
      return
    end

    self:ensure_layout()

    -- If left is tracking HEAD and right is LOCAL: Update HEAD rev.
    local new_head
    if self.left.track_head and self.right.type == RevType.LOCAL then
      new_head = self.adapter:head_rev()
      if new_head and self.left.commit ~= new_head.commit then
        self.left = new_head
      else
        new_head = nil
      end
    end

    local index_stat = vim.uv.fs_stat(self.adapter.ctx.dir .. "/index")

    ---@type string[]?, FileDict
    -- Wall clock, comparable with file ctimes (see watch_worktree()).
    local sec, usec = vim.uv.gettimeofday()
    self.update_started_at = sec + usec * 1e-6
    local err, new_files = await(self:get_updated_files())
    async.scheduler()

    if err then
      utils.err("Failed to update files in a diff view!", true)
      callback(err)
      return
    end

    -- Stop the update if the view is no longer in focus.
    if self.tabpage ~= api.nvim_get_current_tabpage() then
      callback({ "The update was cancelled." })
      return
    end

    local files = {
      { cur_files = self.files.conflicting, new_files = new_files.conflicting },
      { cur_files = self.files.working, new_files = new_files.working },
      { cur_files = self.files.staged, new_files = new_files.staged },
    }

    for _, v in ipairs(files) do
      -- Diff the old file list against the new one to find the cheapest way to
      -- morph one into the other. Entries in both lists keep their buffers.
      local ids, n, text = {}, 0, {}
      for i, list in ipairs({ v.cur_files, v.new_files }) do
        local lines = {}
        for _, e in ipairs(list) do
          local key = e.path .. "\0" .. tostring(e.oldpath)
          if not ids[key] then n = n + 1; ids[key] = tostring(n) end
          lines[#lines + 1] = ids[key] .. "\n"
        end
        text[i] = table.concat(lines)
      end

      local ai, bi = 1, 1

      ---Keep the current entry at `ai`, updating it from the new entry at `bi`.
      local function keep()
        local cur, new = v.cur_files[ai], v.new_files[bi]
        cur.stats = cur.stats and vim.tbl_extend("force", cur.stats, new.stats or {}) or new.stats
        cur.status = new.status
        cur:validate_stage_buffers(index_stat)
        if new_head then cur:update_heads(new_head) end
        ai, bi = ai + 1, bi + 1
      end

      local hunks = vim.text.diff(text[1], text[2], { result_type = "indices", algorithm = "minimal" })
      ---@cast hunks integer[][]
      for _, h in ipairs(hunks) do
        local count_a, start_b, count_b = h[2], h[3], h[4]
        while bi < (count_b > 0 and start_b or start_b + 1) do keep() end

        for j = 1, math.max(count_a, count_b) do
          if j <= count_a then
            if self.panel.cur_file == v.cur_files[ai] then
              local file_list = self.panel:ordered_file_list()
              if file_list[1] == self.panel.cur_file then
                self.panel:set_cur_file(nil)
              else
                self.panel:set_cur_file(self.panel:prev_file())
              end
            end

            table.remove(v.cur_files, ai):destroy()
          end

          if j <= count_b then
            table.insert(v.cur_files, ai, v.new_files[bi])
            ai, bi = ai + 1, bi + 1
          end
        end
      end

      while bi <= #v.new_files do keep() end
    end

    self.merge_ctx = next(new_files.conflicting) and self.adapter:get_merge_context() or nil

    if self.merge_ctx then
      for _, entry in ipairs(self.files.conflicting) do
        entry:update_merge_context(self.merge_ctx)
      end
    end

    FileEntry.update_index_stat(self.adapter, index_stat)
    self.files:update_file_trees()
    self.panel:update_components()
    self.panel:render()
    self.panel:redraw()
    self.panel:reconstrain_cursor()

    if utils.vec_indexof(self.panel:ordered_file_list(), self.panel.cur_file) == -1 then
      self.panel:set_cur_file(nil)
    end

    -- Set initially selected file
    if not self.initialized and self.options.selected_file then
      for _, file in self.files:iter() do
        if file.path == self.options.selected_file then
          self.panel:set_cur_file(file)
          break
        end
      end
    end
    self:set_file(self.panel.cur_file or self.panel:next_file(), false, not self.initialized)

    self.update_needed = false
    self.emitter:emit("files_updated", self.files)

    callback()
  end)
)

---Ensures there are files to load, and loads the null buffer otherwise.
---@return boolean
function DiffView:file_safeguard()
  if self.files:len() == 0 then
    local cur = self.panel.cur_file

    if cur then
      cur.layout:detach_files()
    end

    self.cur_layout:open_null()
    self.nulled = true

    return true
  end
  return false
end

function DiffView:on_files_staged(callback)
  self.emitter:on(EventName.FILES_STAGED, callback)
end

function DiffView:init_event_listeners()
  local listeners = require("diffview.scene.views.diff.listeners")(self)
  for event, callback in pairs(listeners) do
    self.emitter:on(event, callback)
  end
end

---Infer the current selected file. If the file panel is focused: return the
---file entry under the cursor. Otherwise return the file open in the view.
---Returns nil if no file is open in the view, or there is no entry under the
---cursor in the file panel.
---@param allow_dir? boolean Allow directory nodes from the file tree.
---@return (FileEntry|DirData)?
function DiffView:infer_cur_file(allow_dir)
  if self.panel:is_focused() then
    ---@type any
    local item = self.panel:get_item_at_cursor()
    if not item then return end
    if not allow_dir and type(item.collapsed) == "boolean" then return end

    return item
  else
    return self.panel.cur_file
  end
end

---Check whether or not the instantiation was successful.
---@return boolean
function DiffView:is_valid()
  return self.valid
end

M.DiffView = DiffView

return M
