//! Opt-in Windows x64 worker. The host authorizes the command and supplies trusted absolute paths.
const std = @import("std");
const w = @import("win32");
const lifetime = @import("platform/process_lifetime.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
pub const Cancel = std.atomic.Value(bool);
pub const Accumulator = @import("tools/command_output.zig").Accumulator;

pub const Spec = struct {
    /// The host must use this same lock for every launch that inherits unrestricted handles.
    inheritance_lock: *std.atomic.Mutex,
    powershell: Bytes,
    cwd: Bytes,
    command: Bytes,
    timeout_ms: ?u32 = null,
};

pub const Result = struct {
    reason: lifetime.Reason,
    exit_code: u32,
    elapsed_ms: i64,
    shell_exit_ms: ?i64,
    output_closed_ms: ?i64,
};

fn commandLine(a: Allocator, spec: Spec) ![:0]u16 {
    for ([_]Bytes{ spec.powershell, spec.cwd }) |path| {
        if (path.len < 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or path[2] != '\\' or
            std.mem.findAny(u8, path, "\x00\"\r\n") != null) return error.InvalidShellPath;
    }
    if (spec.command.len > 128 * 1024 or std.mem.findScalar(u8, spec.command, 0) != null) return error.InvalidCommand;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(a);
    try line.append(a, '"');
    try line.appendSlice(a, spec.powershell);
    try line.appendSlice(a, "\" -NoLogo -NoProfile -NonInteractive -Command \"");
    // One argv element: double backslashes before a quote, including the closing quote.
    var slashes: usize = 0;
    for (spec.command) |ch| {
        if (ch == '"') @memset(try line.addManyAsSlice(a, slashes + 1), '\\');
        try line.append(a, ch);
        slashes = if (ch == '\\') slashes + 1 else 0;
    }
    @memset(try line.addManyAsSlice(a, slashes), '\\');
    try line.append(a, '"');
    if (try std.unicode.calcUtf16LeLen(line.items) >= 32767) return error.CommandTooLong;
    return std.unicode.utf8ToUtf16LeAllocZ(a, line.items);
}

fn close(handle: w.HANDLE) void {
    _ = w.CloseHandle(handle);
}

fn spawn(a: Allocator, spec: Spec, job: w.HANDLE, writer: w.HANDLE, cancel: *const Cancel) !w.HANDLE {
    const cmd = try commandLine(a, spec);
    const exe = try std.unicode.utf8ToUtf16LeAllocZ(a, spec.powershell);
    const cwd = try std.unicode.utf8ToUtf16LeAllocZ(a, spec.cwd);
    var root: [32768]u16 = undefined;
    const n = w.GetWindowsDirectoryW(&root, root.len);
    if (n == 0 or n >= root.len) return error.SpawnSetupFailed;
    const key = std.unicode.utf8ToUtf16LeStringLiteral("SystemRoot=");
    const env = try a.allocSentinel(u16, key.len + n + 1, 0);
    @memcpy(env[0..key.len], key);
    @memcpy(env[key.len..], root[0 .. n + 1]);

    var sa = std.mem.zeroes(w.SECURITY_ATTRIBUTES);
    sa.nLength = @sizeOf(w.SECURITY_ATTRIBUTES);
    sa.bInheritHandle = 1;
    const input = w.CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), w.GENERIC_READ, w.FILE_SHARE_READ | w.FILE_SHARE_WRITE, &sa, w.OPEN_EXISTING, 0, null);
    if (input == w.INVALID_HANDLE_VALUE) return error.SpawnSetupFailed;
    defer close(input);
    var size: usize = 0;
    _ = w.InitializeProcThreadAttributeList(null, 2, 0, &size);
    if (size == 0) return error.SpawnSetupFailed;
    var startup = std.mem.zeroes(w.STARTUPINFOEXW);
    startup.StartupInfo.cb = @sizeOf(w.STARTUPINFOEXW);
    startup.StartupInfo.dwFlags = w.STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = input;
    startup.StartupInfo.hStdOutput = writer;
    startup.StartupInfo.hStdError = writer;
    startup.lpAttributeList = @ptrCast(try a.allocBytesAligned(.@"16", size, @returnAddress()));
    const attrs = startup.lpAttributeList;
    if (w.InitializeProcThreadAttributeList(attrs, 2, 0, &size) == 0) return error.SpawnSetupFailed;
    defer w.DeleteProcThreadAttributeList(attrs);
    var handles = [_]w.HANDLE{ input, writer };
    var jobs = [_]w.HANDLE{job};
    // Join at creation, before the shell can start a descendant or exit.
    if (w.UpdateProcThreadAttribute(attrs, 0, w.RHO_HANDLE_LIST, &handles, @sizeOf(@TypeOf(handles)), null, null) == 0 or
        w.UpdateProcThreadAttribute(attrs, 0, w.RHO_JOB_LIST, &jobs, @sizeOf(@TypeOf(jobs)), null, null) == 0) return error.SpawnSetupFailed;
    const flags = w.EXTENDED_STARTUPINFO_PRESENT | w.CREATE_UNICODE_ENVIRONMENT | w.CREATE_NO_WINDOW;
    var process: w.PROCESS_INFORMATION = undefined;
    if (cancel.load(.acquire)) return error.Aborted;
    if (w.CreateProcessW(exe.ptr, cmd.ptr, null, null, 1, flags, env.ptr, cwd.ptr, &startup.StartupInfo, &process) == 0) return error.SpawnFailed;
    close(process.hThread);
    return process.hProcess;
}

fn elapsed(start: u64) i64 {
    return @intCast(w.GetTickCount64() - start);
}

const Worker = struct {
    start: u64,
    reader: w.HANDLE,
    process: w.HANDLE,
    state: lifetime.Lifetime = .{},

    fn drain(self: *Worker, capture: anytype) !bool {
        if (self.state.eof_ms != null) return false;
        var available: u32 = 0;
        if (w.PeekNamedPipe(self.reader, null, 0, null, &available, null) == 0) {
            if (w.GetLastError() != w.ERROR_BROKEN_PIPE) return error.CommandReadFailed;
            self.state.eof_ms = elapsed(self.start);
            return false;
        }
        if (available == 0) return false;
        var buffer: [16384]u8 = undefined;
        var got: u32 = 0;
        if (w.ReadFile(self.reader, &buffer, @min(available, buffer.len), &got, null) == 0 or got == 0) return error.CommandReadFailed;
        try capture.push(buffer[0..got]);
        self.state.activity_ms = elapsed(self.start);
        return true;
    }

    fn watch(self: *Worker, timeout: ?u32, cancel: *const Cancel, capture: anytype) !lifetime.Reason {
        var deadline: ?i64 = if (timeout) |ms| ms else null;
        while (true) {
            if (self.state.exit_ms == null) switch (w.WaitForSingleObject(self.process, 0)) {
                w.WAIT_OBJECT_0 => {
                    self.state.exit_ms = elapsed(self.start);
                    if (@import("builtin").is_test and @TypeOf(capture) == *lifetime.ExitProbe) {
                        if (try self.drain(capture)) return error.UnexpectedOutput;
                        if (self.state.eof_ms == null) capture.arm(self.state.exit_ms.?, &deadline);
                    }
                },
                w.WAIT_TIMEOUT => {},
                else => return error.ProcessOutcomeUnknown,
            };
            const decision = self.state.decide(elapsed(self.start), deadline, cancel.load(.acquire));
            switch (decision) {
                .finish => |reason| return reason,
                .wait => |ms| if (!try self.drain(capture) and self.state.eof_ms == null) {
                    w.Sleep(@min(ms, 5));
                } else if (self.state.eof_ms != null and self.state.exit_ms == null) {
                    _ = w.WaitForSingleObject(self.process, ms);
                },
            }
        }
    }
};

fn active(job: w.HANDLE) !bool {
    var info: w.JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = undefined;
    if (w.QueryInformationJobObject(job, w.JobObjectBasicAccountingInformation, &info, @sizeOf(@TypeOf(info)), null) == 0) return error.ProcessOutcomeUnknown;
    return info.ActiveProcesses != 0;
}

/// Run on a worker, never the input owner. The caller owns capture and finalizes it only on success.
pub fn run(gpa: Allocator, spec: Spec, cancel: *const Cancel, capture: anytype) !Result {
    if (cancel.load(.acquire)) return error.Aborted;
    if (spec.timeout_ms == 0) return error.InvalidTimeout;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const job = w.CreateJobObjectW(null, null) orelse return error.SpawnSetupFailed;
    defer close(job);
    var policy = std.mem.zeroes(w.JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    policy.BasicLimitInformation.LimitFlags = w.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (w.SetInformationJobObject(job, w.JobObjectExtendedLimitInformation, &policy, @sizeOf(@TypeOf(policy))) == 0) return error.SpawnSetupFailed;
    var sa = std.mem.zeroes(w.SECURITY_ATTRIBUTES);
    sa.nLength = @sizeOf(w.SECURITY_ATTRIBUTES);
    sa.bInheritHandle = 1;
    var reader: w.HANDLE = null;
    var writer: w.HANDLE = null;
    const start = w.GetTickCount64();
    const process = blk: {
        if (!spec.inheritance_lock.tryLock()) return error.SpawnBusy;
        defer spec.inheritance_lock.unlock();
        if (w.CreatePipe(&reader, &writer, &sa, 0) == 0) return error.PipeFailed;
        errdefer close(reader);
        defer close(writer);
        if (w.SetHandleInformation(reader, w.HANDLE_FLAG_INHERIT, 0) == 0) return error.PipeFailed;
        break :blk try spawn(pool.allocator(), spec, job, writer, cancel);
    };
    defer close(reader);
    defer close(process);
    var worker = Worker{ .start = start, .reader = reader, .process = process };
    const outcome = worker.watch(spec.timeout_ms, cancel, capture);
    if (try active(job)) {
        if (w.TerminateJobObject(job, 1) == 0 and try active(job)) return error.ProcessOutcomeUnknown;
    }
    const cleanup = w.GetTickCount64();
    while (try active(job)) {
        if (elapsed(cleanup) >= 1000) return error.ProcessOutcomeUnknown;
        w.Sleep(5);
    }
    if (w.WaitForSingleObject(process, 0) != w.WAIT_OBJECT_0) return error.ProcessOutcomeUnknown;
    var code: u32 = 0;
    if (w.GetExitCodeProcess(process, &code) == 0) return error.ProcessOutcomeUnknown;
    // After creation a failed observer cannot be treated as a safe-to-retry launch error.
    const reason = outcome catch return error.ProcessOutcomeUnknown;
    while (worker.state.eof_ms == null) {
        if (elapsed(cleanup) >= 1250) return error.ProcessOutcomeUnknown;
        if (!(worker.drain(capture) catch return error.ProcessOutcomeUnknown)) w.Sleep(1);
    }
    return .{ .reason = reason, .exit_code = code, .elapsed_ms = elapsed(start), .shell_exit_ms = worker.state.exit_ms, .output_closed_ms = worker.state.eof_ms };
}

test {
    _ = @import("tools/command_output.zig");
}

const holder = "Start-Process -NoNewWindow -FilePath \"$PSHOME\\powershell.exe\" -ArgumentList '-NoProfile -Command Start-Sleep 30'; exit 9";

fn fixture(a: Allocator, inheritance: *std.atomic.Mutex, command: Bytes) !Spec {
    var path: [32768]u16 = undefined;
    const n = w.GetSystemDirectoryW(&path, path.len);
    if (n == 0 or n >= path.len) return error.SpawnSetupFailed;
    const system = try std.unicode.utf16LeToUtf8Alloc(a, path[0..n]);
    return .{
        .inheritance_lock = inheritance,
        .powershell = try a.print("{s}\\WindowsPowerShell\\v1.0\\powershell.exe", .{system}),
        .cwd = system,
        .command = command,
        .timeout_ms = 15000,
    };
}

test "timeout and cancellation after PowerShell exits still close the inherited pipe" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var inheritance: std.atomic.Mutex = .unlocked;
    var spec = try fixture(pool.allocator(), &inheritance, "exit 9");
    {
        var cancel = Cancel.init(false);
        var probe = lifetime.ExitProbe{ .cancel = &cancel };
        const result = try run(t.allocator, spec, &cancel, &probe);
        try t.expect(result.reason == .exited and result.exit_code == 9 and probe.observations == 0);
    }
    spec.command = holder;
    for ([_]bool{ false, true }) |abort| {
        var cancel = Cancel.init(false);
        var probe = lifetime.ExitProbe{ .cancel = if (abort) &cancel else null };
        const result = try run(t.allocator, spec, &cancel, &probe);
        try probe.check(result.reason, result.exit_code, result.shell_exit_ms, result.output_closed_ms);
    }
}

test "PowerShell worker distinguishes leader exit, timeout and pre-cancel" {
    const t = std.testing;
    const Sink = struct {
        output: std.ArrayList(u8) = .empty,
        cancel: ?*Cancel = null,
        pub fn push(self: *@This(), data: Bytes) !void {
            try self.output.appendSlice(t.allocator, data);
            if (self.cancel) |flag| flag.store(true, .release);
        }
    };
    var sink: Sink = .{};
    defer sink.output.deinit(t.allocator);
    var cancel = Cancel.init(false);
    var inheritance: std.atomic.Mutex = .unlocked;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var spec = try fixture(pool.allocator(), &inheritance, "[Console]::Out.Write('out'); [Console]::Error.Write('err'); exit 7");
    try t.expect(inheritance.tryLock());
    try t.expectError(error.SpawnBusy, run(t.allocator, spec, &cancel, &sink));
    inheritance.unlock();
    const normal = try run(t.allocator, spec, &cancel, &sink);
    try t.expect(normal.reason == .exited and normal.exit_code == 7);
    try t.expectEqualStrings("outerr", sink.output.items);
    spec.command = holder;
    const inherited = try run(t.allocator, spec, &cancel, &sink);
    try t.expect(inherited.reason == .inherited and inherited.exit_code == 9);
    try t.expect(inherited.shell_exit_ms.? < inherited.output_closed_ms.?);
    spec.command = "[Console]::Write('ready'); Start-Sleep 30";
    sink.cancel = &cancel;
    try t.expectEqual(.aborted, (try run(t.allocator, spec, &cancel, &sink)).reason);
    sink.cancel = null;
    cancel.store(false, .release);
    spec.command = "Start-Sleep 30";
    spec.timeout_ms = 250;
    try t.expectEqual(.timeout, (try run(t.allocator, spec, &cancel, &sink)).reason);
    spec.powershell = try pool.allocator().print("{s}\\rho-missing-shell.exe", .{spec.cwd});
    try t.expectError(error.SpawnFailed, run(t.allocator, spec, &cancel, &sink));
    cancel.store(true, .release);
    try t.expectError(error.Aborted, run(t.allocator, spec, &cancel, &sink));
}
