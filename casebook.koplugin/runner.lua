-- Subprocess executor for casebook-core with Kindle /mnt/us noexec compatibility,
-- non-blocking 0.5s JSONL polling, SIGTERM-first cancellation, and zombie reaping.
-- Compatible with both LuaJIT 2.1 (Lua 5.1) and Lua 5.4.

local config = require("config")

local Runner = {}
Runner.__index = Runner

local function shell_quote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function exec_succeeded(r1, _, r3)
    if r1 == true or r1 == 0 then
        return true
    end
    if type(r1) == "nil" and r3 == 0 then
        return true
    end
    return false
end

local function get_file_size(path)
    local f = io.open(path, "rb")
    if not f then
        return nil
    end
    local sz = f:seek("end")
    f:close()
    return sz
end

local function copy_file_bytes(src, dst)
    local in_f, in_err = io.open(src, "rb")
    if not in_f then
        return false, tostring(in_err)
    end
    local tmp_dst = dst .. ".tmp"
    local out_f, out_err = io.open(tmp_dst, "wb")
    if not out_f then
        in_f:close()
        return false, tostring(out_err)
    end
    while true do
        local chunk = in_f:read(65536)
        if not chunk then
            break
        end
        local ok, w_err = out_f:write(chunk)
        if not ok then
            in_f:close()
            out_f:close()
            os.remove(tmp_dst)
            return false, tostring(w_err)
        end
    end
    in_f:close()
    out_f:close()

    local chmod_cmd = "chmod 755 " .. shell_quote(tmp_dst) .. " 2>/dev/null"
    if not exec_succeeded(os.execute(chmod_cmd)) then
        os.remove(tmp_dst)
        return false, "failed to chmod 755 on " .. tmp_dst
    end

    local ren_ok, ren_err = os.rename(tmp_dst, dst)
    if not ren_ok then
        os.remove(tmp_dst)
        return false, tostring(ren_err)
    end
    return true
end

local function probe_executable(path)
    local q = shell_quote(path)
    local cmd = "test -x " .. q .. " && " .. q .. " --version >/dev/null 2>&1"
    return exec_succeeded(os.execute(cmd))
end

local sync_err_seq = 0

local function parse_last_json_line(output)
    if type(output) ~= "string" or output == "" then
        return nil
    end
    local lines = {}
    for line in output:gmatch("[^\r\n]+") do
        local trimmed = line:match("^%s*(.-)%s*$")
        if trimmed and trimmed:sub(1, 1) == "{" and trimmed:sub(-1) == "}" then
            lines[#lines + 1] = trimmed
        end
    end
    for i = #lines, 1, -1 do
        local ok, decoded = pcall(config.decodeJson, lines[i])
        if ok and type(decoded) == "table" then
            return decoded
        end
    end
    return nil
end

-- Declare each POSIX symbol individually only if missing, avoiding conflicts
-- with KOReader's preloaded ffi/posix_h.lua definitions.
local POSIX_CDEFS = {
    { "dup2", "int dup2(int oldfd, int newfd);" },
    { "close", "int close(int fd);" },
    { "read", "ssize_t read(int fd, void *buf, size_t count);" },
    { "fcntl", "int fcntl(int fd, int cmd, ...);" },
    { "execvp", "int execvp(const char *file, char *const argv[]);" },
    { "_exit", "void _exit(int status);" },
    { "kill", "int kill(int pid, int sig);" },
}

local function ensure_ffi_posix()
    local ok, ffi = pcall(require, "ffi")
    if not ok or not ffi or not ffi.C then
        return nil
    end
    for _, entry in ipairs(POSIX_CDEFS) do
        local sym, decl = entry[1], entry[2]
        local exists = pcall(function() return ffi.C[sym] end)
        if not exists and type(ffi.cdef) == "function" then
            pcall(ffi.cdef, decl)
        end
    end
    return ffi
end

local function set_nonblocking_fd(fd)
    local ffi = ensure_ffi_posix()
    if not ffi then
        return
    end
    local F_GETFL = 3
    local F_SETFL = 4
    local O_NONBLOCK = 2048
    local ok_get, flags = pcall(ffi.C.fcntl, fd, F_GETFL)
    if ok_get and type(flags) == "number" and flags >= 0 then
        local bit_ok, bit = pcall(require, "bit")
        local new_flags = (bit_ok and bit and bit.bor)
            and bit.bor(flags, O_NONBLOCK)
            or (flags + O_NONBLOCK)
        pcall(ffi.C.fcntl, fd, F_SETFL, ffi.cast("int", new_flags))
    end
end

function Runner.new(plugin_path, opts)
    opts = opts or {}
    local clean_path = (type(plugin_path) == "string" and plugin_path ~= "")
        and plugin_path:gsub("[/\\]+$", "")
        or "."
    return setmetatable({
        plugin_path = clean_path,
        src_bin_path = clean_path .. "/bin/casebook-core",
        tmp_bin_path = opts.tmp_bin_path or "/tmp/casebook-core",
        poll_interval = opts.poll_interval or 0.5,
        reap_interval = opts.reap_interval or 0.1,
        sigkill_timeout = opts.sigkill_timeout or 2.0,
        max_reap_wait = opts.max_reap_wait or 5.0,
        on_copy = opts.on_copy,
        _probe_exec = opts.probe_exec or probe_executable,
        _pid = nil,
        _fd = nil,
        _buf = "",
        _poll_fn = nil,
        _callbacks = nil,
        _cancelled = false,
        _done_received = false,
        _error_received = false,
        _pending_done = nil,
        _pending_error = nil,
        _reap_timers = {},
    }, Runner)
end

function Runner:resolveExecutable()
    local src_size = get_file_size(self.src_bin_path)
    if not src_size then
        return nil, "casebook-core binary not found: " .. self.src_bin_path
    end

    if self._probe_exec(self.src_bin_path) then
        return self.src_bin_path
    end

    local tmp_size = get_file_size(self.tmp_bin_path)
    if tmp_size and tmp_size == src_size and self._probe_exec(self.tmp_bin_path) then
        return self.tmp_bin_path
    end

    local copied, copy_err = copy_file_bytes(self.src_bin_path, self.tmp_bin_path)
    if not copied then
        return nil, "failed to copy casebook-core to " .. self.tmp_bin_path .. ": " .. tostring(copy_err)
    end
    if type(self.on_copy) == "function" then
        self.on_copy(self.src_bin_path, self.tmp_bin_path)
    end

    if not self._probe_exec(self.tmp_bin_path) then
        return nil, "copied binary is not executable: " .. self.tmp_bin_path
    end
    return self.tmp_bin_path
end

function Runner:runSync(args)
    local exe, resolve_err = self:resolveExecutable()
    if not exe then
        return nil, resolve_err
    end

    local parts = { shell_quote(exe) }
    for _, a in ipairs(args or {}) do
        parts[#parts + 1] = shell_quote(a)
    end

    sync_err_seq = sync_err_seq + 1
    local err_path = string.format("/tmp/casebook_sync_err_%d_%d.log", os.time(), sync_err_seq)
    local err_redir = "2>" .. shell_quote(err_path)
    local test_f = io.open(err_path, "wb")
    if test_f then
        test_f:close()
    else
        err_path = nil
        err_redir = "2>/dev/null"
    end

    local cmd = table.concat(parts, " ") .. " " .. err_redir
    local pipe, popen_err = io.popen(cmd, "r")
    if not pipe then
        if err_path then
            os.remove(err_path)
        end
        return nil, "failed to spawn casebook-core: " .. tostring(popen_err)
    end
    local output = pipe:read("*a") or ""
    pipe:close()

    local stderr_text = ""
    if err_path then
        local ef = io.open(err_path, "rb")
        if ef then
            stderr_text = ef:read("*a") or ""
            ef:close()
        end
        os.remove(err_path)
    end

    local parsed = parse_last_json_line(output)
    if not parsed then
        local detail = output
        if stderr_text ~= "" then
            detail = (detail ~= "" and (detail .. "\nstderr: ") or "stderr: ") .. stderr_text
        end
        return nil, "invalid JSON output from casebook-core: " .. detail
    end
    if parsed.event == "error" then
        return nil, parsed.message or parsed.code or "casebook-core error", parsed
    end
    return parsed
end

function Runner:isRunning()
    return self._pid ~= nil
end

function Runner:_readNonBlocking(fd)
    local ffiutil = require("ffi/util")
    if type(ffiutil.readNonBlocking) == "function" then
        return ffiutil.readNonBlocking(fd)
    end

    local ffi = ensure_ffi_posix()
    if not ffi then
        return nil, true
    end
    local buf = ffi.new("char[4096]")
    local n = tonumber(ffi.C.read(fd, buf, 4096))
    if n > 0 then
        return ffi.string(buf, n), false
    elseif n == 0 then
        return nil, true
    else
        local err = ffi.errno()
        -- EAGAIN (11 Linux / 35 BSD) or EINTR (4): retry later, not EOF
        if err == 11 or err == 35 or err == 4 then
            return nil, false
        end
        return nil, true
    end
end

function Runner:_closeFD(fd)
    if not fd then
        return
    end
    local ffiutil = require("ffi/util")
    if type(ffiutil.closeFD) == "function" then
        ffiutil.closeFD(fd)
        return
    end
    local ffi = ensure_ffi_posix()
    if ffi then
        pcall(ffi.C.close, fd)
    end
end

function Runner:_reapAsync(pid, opts)
    if not pid then
        return
    end
    local ffiutil = require("ffi/util")
    if type(ffiutil.isSubProcessDone) ~= "function" then
        return
    end
    local ok_done, reaped = pcall(ffiutil.isSubProcessDone, pid)
    if ok_done and reaped then
        return
    end

    opts = opts or {}
    local UIManager = require("ui/uimanager")
    local interval = self.reap_interval
    local kill_timeout = opts.kill_timeout or self.sigkill_timeout
    local max_wait = opts.max_wait or self.max_reap_wait
    local send_kill_on_timeout = (opts.send_kill_on_timeout == true)
    local elapsed = 0
    local sent_sigkill = false
    local self_ref = self

    local function reap_step()
        local ok, is_done = pcall(ffiutil.isSubProcessDone, pid)
        if ok and is_done then
            self_ref._reap_timers[pid] = nil
            return
        end
        elapsed = elapsed + interval
        if send_kill_on_timeout and not sent_sigkill and elapsed >= kill_timeout then
            sent_sigkill = true
            if type(ffiutil.terminateSubProcess) == "function" then
                pcall(ffiutil.terminateSubProcess, pid)
            end
            local ok2, is_done2 = pcall(ffiutil.isSubProcessDone, pid)
            if ok2 and is_done2 then
                self_ref._reap_timers[pid] = nil
                return
            end
        end
        if elapsed >= max_wait then
            self_ref._reap_timers[pid] = nil
            return
        end
        UIManager:scheduleIn(interval, reap_step)
    end

    self._reap_timers[pid] = reap_step
    UIManager:scheduleIn(interval, reap_step)
end

function Runner:_cleanupProcess()
    local UIManager = require("ui/uimanager")
    if self._poll_fn then
        UIManager:unschedule(self._poll_fn)
        self._poll_fn = nil
    end
    if self._fd then
        self:_closeFD(self._fd)
        self._fd = nil
    end
    self._pid = nil
    self._buf = ""
end

function Runner:_dispatchLine(line)
    if self._cancelled then
        return
    end
    local trimmed = line:match("^%s*(.-)%s*$")
    if not trimmed or trimmed == "" then
        return
    end
    local ok, ev = pcall(config.decodeJson, trimmed)
    if not ok or type(ev) ~= "table" then
        return
    end
    local cb = self._callbacks
    if not cb then
        return
    end
    if ev.event == "progress" then
        if type(cb.on_progress) == "function" then
            cb.on_progress(ev)
        end
    elseif ev.event == "done" or ev.event == "ok" then
        self._done_received = true
        self._pending_done = ev
    elseif ev.event == "error" then
        self._error_received = true
        self._pending_error = ev
    end
end

function Runner:_drainLines(flush_partial)
    while not self._cancelled do
        local nl = self._buf:find("\n", 1, true)
        if not nl then
            break
        end
        local line = self._buf:sub(1, nl - 1):gsub("\r$", "")
        self._buf = self._buf:sub(nl + 1)
        self:_dispatchLine(line)
    end
    if flush_partial and not self._cancelled and self._buf ~= "" then
        local tail = self._buf:gsub("\r$", "")
        self._buf = ""
        self:_dispatchLine(tail)
    end
end

function Runner:_finishWithEvent(pid, cb)
    local done_ev = self._pending_done
    local err_ev = self._pending_error
    local was_done = self._done_received
    local was_err = self._error_received

    self:_cleanupProcess()
    self._callbacks = nil
    self._pending_done = nil
    self._pending_error = nil

    -- Always reap child process asynchronously/non-blockingly to prevent <defunct> zombies
    self:_reapAsync(pid, { send_kill_on_timeout = false })

    if was_done and cb and type(cb.on_done) == "function" then
        cb.on_done(done_ev)
    elseif was_err and cb and type(cb.on_error) == "function" then
        cb.on_error(err_ev)
    end
end

function Runner:_pollStep()
    if self._cancelled or not self._pid then
        return
    end
    local ffiutil = require("ffi/util")
    local UIManager = require("ui/uimanager")

    local eof = false
    if self._fd then
        local max_reads = 64
        for _ = 1, max_reads do
            local chunk, is_eof = self:_readNonBlocking(self._fd)
            if chunk and #chunk > 0 then
                self._buf = self._buf .. chunk
            end
            if is_eof then
                eof = true
                break
            end
            if not chunk or #chunk == 0 then
                break
            end
        end
    end

    self:_drainLines(false)
    if self._cancelled then
        return
    end

    local pid = self._pid
    local cb = self._callbacks

    if self._done_received or self._error_received then
        self:_finishWithEvent(pid, cb)
        return
    end

    local proc_done = type(ffiutil.isSubProcessDone) == "function"
        and ffiutil.isSubProcessDone(pid)
    if eof or proc_done then
        -- Drain any final buffered bytes written right before child exited
        if self._fd and not eof then
            for _ = 1, 16 do
                local chunk, is_eof = self:_readNonBlocking(self._fd)
                if chunk and #chunk > 0 then
                    self._buf = self._buf .. chunk
                end
                if is_eof or not chunk or #chunk == 0 then
                    break
                end
            end
        end
        self:_drainLines(true)
        local finished_ok = self._done_received or self._error_received or self._cancelled
        if self._done_received or self._error_received then
            self:_finishWithEvent(pid, cb)
            return
        end
        self:_cleanupProcess()
        self._callbacks = nil
        if not proc_done then
            self:_reapAsync(pid, { send_kill_on_timeout = false })
        end
        if not finished_ok and cb and type(cb.on_error) == "function" then
            cb.on_error({
                event = "error",
                code = "unexpected_exit",
                message = "casebook-core exited without done/error event",
            })
        end
        return
    end

    UIManager:scheduleIn(self.poll_interval, self._poll_fn)
end

function Runner:startAsync(args, callbacks)
    callbacks = callbacks or {}
    if self:isRunning() then
        local msg = "casebook-core task already running"
        if type(callbacks.on_error) == "function" then
            callbacks.on_error({ event = "error", code = "busy", message = msg })
        end
        return false, msg
    end

    local exe, resolve_err = self:resolveExecutable()
    if not exe then
        if type(callbacks.on_error) == "function" then
            callbacks.on_error({ event = "error", code = "exec", message = resolve_err })
        end
        return false, resolve_err
    end

    local ffiutil = require("ffi/util")
    local UIManager = require("ui/uimanager")

    self._buf = ""
    self._callbacks = callbacks
    self._cancelled = false
    self._done_received = false
    self._error_received = false
    self._pending_done = nil
    self._pending_error = nil

    local cmd_args = args or {}
    local pid, read_fd = ffiutil.runInSubProcess(function(_, write_fd)
        if type(ffiutil._mock_exec) == "function" then
            ffiutil._mock_exec(write_fd, exe, cmd_args)
            return
        end
        local ffi = ensure_ffi_posix()
        if ffi then
            if write_fd and write_fd ~= 1 then
                ffi.C.dup2(write_fd, 1)
                ffi.C.close(write_fd)
            end
            -- Keep converted Lua strings alive in a local table until execvp
            local keep = { exe }
            local argc = #cmd_args + 1
            local argv = ffi.new("const char*[?]", argc + 1)
            argv[0] = keep[1]
            for i = 1, #cmd_args do
                local s = tostring(cmd_args[i])
                keep[i + 1] = s
                argv[i] = s
            end
            argv[argc] = nil
            ffi.C.execvp(exe, ffi.cast("char *const *", argv))
            ffi.C._exit(127)
        end
    end, true)

    if not pid then
        local msg = "failed to start casebook-core subprocess"
        if type(callbacks.on_error) == "function" then
            callbacks.on_error({ event = "error", code = "spawn", message = msg })
        end
        self._callbacks = nil
        return false, msg
    end

    self._pid = pid
    self._fd = read_fd
    if read_fd and not ffiutil._is_mock then
        set_nonblocking_fd(read_fd)
    end

    self._poll_fn = function()
        self:_pollStep()
    end
    UIManager:scheduleIn(self.poll_interval, self._poll_fn)
    return true
end

function Runner:cancel()
    if not self._pid and not self._poll_fn then
        return
    end
    self._cancelled = true
    local pid = self._pid

    local ffiutil = require("ffi/util")
    local sent_sigterm = false
    if pid then
        local ffi = ensure_ffi_posix()
        if ffi then
            local ok_kill, killed = pcall(function()
                return ffi.C.kill(pid, 15) == 0
            end)
            sent_sigterm = ok_kill and killed
        end
        if not sent_sigterm and type(ffiutil.terminateSubProcess) == "function" then
            pcall(ffiutil.terminateSubProcess, pid)
        end
    end

    self:_cleanupProcess()
    self._callbacks = nil
    self._pending_done = nil
    self._pending_error = nil

    if pid then
        self:_reapAsync(pid, {
            send_kill_on_timeout = sent_sigterm,
            kill_timeout = self.sigkill_timeout,
            max_wait = self.max_reap_wait,
        })
    end
end

return Runner