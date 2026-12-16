---Failure log. Holds only what the user can't see elsewhere: failed jobs with
---their stderr, and errors (anything shown with `utils.err()` included, so
---tracebacks outlive `:messages`). Open it with `:DiffviewLog`.
---
---Writes are synchronous and use only `vim.uv`, so this works in fast events.
---Failures are rare, so batching doesn't pay.
local uv = vim.uv

local M = {}

local dir = vim.fn.stdpath("log") --[[@as string]]
vim.fn.mkdir(dir, "p")
M.outfile = vim.fs.joinpath(dir, "diffview.log")

---The file is emptied on the first write of a session once it is bigger than this.
local MAX_SIZE = 1024 * 1024

local checked_size = false

---@param level "ERROR"|"WARN"
---@param msg string
local function write(level, msg)
  local flags = "a"
  if not checked_size then
    checked_size = true
    local stat = uv.fs_stat(M.outfile)
    if stat and stat.size > MAX_SIZE then flags = "w" end
  end

  local fd = uv.fs_open(M.outfile, flags, tonumber("644", 8))
  if not fd then return end
  uv.fs_write(fd, ("[%-5s %s] %s\n"):format(level, os.date("%F %T"), msg))
  uv.fs_close(fd)
end

---@param msg string
function M.error(msg) write("ERROR", msg) end

---@param msg string
function M.warn(msg) write("WARN", msg) end

---@param lines string[]
local function indent(lines)
  return "    " .. table.concat(lines, "\n    ")
end

---Log a failed job: the reason, the command line, cwd and stderr.
---@param job diffview.Job
---@param err string
function M.job(job, err)
  local args = vim.tbl_map(function(arg)
    return "'" .. arg:gsub("'", [['"'"']]) .. "'"
  end, job.args)

  local lines = {
    (job.log_opt.label and job.log_opt.label .. ": " or "") .. err,
    "  cmd: " .. job.command .. " " .. table.concat(args, " "),
  }
  if job.retry > 0 then lines[#lines + 1] = ("  retries: %d"):format(job.retry) end
  if job.cwd then lines[#lines + 1] = "  cwd: " .. job.cwd end
  if job.stderr[1] then lines[#lines + 1] = "  stderr:\n" .. indent(job.stderr) end

  write("ERROR", table.concat(lines, "\n"))
end

return M
