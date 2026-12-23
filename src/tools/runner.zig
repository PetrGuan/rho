//! The owner validates and commits a batch. Workers can only publish into their own mailbox.
// Port of Pi's agent-loop.ts prepare/execute/finalize pipeline (MIT, Earendil Inc.).
const std = @import("std");
const Span = @import("../telemetry.zig").Span;
const rt = @import("../runtime.zig");
const limits = @import("../limits.zig");
const os = @import("../platform.zig");
const msg = @import("../protocol/message.zig");
const events = @import("../protocol/events.zig");
const wire = @import("../protocol/wire.zig");
const schema = @import("schema.zig");
const reader = @import("read.zig");
pub const search = @import("search.zig");
const Path = @import("../platform/path.zig").Path;
pub const CredentialFiles = @import("../platform/path.zig").CredentialFiles;
const mutation = @import("mutation.zig");
const approval = @import("approval.zig");
const Command = @import("shell.zig").Command;
pub const WriteScope = mutation.Scope;
const EffectError = error{ WriteOutcomeUnknown, AppliedButCleanupFailed, StagingCleanupFailed, ProcessOutcomeUnknown };
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

/// A run can lose authority, never inherit a replacement project's grant. The owner
/// keeps each scope and the original cwd bytes alive until all its workers have joined.
pub const Binding = struct {
    cwd: Bytes,
    writes: ?*WriteScope,
    allowed: std.EnumSet(mutation.Kind),
    shell: bool,
    policy: approval.Policy,
    live_cwd: *const Bytes,
    live_writes: *const ?*WriteScope,

    pub fn pin(cwd: *const Bytes, writes: *const ?*WriteScope) Binding {
        return .{
            .cwd = cwd.*,
            .writes = writes.*,
            .allowed = if (writes.*) |scope| scope.allowed else .empty,
            .shell = if (writes.*) |scope| scope.shell else false,
            .policy = if (writes.*) |scope| scope.policy else .{},
            .live_cwd = cwd,
            .live_writes = writes,
        };
    }
};

pub const Tool = struct {
    declaration: msg.Declaration,
    sequential: bool = false,
    callable: bool = true,
    ctx: ?*anyopaque = null,
    prepare: ?*const fn (?*anyopaque, Allocator, *Value) anyerror!void = null,
    execute: *const fn (Context, Value) anyerror!rt.Result,

    pub fn checkAccess(self: Tool, binding: Binding) !void {
        if (!std.mem.eql(u8, binding.cwd, binding.live_cwd.*)) return error.ProjectChanged;
        if (std.mem.eql(u8, self.declaration.name, "bash")) {
            if (!std.meta.eql(self, bash)) return error.ToolIdentityChanged;
            const scope = binding.writes orelse return error.ShellNotAuthorized;
            if (!binding.shell or binding.live_writes.* != scope or !scope.shell or !std.mem.eql(u8, scope.root.cwd, binding.cwd)) return error.ShellNotAuthorized;
            _ = try binding.policy.require(scope.policy, true);
        } else if (self.execute == runShell) return error.ToolIdentityChanged;
        if (std.meta.stringToEnum(mutation.Kind, self.declaration.name)) |kind| {
            if (!std.meta.eql(self, if (kind == .write) write else edit)) return error.ToolIdentityChanged;
            const scope = binding.writes orelse return error.WriteNotAuthorized;
            if (binding.live_writes.* != scope or !binding.allowed.contains(kind)) return error.WriteNotAuthorized;
            try scope.require(binding.cwd, kind);
            _ = try binding.policy.require(scope.policy, false);
        } else if (self.execute == changeFile) return error.ToolIdentityChanged;
    }
};

pub fn searchTool(program: *search.Program) Tool {
    return .{ .declaration = search.declaration(program.kind), .execute = runSearch, .ctx = program };
}

fn runSearch(ctx: Context, args: Value) !rt.Result {
    const program: *const search.Program = @ptrCast(@alignCast(ctx.ctx.?));
    return program.run(ctx.arena, ctx.mailbox.gpa, args, ctx.cwd, ctx.credential_files, ctx.cancel);
}

pub const read: Tool = .{
    .declaration = .{
        .name = "read",
        .description = "Read a text file or image within the working directory. Text returns at most 2000 lines or 50KB. Use offset (1-based) and limit to continue.",
        .parameters = .{ .bytes =
        \\{"type":"object","required":["path"],"properties":{"path":{"type":"string"},"offset":{"type":"integer","minimum":1},"limit":{"type":"integer","minimum":0}},"additionalProperties":false}
        },
    },
    .execute = readFile,
};

pub const bash: Tool = .{
    .declaration = .{
        .name = "bash",
        .description = "Run a Bash command in the working directory. Combined output is limited to the last 2000 lines or 50 KiB. Optional positive timeout in seconds.",
        .parameters = .{ .bytes =
        \\{"type":"object","required":["command"],"properties":{"command":{"type":"string"},"timeout":{"type":"number"}},"additionalProperties":false}
        },
    },
    .sequential = true,
    .execute = runShell,
};

fn runShell(ctx: Context, _: Value) !rt.Result {
    const command = ctx.command orelse return error.ShellNotAuthorized;
    return command.run(ctx.arena, ctx.mailbox, ctx.key);
}

pub const edit: Tool = .{
    .declaration = .{
        .name = "edit",
        .description = "Edit a text file in the working directory. Each oldText must uniquely match the original file; edits must not overlap.",
        .parameters = .{ .bytes =
        \\{"type":"object","required":["path","edits"],"properties":{"path":{"type":"string"},"edits":{"type":"array","minItems":1,"maxItems":256,"items":{"type":"object","required":["oldText","newText"],"properties":{"oldText":{"type":"string"},"newText":{"type":"string"}},"additionalProperties":false}}},"additionalProperties":false}
        },
    },
    .prepare = @import("edit.zig").prepare,
    .execute = changeFile,
};

pub const write: Tool = .{
    .declaration = .{
        .name = "write",
        .description = "Create or overwrite a file with UTF-8 text inside the working directory. Creates missing parent directories.",
        .parameters = .{ .bytes =
        \\{"type":"object","required":["path","content"],"properties":{"path":{"type":"string"},"content":{"type":"string"}},"additionalProperties":false}
        },
    },
    .execute = changeFile,
};

fn changeFile(ctx: Context, _: Value) !rt.Result {
    const request = ctx.change orelse return error.WriteNotAuthorized;
    return request.run(ctx.arena, ctx.mailbox.gpa, ctx.cancel);
}

fn registered(ctx: ?*anyopaque, path: Bytes) ?Bytes {
    const files: *const reader.Snapshots = @ptrCast(@alignCast(ctx orelse return null));
    return files.get(path);
}

fn readFile(ctx: Context, args: Value) !rt.Result {
    const path = (try wire.str(args, "path")) orelse return error.MissingPath;
    const range: reader.Range = .{
        .offset = (try wire.number(args, "offset")) orelse 1,
        .limit = try wire.number(args, "limit"),
    };
    const result = if (registered(ctx.ctx, path)) |text| try reader.snapshot(ctx.arena, text, range, ctx.cancel) else try reader.read(ctx.arena, ctx.cwd, path, range, ctx.credential_files, ctx.cancel);
    if (result.image) |img| return .{ .text = result.text, .content = try ctx.arena.dupe(msg.Block, &.{ .{ .text = result.text }, .{ .image = img } }) };
    return .{ .text = result.text, .structured = .{ .text = result.text } };
}

pub const Context = struct {
    arena: Allocator,
    ctx: ?*anyopaque,
    cwd: Bytes,
    cancel: *const os.Cancel,
    mailbox: *rt.Mailbox,
    key: rt.Ticket,
    credential_files: CredentialFiles = .{},
    trace: Span = .{},
    change: ?*mutation.Request = null,
    command: ?Command = null,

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
    children: ?*Children = null,

    /// Only a synchronous owner-side after hook can request a child. An unvalidated
    /// before hook must not be able to launch another operation through this route.
    pub fn child(self: Invocation, call: msg.Call) anyerror!rt.Result {
        const scope = self.children orelse return error.ChildrenNotAvailable;
        const runner = scope.runner;
        try self.cancel.check();
        if (runner.depth >= limits.max.tasks or runner.child_count >= limits.max.blocks) return error.NestedCallLimit;
        if (call.id.len == 0 or call.id.len > 1024 or std.mem.eql(u8, call.id, self.call.id) or scope.ids.contains(call.id)) return error.InvalidChildId;
        if (runner.parallel) if (runner.lookup(call.name)) |tool| {
            if (tool.sequential) return error.SequentialChildNeedsExclusiveParent;
        };
        try scope.ids.putNoClobber(self.arena, try self.arena.dupe(u8, call.id), {});
        runner.child_count += 1;
        runner.depth += 1;
        defer runner.depth -= 1;
        const result = (try runner.dispatch(self.arena, &.{call}, self.call.id))[0];
        scope.usage = msg.Usage.combine(scope.usage, result.usage);
        return result;
    }
};

const Children = struct {
    runner: *Runner,
    usage: ?msg.Usage = null,
    ids: std.StringHashMapUnmanaged(void) = .empty,
};

pub const Patch = struct {
    text: ?Bytes = null,
    content: ?[]const msg.Block = null,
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
    change: ?*mutation.Request = null,
    command: ?Command = null,
    proposal: ?Bytes = null,
    approved: bool = false,
    write_error: ?EffectError = null,
    thread: ?std.Thread = null,
    executed: bool = false,
    oom: bool = false,
    trace: Span = .{},

    fn execute(job: *Job, ctx: Context, clock: rt.Clock) void {
        defer if (job.change) |request| request.release();
        if (ctx.cancel.stopped()) {
            ctx.mailbox.finish(ctx.key, .cancelled(), true);
            return;
        }
        job.executed = true;
        const start = rt.Timing.begin(clock);
        var outcome = job.tool.?.execute(ctx, job.args) catch |err| blk: {
            switch (err) {
                error.OutOfMemory => {
                    job.oom = true;
                    ctx.mailbox.stop();
                },
                error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.StagingCleanupFailed, error.ProcessOutcomeUnknown => |e| {
                    job.write_error = e;
                    ctx.mailbox.stop();
                },
                else => {},
            }
            break :blk rt.Result.fromError(err);
        };
        if (outcome.process_unknown) {
            job.write_error = error.ProcessOutcomeUnknown;
            ctx.mailbox.stop();
        }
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
    binding: Binding,
    credential_files: CredentialFiles = .{},
    tools: *const []const Tool,
    write_error: ?EffectError = null,
    retain_structured: bool = true,
    content_room: usize = limits.max.history,
    depth: usize = 0,
    child_count: usize = 0,
    parallel: bool = false,
    effects_blocked: bool = false,
    cancel: *os.Cancel,
    ticket: rt.Ticket,
    trace: Span = .{},
    sink: events.Sink = .{},
    hooks: Hooks = .{},
    clock: rt.Clock = .{},

    fn lookup(self: Runner, name: Bytes) ?Tool {
        for (self.tools.*) |tool| if (std.mem.eql(u8, tool.declaration.name, name)) return tool;
        return null;
    }

    fn prepare(self: Runner, job: *Job, parent: ?Bytes) !?rt.Result {
        if (self.cancel.stopped()) return .cancelled();
        if (job.call.argumentsError) |reason| return .failure(reason);
        const kind = std.meta.stringToEnum(mutation.Kind, job.call.name);
        const tool = self.lookup(job.call.name) orelse return .failure(if (kind != null) "WriteNotAuthorized" else if (std.mem.eql(u8, job.call.name, "bash")) "ShellNotAuthorized" else "Tool not found");
        if (parent != null and !tool.callable) return .failure("Tool not callable");
        try tool.checkAccess(self.binding);
        const a = job.pool.allocator();
        job.args = try schema.arguments(a, job.call);
        if (tool.prepare) |hook| try hook(tool.ctx, a, &job.args);
        var validator = try schema.Validator.init(a, tool.declaration.parameters);
        validator.validate(&job.args, true) catch |err| switch (err) {
            error.InvalidArguments => return validationFailure(job, validator.problem),
            else => return err,
        };
        if (self.hooks.before) |before| {
            if (kind) |k| _ = try mutation.Request.init(a, self.binding.writes.?, self.binding.cwd, k, job.args);
            if (tool.execute == runShell) _ = try Command.parse(self.binding.writes.?.root, job.args);
            const blocked = try before(self.hooks.ctx, .{ .call = job.call, .args = &job.args, .parent = parent, .cancel = self.cancel, .arena = a });
            if (self.cancel.stopped()) return .cancelled();
            if (blocked) |r| return .{ .text = r.text, .is_error = true, .aborted = r.aborted, .terminate = r.terminate };
            validator.validate(&job.args, false) catch |err| switch (err) {
                error.InvalidArguments => return validationFailure(job, validator.problem),
                else => return err,
            };
        }
        job.tool = tool;
        return null;
    }

    fn checkCurrent(self: Runner, job: *const Job) !void {
        const current = self.lookup(job.call.name) orelse return error.ToolIdentityChanged;
        if (!std.meta.eql(job.tool.?, current)) return error.ToolIdentityChanged;
        try current.checkAccess(self.binding);
    }

    /// Recheck the live registry, grant and rewritten arguments after *all* before hooks.
    fn authorize(self: Runner, job: *Job, siblings: bool) !void {
        const tool = job.tool orelse return;
        try self.checkCurrent(job);
        const a = job.pool.allocator();
        if (tool.execute == readFile) {
            const name = try wire.str(job.args, "path") orelse return error.MissingPath;
            if (registered(tool.ctx, name) != null) return;
            const path = try Path.parse(a, self.binding.cwd, name);
            if (siblings) if (self.binding.writes) |scope| try path.preflight(a, scope.root, .read, self.credential_files, self.cancel);
        }
        if (tool.execute == runSearch) {
            const program: *const search.Program = @ptrCast(@alignCast(tool.ctx.?));
            try program.preflight(a, job.args, self.binding.cwd, self.credential_files, self.cancel);
        }
        if (tool.execute != runShell and tool.execute != changeFile) return;
        const scope = self.binding.writes orelse return error.WriteNotAuthorized;
        const host = try self.binding.policy.require(scope.policy, tool.execute == runShell);
        if (host != null) {
            // Freeze the post-hook operation. A later hook cannot change strings behind a prompt.
            const raw = try approval.encode(a, job.args, false);
            job.args = try wire.parse(a, raw);
            var validator = try schema.Validator.init(a, tool.declaration.parameters);
            try validator.validate(&job.args, false);
        }
        if (tool.execute == runShell) {
            job.command = try Command.parse(scope.root, job.args);
            return;
        }
        const kind = std.meta.stringToEnum(mutation.Kind, job.call.name) orelse return error.ToolIdentityChanged;
        const request = try a.create(mutation.Request);
        request.* = try mutation.Request.init(a, scope, self.binding.cwd, kind, job.args);
        request.credential_files = self.credential_files;
        if (siblings or host != null) try request.path.preflight(a, scope.root, if (kind == .edit) .edit else .write, self.credential_files, self.cancel);
        job.change = request;
    }

    fn proposal(self: *Runner, job: *Job, parent: ?Bytes) !void {
        if (job.command == null and job.change == null) return;
        const scope = self.binding.writes.?;
        if (try self.binding.policy.require(scope.policy, job.command != null) == null) return;
        try scope.root.verify();
        const a = job.pool.allocator();
        const name = if (job.change) |file| try file.pinName(a, self.cancel) else null;
        job.proposal = try approval.describe(a, job.call.name, self.binding.cwd, name, job.args, parent);
    }
    fn confirm(self: *Runner, job: *Job) !void {
        const bytes = job.proposal orelse return;
        try self.cancel.check();
        try self.checkCurrent(job);
        const scope = self.binding.writes.?;
        const host = try self.binding.policy.require(scope.policy, job.command != null) orelse return error.ApprovalUnavailable;
        var question: approval.Question = .{ .operation = bytes, .shell = job.command != null };
        try host.ask(host.ctx, &question);
        try self.cancel.check();
        try self.checkCurrent(job);
        try scope.root.verify();
        if (!question.allow) return error.PermissionDenied;
        if (job.change) |file| file.host = host;
        if (job.command) |*command| command.host = host;
        job.approved = true;
    }
    fn validationFailure(job: *Job, problem: Bytes) !?rt.Result {
        // Only the model's tool result, never stderr. Keep malformed large inputs out of the reply.
        const raw = job.call.arguments.bytes;
        if (problem.len > 4096) return .failure("Invalid arguments: field path exceeds display limit");
        if (raw.len > 4096) return .failure(problem);
        return .failure(try std.fmt.allocPrint(job.pool.allocator(), "{s}\nReceived arguments: {s}", .{ problem, raw }));
    }

    fn finalize(self: *Runner, job: *Job, parent: ?Bytes, result: rt.Result) !rt.Result {
        if (job.oom) return error.OutOfMemory;
        if (!job.executed or job.write_error != null) return result;
        const after = self.hooks.after orelse return result;
        const outer = self.trace;
        self.trace = job.trace;
        defer self.trace = outer;
        var children: Children = .{ .runner = self };
        const patch = after(self.hooks.ctx, .{ .call = job.call, .args = &job.args, .parent = parent, .cancel = self.cancel, .arena = job.pool.allocator(), .children = &children }, result) catch |err| {
            if (err == error.OutOfMemory) return err;
            var failed = rt.Result.fromError(err);
            failed.duration = result.duration;
            failed.usage = msg.Usage.combine(result.usage, children.usage);
            return failed;
        };
        var out = result;
        out.usage = msg.Usage.combine(result.usage, children.usage);
        if (patch.text) |text| {
            out.text = text;
            out.content = null;
            out.structured = null;
            out.details = null;
        }
        if (patch.content) |content| {
            out.content = content;
            out.text = patch.text orelse "";
            out.structured = null;
            out.details = null;
        }
        if (patch.structured) |v| out.structured = .{ .text = v };
        out.terminate = patch.terminate orelse result.terminate;
        out.is_error = patch.is_error orelse result.is_error;
        if (!out.is_error) out.aborted = false;
        return out;
    }

    fn start(self: Runner, job: *Job, parent: ?Bytes) !void {
        job.trace = self.trace.start(.tool);
        if (parent == null) try self.sink.emit(.{ .type = .tool_execution_start, .toolCallId = job.call.id, .toolName = job.call.name, .args = job.call.arguments });
        job.immediate = self.prepare(job, parent) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => rt.Result.fromError(err),
        };
    }

    fn group(self: *Runner, arena: Allocator, jobs: []Job, results: []rt.Result, parent: ?Bytes) !void {
        const was_parallel = self.parallel;
        self.parallel = was_parallel or jobs.len > 1;
        defer self.parallel = was_parallel;
        const first = self.ticket;
        self.ticket.operation = try std.math.add(u64, first.operation, jobs.len);
        var box = try rt.Mailbox.init(self.gpa, self.cancel, first, jobs.len);
        defer box.deinit();
        // The owner can lose stdout before consuming a terminal packet. Always collect
        // recovery errors after join, and never downgrade an unknown publication.
        defer for (jobs) |*job| {
            if (job.thread) |thread| thread.join();
            if (job.write_error) |err| {
                if (self.write_error == null or err == error.WriteOutcomeUnknown or self.write_error.? == error.StagingCleanupFailed)
                    self.write_error = err;
            }
        };
        errdefer box.stop();
        for (jobs, 0..) |*job, i| {
            const key = first.at(i);
            if (job.immediate) |r| {
                box.finish(key, r, true);
                continue;
            }
            self.checkCurrent(job) catch |err| {
                box.finish(key, .fromError(err), true);
                continue;
            };
            if (job.proposal != null and !job.approved) {
                box.finish(key, .failure("PermissionDenied"), true);
                continue;
            }
            const context: Context = .{ .arena = job.pool.allocator(), .ctx = job.tool.?.ctx, .cwd = self.binding.cwd, .credential_files = self.credential_files, .cancel = self.cancel, .key = key, .mailbox = &box, .change = job.change, .command = job.command, .trace = job.trace };
            if (job.change) |request| request.reserve() catch |err| {
                box.finish(key, .fromError(err), true);
                continue;
            };
            job.thread = std.Thread.spawn(.{}, Job.execute, .{ job, context, self.clock }) catch |err| {
                if (job.change) |request| request.release();
                box.finish(key, .fromError(err), true);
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
                    // A nested invocation can reuse the slot (and target) only after actual release.
                    if (job.thread) |thread| {
                        thread.join();
                        job.thread = null;
                    }
                    var result = try self.finalize(job, parent, value);
                    result.usage = msg.Usage.combine(null, result.usage);
                    if (result.content) |blocks| {
                        const m = msg.Message{ .role = .toolResult, .content = blocks, .toolCallId = call.id, .toolName = call.name, .details = result.details };
                        const cost = msg.Entry.ownedSize(self.gpa, m) catch |err| switch (err) {
                            error.OutOfMemory => return err,
                            else => limits.max.history + 1,
                        };
                        if (cost > (if (parent == null) self.content_room else limits.max.record) or try wire.encodedSize(m) > limits.max.frame - 4096) {
                            result = .failure("Tool result exceeds image or history limit");
                        } else if (parent == null) self.content_room -= cost;
                    }
                    const text = try arena.dupe(u8, result.text);
                    // Structured output is for listeners and programmatic calls, not model history.
                    const structured = result.structured;
                    if (structured) |v| result.structured = if (!self.retain_structured and parent == null) null else switch (v) {
                        .text => |s| .{ .text = if (s.ptr == result.text.ptr and s.len == result.text.len) text else try arena.dupe(u8, s) },
                        .json => |j| .{ .json = .{ .bytes = try arena.dupe(u8, j.bytes) } },
                    };
                    if (result.details) |v| result.details = .{ .bytes = try arena.dupe(u8, v.bytes) };
                    result.text = text;
                    if (result.content) |blocks| {
                        try limits.check(0, blocks.len, limits.max.blocks);
                        for (blocks) |block| if (block != .text and block != .image) return error.InvalidToolResult;
                        const m = msg.Message{ .role = .toolResult, .content = blocks };
                        result.content = (try m.owned(arena)).content;
                    }
                    results[packet.index] = result;
                    job.trace.end(if (result.aborted) .aborted else if (result.is_error) .@"error" else .ok);
                    if (parent == null) try self.sink.emit(.{
                        .type = .tool_execution_end,
                        .toolCallId = call.id,
                        .toolName = call.name,
                        .isError = result.is_error,
                        .durationMs = result.duration,
                        .usage = result.usage,
                        .result = .{ .tool = .{ .content = result.content orelse &.{.{ .text = text }}, .structuredContent = structured, .details = result.details } },
                    });
                },
            }
        }
    }

    fn verify(self: *Runner, job: *Job, siblings: bool) !void {
        self.authorize(job, siblings) catch |err| {
            if (err == error.OutOfMemory) return err;
            job.immediate = .fromError(err);
        };
    }

    /// Preparation is ordered; execution may finish out of order. Borrowed calls must outlive dispatch.
    /// Returned results are copied into arena in source order, never worker completion order.
    pub fn dispatch(self: *Runner, arena: Allocator, calls: []const msg.Call, parent: ?Bytes) ![]rt.Result {
        try limits.check(0, calls.len, limits.max.blocks);
        var serial = false;
        // A result hook can issue a child write even if every declared sibling is read-only.
        const nested_effects = self.hooks.after != null and self.binding.writes != null;
        var mutating = false;
        for (calls, 0..) |c, i| {
            if (c.id.len == 0 or c.name.len == 0) return error.InvalidTool;
            for (calls[0..i]) |prior| if (std.mem.eql(u8, prior.id, c.id)) return error.DuplicateToolId;
            if (self.lookup(c.name)) |tool| {
                serial = serial or tool.sequential;
                mutating = mutating or tool.execute == changeFile or tool.execute == runShell;
            }
        }
        const results = try arena.alloc(rt.Result, calls.len);
        const jobs = try self.gpa.alloc(Job, calls.len);
        defer self.gpa.free(jobs);
        for (jobs, calls) |*job, call| job.* = .{ .pool = std.heap.ArenaAllocator.init(self.gpa), .call = call };
        var i: usize = 0;
        defer for (jobs[i..]) |job| job.pool.deinit();
        errdefer for (jobs[i..]) |job| job.trace.end(.@"error");
        // Nested dispatch inherits a denied outer batch. A sequential batch that
        // has not examined all siblings cannot approve additional effects either.
        const inherited = self.effects_blocked;
        defer self.effects_blocked = inherited;
        const whole_batch = !serial or mutating or calls.len == 1;
        if (whole_batch) {
            for (jobs) |*job| {
                try self.start(job, parent);
                if (job.immediate != null) self.effects_blocked = true;
            }
            if (mutating or nested_effects) {
                for (jobs) |*job| {
                    try self.verify(job, jobs.len > 1 or nested_effects);
                    if (job.immediate != null) self.effects_blocked = true;
                }
                // No question until every operation has a verified, displayable target.
                for ([_]bool{ false, true }) |ask| {
                    if (self.effects_blocked) break;
                    for (jobs) |*job| {
                        const outcome = if (ask) self.confirm(job) else self.proposal(job, parent);
                        outcome catch |err| {
                            if (err == error.OutOfMemory) return err;
                            job.immediate = .fromError(err);
                            self.effects_blocked = true;
                            break;
                        };
                    }
                }
                if (self.effects_blocked) for (jobs) |*job| {
                    if (job.immediate == null and (job.change != null or job.command != null)) job.immediate = .failure("Mutation batch rejected before execution");
                };
            }
        }
        var denied = inherited;
        while (i < calls.len) {
            const end = @min(calls.len, i + if (serial) @as(usize, 1) else limits.max.tasks);
            if (!whole_batch) {
                try self.start(&jobs[i], parent);
                if (nested_effects) try self.verify(&jobs[i], true);
                denied = denied or jobs[i].immediate != null;
                self.effects_blocked = denied or end < calls.len;
            }
            try self.group(arena, jobs[i..end], results[i..end], parent);
            for (jobs[i..end]) |job| job.pool.deinit();
            i = end;
        }
        return results;
    }
};
