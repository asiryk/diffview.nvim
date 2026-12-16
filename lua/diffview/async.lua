---Diffview's async API on top of `vim.async`.
---
---Diffview's tasks are fire-and-forget: calling an async function starts it
---right away and returns its task, which can be awaited or ignored. In
---`vim.async`, a task created inside another task is attached to it instead:
---it starts at the parent's next checkpoint and the parent waits for it. The
---helpers here keep diffview's semantics by starting every task top-level.
local ffi = require("diffview.ffi")
local oop = require("diffview.oop")

local M = {}

---Base class for objects that implement `await()` (jobs, streams).
---@class Waitable : diffview.Object
M.Waitable = oop.create_class("Waitable")

---@alias AsyncFunc (fun(...): vim.async.Task<any>)

local Task = getmetatable(vim.async.run(function() end))

---Tasks whose result someone awaited. Failures of the others are reported.
---@type table<vim.async.Task<any>, true>
local observed = setmetatable({}, { __mode = "k" })

---Coroutines of the tasks started here. vim.async has no public way to tell
---whether code runs in a task.
---@type table<thread, true>
local task_threads = setmetatable({}, { __mode = "k" })

local function in_task()
  return task_threads[coroutine.running()] ~= nil
end

local function task_body(func, ...)
  task_threads[coroutine.running()] = true
  return func(...)
end

---@param func function
---@param ... any
---@return vim.async.Task<any>
local function spawn(func, ...)
  local task
  if not select(2, coroutine.running()) then
    -- In a coroutine, vim.async.run() would attach the task to the running
    -- task: ours, or a foreign one such as a :checkhealth check. A task
    -- created from a fresh plain coroutine has no parent: it starts now.
    local ok, ret = coroutine.resume(coroutine.create(vim.async.run), task_body, func, ...)
    if not ok then error(ret, 0) end
    task = ret
  else
    task = vim.async.run(task_body, func, ...)
  end

  task:on_complete(function(err)
    if err == nil or err == "closed" then return end
    vim.schedule(function()
      if not observed[task] then error(task:traceback(err), 0) end
    end)
  end)

  return task
end

---Create an async function from a function with no callback.
---@param func function
---@return AsyncFunc
function M.void(func)
  return function(...)
    return spawn(func, ...)
  end
end

---Create an async function from a function whose last parameter is a
---callback. The task returns the values passed to the callback. A callback
---given by the caller is still called.
---@param func function
---@param nparams? integer # The number of parameters. Required for non-Lua functions.
---@return AsyncFunc
function M.wrap(func, nparams)
  nparams = nparams or debug.getinfo(func, "u").nparams

  return function(...)
    local args = { n = select("#", ...), ... }

    return spawn(function()
      local user_cb, res, resume = args[nparams], nil, nil
      args[nparams] = function(...)
        res = { n = select("#", ...), ... }
        if resume then resume() end
      end

      func(unpack(args, 1, math.max(nparams, args.n)))
      if not res then vim.async.await(function(cb) resume = cb end) end
      if user_cb then user_cb(unpack(res, 1, res.n)) end
      return unpack(res, 1, res.n)
    end)
  end
end

---Wait for a task or a `Waitable`. Blocks when called outside a task.
---@param x vim.async.Task<any>|Waitable
---@return any ...
function M.await(x)
  if getmetatable(x) ~= Task then return x:await() end
  observed[x] = true
  if in_task() then return vim.async.await(x) end
  return x:wait()
end

---Await in protected mode. `x` is a task or `Waitable`, or an async function
---to call with the remaining arguments.
---@return boolean ok
---@return any ... # Results, or the error.
function M.pawait(x, ...)
  if type(x) == "function" then x = x(...) end
  return pcall(M.await, x)
end

---Yield until the Neovim API can be called. Unlike `vim.schedule()`, this
---resumes right away when not in a fast event or a lock (see `ffi.lua`).
function M.scheduler()
  if ffi.nvim_is_locked() and in_task() then
    vim.async.await(1, vim.schedule)
  end
end

---Like `M.void()`, but calling the result waits for the task.
---@param func function
function M.sync_void(func)
  local afunc = M.void(func)
  return function(...) return M.await(afunc(...)) end
end

---Like `M.wrap()`, but calling the result waits for the task.
---@param func function
---@param nparams? integer
function M.sync_wrap(func, nparams)
  local afunc = M.wrap(func, nparams)
  return function(...) return M.await(afunc(...)) end
end

return M
