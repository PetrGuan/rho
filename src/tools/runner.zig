//! The owner validates and commits a batch. Workers can only publish into their own mailbox.
// Port of Pi's agent-loop.ts prepare/execute/finalize pipeline (MIT, Earendil Inc.).
const std = @import("std");
const rt = @import("../runtime.zig");
const limits = @import("../limits.zig");
const os = @import("../platform.zig");
const msg = @import("../protocol/message.zig");
const events = @import("../protocol/events.zig");
const wire = @import("../protocol/wire.zig");
const schema = @import("schema.zig");
const reader = @import("read.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

pub const Tool = struct {
    declaration: msg.Declaration,
    sequential: bool = false,
    callable: bool = true,
    ctx: ?*anyopaque = null,
    prepare: ?*const fn (?*anyopaque, Allocator, *Value) anyerror!void = null,
    execute: *const fn (Context, Value) anyerror!rt.Result,
};

pub const read: Tool = .{
    .declaration = .{
        .name = "read",
        .description = "Read a text file within the working directory. Returns at most 2000 lines or 50KB. Use offset (1-based) and limit to continue.",
        .parameters = .{ .bytes =
        \\{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"offset":{"type":"integer","minimum":1},"limit":{"type":"integer","minimum":0}},"additionalProperties":false}
        },
    },
    .execute = readFile,
};

fn readFile(ctx: Context, args: Value) !rt.Result {
    const path = (try wire.str(args, "path")) orelse return error.MissingPath;
    const result = try reader.read(ctx.arena, ctx.cwd, path, .{
        .offset = (try wire.number(args, "offset")) orelse 1,
        .limit = try wire.number(args, "limit"),
    }, ctx.cancel);
    return .{ .text = result.text, .structured = result.text };
}

pub const Context = struct {
    arena: Allocator,
    ctx: ?*anyopaque,
    cwd: Bytes,
    cancel: *const os.Cancel,
    mailbox: *rt.Mailbox,
    key: rt.Ticket,

    /// Borrowed by execute only. The mailbox takes a copy before this call returns.
    pub fn update(self: Context, partial: Bytes) !void {
        try self.mailbox.post(self.key, partial);
    }
};

pub const Invocation = struct {
    arena: Allocator,
    parent: ?Bytes,
    call: msg.Call,
    args: *Value,
    cancel: *os.Cancel,
};

pub const Patch = struct {
    text: ?Bytes = null,
    structured: ?Bytes = null,
    is_error: ?bool = null,
    terminate: ?bool = null,
};

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    before: ?*const fn (?*anyopaque, Invocation) anyerror!?rt.Result = null,
    after: ?*const fn (?*anyopaque, Invocation, rt.Result) anyerror!Patch = null,
};

const Job = struct {
    pool: std.heap.ArenaAllocator,
    call: msg.Call,
    args: Value = .null,
    tool: ?Tool = null,
    immediate: ?rt.Result = null,
    thread: ?std.Thread = null,
    executed: bool = false,
    oom: bool = false,

    fn execute(job: *Job, ctx: Context, clock: rt.Clock) void {
        if (ctx.cancel.stopped()) {
            ctx.mailbox.finish(ctx.key, .failure("Operation aborted"), true);
            return;
        }
        job.executed = true;
        const start = rt.Timing.begin(clock);
        var outcome = job.tool.?.execute(ctx, job.args) catch |err| blk: {
            if (err == error.OutOfMemory) job.oom = true;
            break :blk rt.Result.failure(@errorName(err));
        };
        outcome.duration = start.elapsed(clock, outcome.timestamp, outcome.duration);
        ctx.mailbox.finish(ctx.key, outcome, true);
    }
};

pub fn terminated(results: []const rt.Result) bool {
    for (results) |r| if (!r.terminate) return false;
    return results.len != 0;
}

pub const Runner = struct {
    gpa: Allocator,
    cwd: Bytes,
    tools: []const Tool,
    cancel: *os.Cancel,
    ticket: rt.Ticket,
    sink: events.Sink = .{},
    hooks: Hooks = .{},
    clock: rt.Clock = .{},

    fn lookup(self: Runner, name: Bytes) ?Tool {
        for (self.tools) |tool| if (std.mem.eql(u8, tool.declaration.name, name)) return tool;
        return null;
    }

    fn prepare(self: Runner, job: *Job, parent: ?Bytes) !?rt.Result {
        if (self.cancel.stopped()) return .failure("Operation aborted");
        if (job.call.argumentsError) |reason| return .failure(reason);
        const tool = self.lookup(job.call.name) orelse return .failure("Tool not found");
        if (parent != null and !tool.callable) return .failure("Tool not callable");
        const a = job.pool.allocator();
        job.args = try schema.arguments(a, job.call);
        if (tool.prepare) |hook| try hook(tool.ctx, a, &job.args);
        var validator = try schema.Validator.init(a, tool.declaration.parameters);
        validator.validate(&job.args, true) catch |err| switch (err) {
            error.InvalidArguments => return validationFailure(job, validator.problem),
            else => return err,
        };
        if (self.hooks.before) |before| {
            const blocked = try before(self.hooks.ctx, .{ .call = job.call, .args = &job.args, .parent = parent, .cancel = self.cancel, .arena = a });
            if (self.cancel.stopped()) return .failure("Operation aborted");
            if (blocked) |r| return .{ .text = r.text, .is_error = true, .terminate = r.terminate };
            validator.validate(&job.args, false) catch |err| switch (err) {
                error.InvalidArguments => return validationFailure(job, validator.problem),
                else => return err,
            };
        }
        job.tool = tool;
        return null;
    }

    fn validationFailure(job: *Job, problem: Bytes) !?rt.Result {
        // Only the model's tool result, never stderr. Keep malformed large inputs out of the reply.
        const raw = job.call.arguments.bytes;
        if (raw.len > 4096) return .failure(problem);
        return .failure(try std.fmt.allocPrint(job.pool.allocator(), "{s}\nReceived arguments: {s}", .{ problem, raw }));
    }

    fn finalize(self: Runner, job: *Job, parent: ?Bytes, result: rt.Result) !rt.Result {
        if (job.oom) return error.OutOfMemory;
        if (!job.executed) return result;
        const after = self.hooks.after orelse return result;
        const patch = after(self.hooks.ctx, .{ .call = job.call, .args = &job.args, .parent = parent, .cancel = self.cancel, .arena = job.pool.allocator() }, result) catch |err| {
            if (err == error.OutOfMemory) return err;
            var failed = rt.Result.failure(@errorName(err));
            failed.duration = result.duration;
            return failed;
        };
        var out = result;
        if (patch.text) |text| {
            out.text = text;
            out.structured = null;
        }
        if (patch.structured) |v| out.structured = v;
        out.terminate = patch.terminate orelse result.terminate;
        out.is_error = patch.is_error orelse result.is_error;
        return out;
    }

    fn start(self: Runner, job: *Job, parent: ?Bytes) !void {
        if (parent == null) try self.sink.emit(.{ .type = .tool_execution_start, .toolCallId = job.call.id, .toolName = job.call.name, .args = job.call.arguments });
        job.immediate = self.prepare(job, parent) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => rt.Result.failure(@errorName(err)),
        };
    }

    fn group(self: *Runner, arena: Allocator, jobs: []Job, results: []rt.Result, parent: ?Bytes) !void {
        const first = self.ticket;
        self.ticket.operation = try std.math.add(u64, first.operation, jobs.len);
        var box = try rt.Mailbox.init(self.gpa, self.cancel, first, jobs.len);
        defer box.deinit();
        defer for (jobs) |job| if (job.thread) |thread| thread.join();
        errdefer box.stop();
        for (jobs, 0..) |*job, i| {
            const key = first.at(i);
            if (job.immediate) |r| {
                box.finish(key, r, true);
                continue;
            }
            const context: Context = .{ .arena = job.pool.allocator(), .ctx = job.tool.?.ctx, .cwd = self.cwd, .cancel = self.cancel, .key = key, .mailbox = &box };
            job.thread = std.Thread.spawn(.{}, Job.execute, .{ job, context, self.clock }) catch |err| {
                box.finish(key, .failure(@errorName(err)), true);
                continue;
            };
        }
        while (box.next()) |packet| {
            defer packet.deinit(self.gpa);
            const job = &jobs[packet.index];
            const call = job.call;
            switch (packet.content) {
                .update => |text| if (parent == null) try self.sink.emit(.{
                    .type = .tool_execution_update,
                    .toolCallId = call.id,
                    .toolName = call.name,
                    .partialResult = .{ .content = &.{.{ .text = text }} },
                }),
                .terminal => |value| {
                    var result = try self.finalize(job, parent, value);
                    const text = try arena.dupe(u8, result.text);
                    if (result.structured) |value_copy| result.structured = if (value_copy.ptr == result.text.ptr and value_copy.len == result.text.len) text else try arena.dupe(u8, value_copy);
                    result.text = text;
                    results[packet.index] = result;
                    if (parent == null) try self.sink.emit(.{
                        .type = .tool_execution_end,
                        .toolCallId = call.id,
                        .toolName = call.name,
                        .isError = result.is_error,
                        .durationMs = result.duration,
                        .result = .{ .content = &.{.{ .text = text }}, .structuredContent = result.structured },
                    });
                },
            }
        }
    }

    /// Preparation is ordered; execution may finish out of order. Borrowed calls must outlive dispatch.
    /// Returned results are copied into arena in source order, never worker completion order.
    pub fn dispatch(self: *Runner, arena: Allocator, calls: []const msg.Call, parent: ?Bytes) ![]rt.Result {
        try limits.check(0, calls.len, limits.max.blocks);
        var serial = false;
        for (calls, 0..) |c, i| {
            if (c.id.len == 0 or c.name.len == 0) return error.InvalidTool;
            for (calls[0..i]) |prior| if (std.mem.eql(u8, prior.id, c.id)) return error.DuplicateToolId;
            if (self.lookup(c.name)) |tool| serial = serial or tool.sequential;
        }
        const results = try arena.alloc(rt.Result, calls.len);
        const jobs = try self.gpa.alloc(Job, calls.len);
        defer self.gpa.free(jobs);
        for (jobs, calls) |*job, call| job.* = .{ .pool = std.heap.ArenaAllocator.init(self.gpa), .call = call };
        defer for (jobs) |job| job.pool.deinit();
        if (!serial) for (jobs) |*job| try self.start(job, parent);
        var i: usize = 0;
        while (i < calls.len) {
            const end = @min(calls.len, i + if (serial) @as(usize, 1) else limits.max.tasks);
            if (serial) try self.start(&jobs[i], parent);
            try self.group(arena, jobs[i..end], results[i..end], parent);
            i = end;
        }
        return results;
    }
};
