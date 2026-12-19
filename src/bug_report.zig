//! Local, data-minimal counterpart to Pi coding-agent/src/core/{bug-report,crash-log}.ts
//! (MIT, Earendil Inc.). No input strings survive projection, including unknown keys.
const std = @import("std");
const builtin = @import("builtin");
const os = @import("platform.zig");
const cli = @import("cli.zig");
const http = @import("providers/http.zig");
const limits = @import("limits.zig");
const wire = @import("protocol/wire.zig");
const msg = @import("protocol/message.zig");
const Bytes = []const u8;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
fn eq(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}

const Source = enum { runtime, settings, resources, data, extension, assistant, provider, tool, compaction, branch_summary, rpc, crash };
const Severity = enum { info, warning, @"error" };
const Code = enum {
    other,
    aborted,
    length,
    terminal_lost,
    fatal_error,
    uncaught_exception,
    tool_error,
    RateLimited,
    HttpTransport,
    HttpServerError,
    HttpStatus,
    HttpTimeout,
    HttpHeadersTimeout,
    HttpIdleTimeout,
    AuthorizationRejected,
    CertificateVerificationFailed,
    IncompleteStream,
    ContextLengthExceeded,
    HistoryLimitExceeded,
    ResourceRootsChanged,
    ResourceCollision,
    SessionSyncFailed,
    SessionCloseFailed,
    AppliedButCleanupFailed,
    StagingCleanupFailed,
    SessionWriteOutcomeUnknown,
    WriteOutcomeUnknown,
    ProcessOutcomeUnknown,
};

// A closed vocabulary keeps unrelated secrets in free text, URLs, stacks and settings
// out of the report. Counts merge by public category, not by an exported hash of the text.
const Diagnostics = struct {
    counts: [std.enums.values(Source).len][std.enums.values(Severity).len][std.enums.values(Code).len]u32 = @splat(@splat(@splat(0))),

    fn add(self: *Diagnostics, source: Source, severity: Severity, code: Code) void {
        self.counts[@backingInt(source)][@backingInt(severity)][@backingInt(code)] += 1;
    }
    pub fn jsonStringify(self: *const Diagnostics, w: *std.json.Stringify) !void {
        try w.beginArray();
        for (std.enums.values(Source), &self.counts) |source, *types| {
            for (std.enums.values(Severity), types) |severity, *codes| {
                for (std.enums.values(Code), codes) |code, count| {
                    if (count != 0) try w.write(.{ .source = source, .severity = severity, .code = code, .count = count });
                }
            }
        }
        try w.endArray();
    }
};

fn text(row: Value, key: Bytes) Bytes {
    const field = wire.field(row, key) orelse return "";
    return if (field == .string) field.string else "";
}
fn flag(row: Value, key: Bytes) bool {
    const field = wire.field(row, key) orelse return false;
    return field == .bool and field.bool;
}
fn classify(reason: Bytes) Code {
    inline for (comptime std.meta.fieldNames(@TypeOf(cli.outcome_text))) |name| {
        if (eq(reason, @field(cli.outcome_text, name))) return @field(Code, name);
    }
    if (eq(reason, "Stream ended without finish_reason")) return .IncompleteStream;
    if (eq(reason, "Request aborted")) return .aborted;
    return std.meta.stringToEnum(Code, reason) orelse .other;
}

pub const Report = struct {
    format: Bytes = "rho-report-v1",
    version: Bytes = std.mem.trimEnd(u8, cli.version, "\n"),
    os: Bytes = @tagName(builtin.os.tag),
    arch: Bytes = @tagName(builtin.cpu.arch),
    headless: bool = @import("features").headless,
    messages: struct { user: u32 = 0, assistant: u32 = 0, toolResult: u32 = 0 } = .{},
    requestOutcomeUnknown: bool = false,
    diagnostics: Diagnostics = .{},

    fn message(self: *Report, role: msg.Role, stop: ?msg.Stop, reason: Bytes, failed: bool, unknown: bool) void {
        if (unknown) self.requestOutcomeUnknown = true;
        switch (role) {
            .user => self.messages.user += 1,
            .assistant => {
                self.messages.assistant += 1;
                if (stop == .aborted) {
                    self.diagnostics.add(.assistant, .warning, .aborted);
                } else if (stop == .length) {
                    self.diagnostics.add(.assistant, .warning, .length);
                } else if (stop == .@"error" or reason.len != 0) {
                    self.diagnostics.add(.assistant, .@"error", classify(reason));
                }
            },
            .toolResult => {
                self.messages.toolResult += 1;
                if (failed) self.diagnostics.add(.tool, .@"error", .tool_error);
            },
            else => {},
        }
    }
    pub fn preview(a: Allocator, history: *const msg.History) !Bytes {
        var result: Report = .{};
        for (history.entries.items) |entry| {
            if (entry.hidden) continue;
            const m = entry.message;
            result.message(m.role, m.stopReason, m.errorMessage orelse "", m.isError == true, m.requestOutcomeUnknown == true);
        }
        return wire.encode(a, &result);
    }
    fn origin(label: Bytes) ?Source {
        if (eq(label, "configuration")) return .settings;
        return std.meta.stringToEnum(Source, label);
    }
    fn diagnostic(self: *Report, row: Value, fallback: Source) void {
        const source = origin(text(row, "source")) orelse fallback;
        const level = std.meta.stringToEnum(Severity, text(row, "severity")) orelse std.meta.stringToEnum(Severity, text(row, "type")) orelse .@"error";
        const detail = wire.field(row, "error") orelse row;
        const code = text(detail, "code");
        self.diagnostics.add(source, level, classify(if (code.len != 0) code else text(detail, "message")));
    }
    fn record(self: *Report, row: Value) !void {
        if (row != .object) return error.InvalidReportRecord;
        if (eq(text(row, "format"), "rho-report-v1")) return error.ExpectedOriginalReportInput;
        const kind = text(row, "type");
        if (flag(row, "requestOutcomeUnknown")) self.requestOutcomeUnknown = true;
        // Ignore cumulative turn/agent snapshots and interim deltas.
        if (eq(kind, "message") or eq(kind, "message_end")) {
            const m = wire.field(row, "message") orelse return error.InvalidReportRecord;
            const role = std.meta.stringToEnum(msg.Role, text(m, "role")) orelse return error.InvalidReportRecord;
            self.message(role, std.meta.stringToEnum(msg.Stop, text(m, "stopReason")), text(m, "errorMessage"), flag(m, "isError"), flag(m, "requestOutcomeUnknown"));
            if (wire.field(m, "diagnostics")) |list| {
                if (list == .array) for (list.array.items) |d| self.diagnostic(d, .provider);
            }
        } else if (eq(kind, "crash") or (kind.len == 0 and text(row, "kind").len != 0)) {
            switch (classify(text(row, "kind"))) {
                .terminal_lost => self.diagnostics.add(.crash, .warning, .terminal_lost),
                .fatal_error => self.diagnostics.add(.crash, .@"error", .fatal_error),
                .uncaught_exception => self.diagnostics.add(.crash, .@"error", .uncaught_exception),
                else => if (eq(kind, "crash")) self.diagnostics.add(.crash, .@"error", .other),
            }
        } else if (eq(kind, "diagnostic") or std.meta.stringToEnum(Severity, kind) != null) {
            self.diagnostic(row, .runtime);
        } else if (eq(kind, "response") and wire.field(row, "success") != null and !flag(row, "success")) {
            const failure = text(row, "error");
            if (eq(failure, "Aborted")) {
                self.diagnostics.add(.rpc, .warning, .aborted);
            } else self.diagnostics.add(.rpc, .@"error", classify(failure));
        } else if (eq(kind, "agent_settled") or eq(kind, "compaction_end") or eq(kind, "branch_summary_end")) {
            const reason = text(row, "errorMessage");
            const failure = if (reason.len != 0) reason else text(row, "error");
            const source: Source = if (eq(kind, "agent_settled")) .runtime else if (eq(kind, "compaction_end")) .compaction else .branch_summary;
            // A fatal settlement can also set aborted; never hide a session write failure.
            if (flag(row, "aborted") and (source != .runtime or eq(failure, "Aborted"))) {
                self.diagnostics.add(source, .warning, .aborted);
            } else if (failure.len != 0) self.diagnostics.add(source, .@"error", classify(failure));
        }
    }
};

const Input = struct {
    gpa: Allocator,
    report: Report = .{},
    rows: usize = 0,

    pub fn onFrame(self: *Input, _: Bytes, line: Bytes) !void {
        if (line.len == 0) return;
        try limits.check(0, line.len, limits.max.record);
        try limits.check(self.rows, 1, limits.max.tokens);
        self.rows += 1;
        if (std.mem.cutPrefix(u8, line, "rho: ")) |reason| {
            const d = &self.report.diagnostics;
            if (eq(reason, "TerminalLost")) {
                d.add(.crash, .warning, .terminal_lost);
            } else if (std.mem.cutPrefix(u8, reason, "warning: ")) |warning| {
                d.add(.runtime, .warning, classify(warning));
            } else if (std.mem.cutScalar(u8, reason, ':')) |pair| {
                if (eq(pair[0], "ResourceCollision")) {
                    d.add(.resources, .warning, .ResourceCollision);
                } else if (Report.origin(pair[0])) |source| {
                    d.add(source, .@"error", classify(std.mem.trimStart(u8, pair[1], " ")));
                } else d.add(.runtime, .@"error", .other);
            } else {
                d.add(.runtime, .@"error", classify(reason));
            }
            return;
        }
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const row = try wire.parseLimited(pool.allocator(), line, limits.max.record);
        try self.report.record(row);
    }
    fn read(self: *Input) !void {
        // Framer strips the optional CR only when dispatching a complete line.
        var stream = wire.Framer{ .kind = .jsonl, .allocator = self.gpa, .jsonl_limit = limits.max.record + 1 };
        defer stream.deinit();
        var buf: [16384]u8 = undefined;
        var total: usize = 0;
        while (true) {
            const n = try os.read(0, &buf);
            if (n == 0) break;
            try limits.check(total, n, limits.max.history);
            total += n;
            try stream.feed(buf[0..n], self);
        }
        // Without LF even a final CR belongs to the record budget.
        try limits.check(0, stream.line.items.len, limits.max.record);
        try stream.end(self);
    }
};

/// A separate management invocation. Never initialize settings, a model, credentials or a session.
pub fn run(a: Allocator, gpa: Allocator, args: []const Bytes, comptime replay: bool) !u8 {
    var port: ?u16 = null;
    if (args.len != 0) {
        if ((args.len != 2 and args.len != 4) or !eq(args[0], "--submit") or (args.len == 4 and !eq(args[2], "--confirm"))) return error.InvalidReportOptions;
        for (args[1]) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidPort;
        port = std.fmt.parseInt(u16, args[1], 10) catch return error.InvalidPort;
        if (port == 0) return error.InvalidPort;
        if (replay) return error.ReportDeliveryUnavailable;
    }
    var input = Input{ .gpa = gpa };
    if (std.c.isatty(0) == 0) try input.read();
    if (os.signalStatus() != 0) return error.Aborted;
    const body = try std.mem.concat(a, u8, &.{ try wire.encode(a, &input.report), "\n" });
    try os.write(1, body);
    if (replay or port == null) return 0;
    const url = try http.reportUrl(a, port.?);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(url);
    hash.update("\n");
    hash.update(body);
    const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
    if (args.len == 2) {
        try os.write(2, try a.print("rho: preview only; no request sent. To submit to {s}, repeat with --confirm {s}\n", .{ url, digest }));
        return 0;
    }
    if (!eq(args[3], &digest)) return error.ReportConfirmationMismatch;
    try http.submitReport(a, port.?, body);
    os.write(2, "rho: report acknowledged by the local receiver\n") catch {};
    return 0;
}

test "report groups are source-specific and never echo unknown data" {
    const t = std.testing;
    var input = Input{ .gpa = t.allocator };
    for ([_]Bytes{ "settings", "settings", "provider" }) |source| {
        var buf: [256]u8 = undefined;
        try input.onFrame("", try std.fmt.bufPrint(&buf, "{{\"type\":\"error\",\"source\":\"{s}\",\"message\":\"secret\"}}", .{source}));
    }
    const bytes = try wire.encode(t.allocator, &input.report);
    defer t.allocator.free(bytes);
    try t.expect(std.mem.find(u8, bytes, "secret") == null);
    try t.expectEqual(2, std.mem.count(u8, bytes, "\"source\""));
    try t.expect(std.mem.find(u8, bytes, "\"count\":2") != null);
}
