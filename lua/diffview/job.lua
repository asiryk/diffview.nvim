local async = require("diffview.async")
local oop = require("diffview.oop")

local await = async.await
local fmt = string.format
local logger = DiffviewGlobal.logger

local M = {}

---@alias diffview.Job.OnOutCallback fun(err?: string, line: string, j: diffview.Job)
---@alias diffview.Job.OnExitCallback fun(j: diffview.Job, success: boolean, err?: string)
---@alias diffview.Job.FailCond fun(j: diffview.Job): boolean, string?

---A `vim.system()` process with line-split output, retries and logging.
---@class diffview.Job : Waitable
---@operator call: diffview.Job
---@field command string
---@field args string[]
---@field cwd string
---@field retry integer
---@field check_status diffview.Job.FailCond
---@field log_opt Logger.log_job.Opt
---@field writer? string|string[] Written to stdin, one line per item.
---@field on_stdout? diffview.Job.OnOutCallback Streams stdout line by line.
---@field stdout string[]
---@field stderr string[]
---@field code integer
---@field handle? vim.SystemObj
---@field on_exit_listeners diffview.Job.OnExitCallback[]
---@field _started boolean
---@field _done boolean
---@field _retry_count integer
local Job = oop.create_class("Job", async.Waitable)

---Predefined fail conditions.
Job.FAIL_COND = {
  ---Fail on all non-zero exit codes.
  ---@param j diffview.Job
  non_zero = function(j)
    return j.code == 0, fmt("Job exited with a non-zero exit code: %d", j.code)
  end,
  ---Fail if there's no data in stdout.
  ---@param j diffview.Job
  on_empty = function(j)
    local n = #j.stdout
    if n == 0 or (n == 1 and j.stdout[1] == "") then
      return false, fmt("Job expected output, but returned nothing! Code: %d", j.code)
    end
    return true
  end,
}

function Job:init(opt)
  self.command = opt.command
  self.args = opt.args
  self.cwd = opt.cwd
  self.retry = opt.retry or 0
  self.writer = opt.writer
  self.on_stdout = opt.on_stdout
  self.check_status = opt.fail_cond or Job.FAIL_COND.non_zero
  self.on_exit_listeners = { opt.on_exit }
  self.stdout, self.stderr = {}, {}
  self._started = false
  self._done = false
  self._retry_count = 0
  self.log_opt = vim.tbl_extend("keep", opt.log_opt or {}, {
    func = "debug",
    no_stdout = true,
    debuginfo = debug.getinfo(3, "Sl"),
  })
end

---@param data string
---@return string[]
local function split_lines(data)
  if data == "" then return {} end
  local ret = vim.split(data, "\r?\n")
  if data:sub(-1) == "\n" then ret[#ret] = nil end
  return ret
end

---@private
---@return fun(err?: string, data?: string)
function Job:line_reader()
  local partial = ""
  local function emit(line)
    self.stdout[#self.stdout + 1] = line
    self.on_stdout(nil, line, self)
  end

  return function(err, data)
    if err then logger:error("[Job:line_reader()] " .. err) end
    if data then
      local lines = vim.split(partial .. data, "\r?\n")
      partial = table.remove(lines)
      for _, line in ipairs(lines) do emit(line) end
    elseif partial ~= "" then
      emit(partial)
    end
  end
end

---@param self diffview.Job
---@param callback fun(success: boolean, err?: string)
Job.start = async.wrap(function(self, callback)
  self.stdout, self.stderr = {}, {}
  self.code = nil
  self._started = true
  self._done = false

  local stdin = self.writer
  if type(stdin) == "table" then stdin = table.concat(stdin, "\n") end
  if stdin and stdin:sub(-1) ~= "\n" then stdin = stdin .. "\n" end

  local reader = self.on_stdout and self:line_reader()

  self.handle = vim.system(vim.list_extend({ self.command }, self.args), {
    cwd = self.cwd,
    -- Pass the environment explicitly: vim.system() otherwise calls
    -- vim.fn.environ(), which fails when a job starts in a fast event.
    env = vim.uv.os_environ(),
    clear_env = true,
    stdin = stdin,
    stdout = reader,
  }, function(res)
    if not self.code then self.code = res.code end
    if not reader then self.stdout = split_lines(res.stdout) end
    self.stderr = split_lines(res.stderr)

    local ok, err = self:is_success()
    local log = self.log_opt.silent and logger.mock or logger --[[@as Logger ]]

    if not ok then
      log:error(err)
      log:log_job(self, { func = "error", no_stdout = true, debuginfo = self.log_opt.debuginfo })

      if self._retry_count < self.retry then
        self._retry_count = self._retry_count + 1
        log:fmt_warn("(%d/%d) Retrying job...", self._retry_count, self.retry)
        vim.defer_fn(function() self:start(callback) end, 1)
        return
      elseif self.retry > 0 then
        log:error("All retries failed!")
      end
    else
      if self._retry_count > 0 then log:info("Retry was successful!") end
      log:log_job(self, self.log_opt)
    end

    self._retry_count = 0
    self._done = true

    for _, listener in ipairs(self.on_exit_listeners) do
      listener(self, ok, err)
    end

    callback(ok, err)
  end)
end)

---Block until the job is done.
---@param timeout? integer # Max duration (ms) (default: 30_000)
---@return boolean success
---@return string? err
function Job:sync(timeout)
  if not self._started then self:start() end

  -- vim.wait() is not allowed in a fast event.
  await(async.scheduler())

  local ok, status = vim.wait(timeout or (30 * 1000), function() return self._done end, 1)

  if not ok then
    error(status == -2 and "Synchronous job got interrupted!" or "Synchronous job timed out!")
  end

  return self:is_success()
end

---Stop the process. `code` is recorded as the job's exit code.
---@param code integer
function Job:kill(code)
  if self.handle and self:is_running() then
    self.code = code
    self.handle:kill("sigterm")
  end
end

---@override
---@param self diffview.Job
---@param callback fun(success: boolean, err?: string)
Job.await = async.sync_wrap(function(self, callback)
  if self._done then
    callback(self:is_success())
  elseif self._started then
    self:on_exit(function(_, ...) callback(...) end)
  else
    self:start(callback)
  end
end)

---Run the given jobs in parallel and wait for all of them.
---@param jobs diffview.Job[]
---@param callback fun(success: boolean, errors?: string[])
Job.join = async.wrap(function(jobs, callback)
  for _, job in ipairs(jobs) do
    if not job._started then job:start() end
  end

  local errors = {}
  for _, job in ipairs(jobs) do
    local ok, err = await(job)
    if not ok then errors[#errors + 1] = err end
  end

  callback(#errors == 0, errors[1] and errors or nil)
end)

---@param callback diffview.Job.OnExitCallback
function Job:on_exit(callback)
  table.insert(self.on_exit_listeners, callback)
end

---@return boolean success
---@return string? err
function Job:is_success()
  local ok, err = self:check_status()
  if not ok then return false, err end
  return true
end

function Job:is_done()
  return self._done
end

function Job:is_started()
  return self._started
end

function Job:is_running()
  return self._started and not self._done
end

M.Job = Job

return M
