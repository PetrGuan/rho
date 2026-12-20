const std = @import("std");
const t = std.testing;
const rt = @import("../runtime.zig");
const os = @import("../platform.zig");
const tools = @import("runner.zig");
const events = @import("../protocol/events.zig");
const msg = @import("../protocol/message.zig");
const Value = std.json.Value;
const example: msg.Call = .{ .id = "a", .name = "probe", .arguments = .{ .bytes = "{\"n\":\"42\"}" } };

const Owner = struct {
    cwd: []const u8 = ".",
    registry: []const tools.Tool,
    writes: ?*tools.WriteScope = null,
};

fn runner(cancel: *os.Cancel, owner: *const Owner) tools.Runner {
    return .{ .gpa = t.allocator, .tools = &owner.registry, .binding = .pin(&owner.cwd, &owner.writes), .cancel = cancel, .ticket = .{ .generation = 1, .run = 3, .operation = 10 } };
}

const Trace = struct {
    steps: std.ArrayList(u8) = .empty,
    mode: enum { normal, block, cancel, mutate, fail, replace, bad, cancel_second } = .normal,
    ticks: i64 = 0,
    nested: bool = false,
    notifications: usize = 0,

    fn get(ptr: ?*anyopaque) *Trace {
        return @ptrCast(@alignCast(ptr.?));
    }
    fn now(ptr: ?*anyopaque) i64 {
        return get(ptr).ticks;
    }
    fn mark(self: *Trace, ch: u8) !void {
        try self.steps.append(t.allocator, ch);
    }
    fn prepare(ptr: ?*anyopaque, _: std.mem.Allocator, args: *Value) !void {
        try get(ptr).mark('p');
        if (args.object.get("n")) |n| try t.expect(n == .string);
    }
    fn before(ptr: ?*anyopaque, inv: tools.Invocation) !?rt.Result {
        const self = get(ptr);
        self.nested = inv.parent != null;
        try self.mark('b');
        const n = inv.args.object.getPtr("n").?;
        try t.expectEqual(42, n.integer);
        self.ticks += 10;
        switch (self.mode) {
            .cancel => inv.cancel.stop(),
            .cancel_second => if (inv.call.id[0] == 'b') {
                inv.cancel.stop();
            },
            .block => return .{ .text = "refused", .is_error = true, .terminate = true },
            .bad => n.* = .null,
            .mutate => n.* = .{ .integer = 9 },
            else => {},
        }
        return null;
    }
    fn execute(ctx: tools.Context, args: Value) !rt.Result {
        const self = get(ctx.ctx);
        try self.mark('x');
        if (self.mode == .mutate) try t.expectEqual(9, args.object.get("n").?.integer);
        self.ticks += 7;
        if (self.mode == .fail) return error.ExecutionFailed;
        return .{ .text = "original", .structured = .{ .text = "raw" } };
    }
    fn after(ptr: ?*anyopaque, _: tools.Invocation, result: rt.Result) !tools.Patch {
        const self = get(ptr);
        try self.mark('a');
        try t.expectEqual(7, result.duration.?);
        self.ticks += 20;
        if (self.mode == .fail) return .{};
        return .{ .text = "replaced", .structured = if (self.mode == .replace) "new" else null };
    }
    fn notify(ptr: *anyopaque, _: events.Event) !void {
        get(ptr).notifications += 1;
    }
};

const probe: msg.Declaration = .{ .name = "probe", .description = "test", .parameters = .{ .bytes =
    \\{"type":"object","required":["n"],"properties":{"n":{"type":"integer"}}}
} };

test "top-level and nested calls share validation and hooks; no events leak out of nested calls" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var trace: Trace = .{};
    defer trace.steps.deinit(t.allocator);
    var cancel: os.Cancel = .{};
    const tool: tools.Tool = .{ .declaration = probe, .ctx = &trace, .prepare = Trace.prepare, .execute = Trace.execute };
    var r = runner(&cancel, &.{ .registry = &.{tool} });
    r.clock = .{ .ctx = &trace, .get = Trace.now };
    r.hooks = .{ .ctx = &trace, .before = Trace.before, .after = Trace.after };
    r.sink.listeners = &.{.{ .ctx = &trace, .notify = Trace.notify }};
    for ([_]?[]const u8{ null, "parent" }) |parent| {
        for ([_]@TypeOf(trace.mode){ .normal, .replace, .mutate, .block, .bad, .fail, .cancel }) |mode| {
            trace.steps.clearRetainingCapacity();
            trace.notifications = 0;
            trace.mode = mode;
            const out = (try r.dispatch(a, &.{example}, parent))[0];
            try t.expectEqual(parent != null, trace.nested);
            try t.expectEqual(@as(usize, if (parent == null) 2 else 0), trace.notifications);
            if (mode == .block or mode == .bad or mode == .cancel) {
                try t.expectEqualStrings("pb", trace.steps.items);
                try t.expect(out.is_error and out.duration == null);
                if (mode == .bad) try t.expect(std.mem.endsWith(u8, out.text, example.arguments.bytes));
            } else {
                try t.expectEqualStrings("pbxa", trace.steps.items);
                try t.expectEqual(7, out.duration.?);
                try t.expectEqual(mode == .fail, out.is_error);
                if (mode == .replace) try t.expectEqualStrings("new", out.structured.?.text) else try t.expect(out.structured == null);
            }
        }
        trace.steps.clearRetainingCapacity();
        try t.expect((try r.dispatch(a, &.{example}, parent))[0].is_error);
        cancel = .{};
        var bad = example;
        bad.name = "not-registered";
        try t.expect((try r.dispatch(a, &.{bad}, parent))[0].is_error);
        try t.expectEqual(0, trace.steps.items.len);
        bad = example;
        bad.arguments.bytes = "{}";
        try t.expectEqualStrings("n: missing\nReceived arguments: {}", (try r.dispatch(a, &.{bad}, parent))[0].text);
        try t.expectEqualStrings("p", trace.steps.items);
    }
    trace.steps.clearRetainingCapacity();
    trace.mode = .cancel_second;
    var other = example;
    other.id = "b";
    const results = try r.dispatch(a, &.{ example, other }, null);
    try t.expectEqualStrings("pbpb", trace.steps.items);
    try t.expect(results[0].is_error and results[1].is_error);
}

test "an after hook can recover a tool abort without leaving an aborted span" {
    const Recover = struct {
        fn execute(_: tools.Context, _: Value) !rt.Result {
            return error.Aborted;
        }
        fn after(_: ?*anyopaque, _: tools.Invocation, result: rt.Result) !tools.Patch {
            try t.expect(result.aborted and result.is_error);
            return .{ .text = "recovered", .is_error = false };
        }
    };
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var cancel: os.Cancel = .{};
    const tool: tools.Tool = .{ .declaration = probe, .execute = Recover.execute };
    var r = runner(&cancel, &.{ .registry = &.{tool} });
    const telemetry = @import("../telemetry.zig");
    var rows: [2]telemetry.Record = undefined;
    var memory = telemetry.Memory.init(&rows, &.{});
    defer memory.deinit();
    r.trace = memory.context();
    const aborted = (try r.dispatch(pool.allocator(), &.{example}, null))[0];
    try t.expect(aborted.is_error and aborted.aborted);
    r.hooks.after = Recover.after;
    const final = (try r.dispatch(pool.allocator(), &.{example}, null))[0];
    try t.expectEqualStrings("recovered", final.text);
    try t.expect(!final.is_error);
    var copy: [2]telemetry.Record = undefined;
    const records = (try memory.snapshot(&copy, &.{})).spans;
    try t.expectEqual(.aborted, records[0].status.?);
    try t.expectEqual(.ok, records[1].status.?);
    try t.expect(!final.aborted);
}

test "a later sibling's cancellation cannot relabel a previously rejected call" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var trace: Trace = .{ .mode = .cancel_second };
    defer trace.steps.deinit(t.allocator);
    var cancel: os.Cancel = .{};
    const tool: tools.Tool = .{ .declaration = probe, .ctx = &trace, .prepare = Trace.prepare, .execute = Trace.execute };
    var r = runner(&cancel, &.{ .registry = &.{tool} });
    r.hooks = .{ .ctx = &trace, .before = Trace.before };
    const telemetry = @import("../telemetry.zig");
    var rows: [3]telemetry.Record = undefined;
    var memory = telemetry.Memory.init(&rows, &.{});
    defer memory.deinit();
    r.trace = memory.context();
    var bad = example;
    bad.name = "absent";
    var other = example;
    other.id = "b";
    var last = example;
    last.id = "c";
    const results = try r.dispatch(pool.allocator(), &.{ bad, other, last }, null);
    try t.expectEqualStrings("Tool not found", results[0].text);
    for (results[1..]) |one| try t.expectEqualStrings("Operation aborted", one.text);
    var copy: [3]telemetry.Record = undefined;
    const records = (try memory.snapshot(&copy, &.{})).spans;
    try t.expectEqual(.@"error", records[0].status.?);
    for (records[1..]) |row| try t.expectEqual(.aborted, row.status.?);
}

test "cancellation by another thread during a blocked preflight does not reach execute" {
    const Pause = struct {
        gate: rt.Gate = .{},
        ready: bool = false,
        cancel: *os.Cancel,

        fn hook(p: ?*anyopaque, _: tools.Invocation) !?rt.Result {
            const self: *@This() = @ptrCast(@alignCast(p.?));
            self.gate.lock();
            defer self.gate.unlock();
            self.ready = true;
            self.gate.wake();
            while (!self.cancel.stopped()) self.gate.wait();
            return null;
        }
        fn cancelWhileWaiting(self: *@This()) void {
            self.gate.lock();
            defer self.gate.unlock();
            while (!self.ready) self.gate.wait();
            self.cancel.stop();
            self.gate.wake();
        }
        fn forbidden(_: tools.Context, _: Value) !rt.Result {
            @panic("cancelled call executed");
        }
    };
    var cancel: os.Cancel = .{};
    var pause: Pause = .{ .cancel = &cancel };
    defer pause.gate.deinit();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var r = runner(&cancel, &.{ .registry = &.{.{ .declaration = probe, .execute = Pause.forbidden }} });
    r.hooks = .{ .before = Pause.hook, .ctx = &pause };
    const thread = try std.Thread.spawn(.{}, Pause.cancelWhileWaiting, .{&pause});
    defer thread.join();
    const result = (try r.dispatch(pool.allocator(), &.{example}, "parent"))[0];
    try t.expect(result.is_error);
    try t.expectEqualStrings("Operation aborted", result.text);
}

test "one sequential tool serializes the entire group, including hooks" {
    var trace: Trace = .{};
    defer trace.steps.deinit(t.allocator);
    var cancel: os.Cancel = .{};
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const first: tools.Tool = .{ .declaration = probe, .ctx = &trace, .prepare = Trace.prepare, .execute = Trace.execute };
    var second = first;
    second.declaration.name = "serial";
    second.sequential = true;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", pool.allocator());
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .initOne(.write) };
    defer scope.queue.gate.deinit();
    for ([_]?*tools.WriteScope{ null, &scope }) |grant| {
        trace.steps.clearRetainingCapacity();
        const owner: Owner = .{ .registry = &.{ first, second, tools.write }, .writes = grant, .cwd = cwd };
        var r = runner(&cancel, &owner);
        r.clock = .{ .ctx = &trace, .get = Trace.now };
        r.hooks = .{ .ctx = &trace, .before = Trace.before, .after = Trace.after };
        var other = example;
        other.name = "serial";
        other.id = "b";
        const out = try r.dispatch(pool.allocator(), &.{ example, other }, null);
        try t.expectEqualStrings("pbxapbxa", trace.steps.items);
        try t.expect(!out[0].is_error and !out[1].is_error);
    }
}

test "a denied outer effect batch cannot be reintroduced by a sibling's nested result hook" {
    const Client = struct {
        const child: msg.Call = .{ .id = "child", .name = "write", .arguments = .{ .bytes = "{\"path\":\"hidden\",\"content\":\"unexpected\"}" } };
        fn run(_: tools.Context, _: Value) !rt.Result {
            return .{ .text = "ok", .usage = .{ .input = std.math.maxInt(u64) } };
        }
        fn before(_: ?*anyopaque, inv: tools.Invocation) !?rt.Result {
            try t.expectError(error.ChildrenNotAvailable, inv.child(child));
            return null;
        }
        fn after(_: ?*anyopaque, inv: tools.Invocation, _: rt.Result) !tools.Patch {
            if (inv.parent == null and std.mem.eql(u8, inv.call.name, "probe") and !std.mem.eql(u8, inv.call.id, "plain")) {
                const result = try inv.child(child);
                return .{ .text = result.text, .is_error = result.is_error };
            }
            return .{};
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .initOne(.write) };
    defer scope.queue.gate.deinit();
    var cancel: os.Cancel = .{};
    const owner: Owner = .{ .cwd = cwd, .writes = &scope, .registry = &.{ tools.read, tools.write, .{ .declaration = probe, .execute = Client.run } } };
    var r = runner(&cancel, &owner);
    const raw = (try r.dispatch(a, &.{example}, null))[0];
    try t.expect(raw.usage.?.overflowed.?);
    try t.expectEqual(std.math.maxInt(i64), raw.usage.?.input);
    r.hooks = .{ .before = Client.before, .after = Client.after };
    const valid: msg.Call = .{ .id = "b", .name = "write", .arguments = .{ .bytes = "{\"path\":\"top\",\"content\":\"also wrong\"}" } };
    const invalid: msg.Call = .{ .id = "c", .name = "write", .arguments = .{ .bytes = "{}" } };
    const result = try r.dispatch(a, &.{ example, valid, invalid }, null);
    for (result) |out| try t.expect(out.is_error);
    try t.expectEqualStrings("Mutation batch rejected before execution", result[0].text);
    for ([_][]const u8{ "top", "hidden" }) |name| try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, name, .{}));
    const outside: msg.Call = .{ .id = "bad-read", .name = "read", .arguments = .{ .bytes = "{\"path\":\"../outside\"}" } };
    const no_writers = try r.dispatch(a, &.{ example, outside }, null);
    try t.expectEqualStrings("Mutation batch rejected before execution", no_writers[0].text);
    try t.expectEqualStrings("OutsideWorktree", no_writers[1].text);
    var sequential = owner.registry[2];
    sequential.sequential = true;
    const serial_owner: Owner = .{ .registry = &.{ sequential, tools.read, tools.write }, .writes = &scope, .cwd = cwd };
    var serial = runner(&cancel, &serial_owner);
    serial.hooks = r.hooks;
    const guarded = try serial.dispatch(a, &.{ example, outside }, null);
    try t.expectEqualStrings("Mutation batch rejected before execution", guarded[0].text);
    const late = try serial.dispatch(a, &.{ outside, example }, null);
    try t.expectEqualStrings("Mutation batch rejected before execution", late[1].text);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "hidden", .{}));
    var plain = example;
    plain.id = "plain";
    const allowed = try serial.dispatch(a, &.{ plain, example }, null);
    try t.expect(!allowed[0].is_error and !allowed[1].is_error);
    try t.expectEqualStrings("unexpected", try tmp.dir.readFileAlloc(t.io, "hidden", a, .limited(32)));
}

test "write authorization is scoped, rechecked after hooks and required for nested calls" {
    const Rewrite = struct {
        mode: enum { escape, project, redirect, new_grant, identity, revoke, valid, cancel },
        owner: *Owner,
        other: *tools.WriteScope,
        renewed: *tools.WriteScope,

        fn before(ptr: ?*anyopaque, inv: tools.Invocation) !?rt.Result {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            switch (self.mode) {
                .escape => inv.args.object.getPtr("path").?.* = .{ .string = "../escape" },
                .project => self.owner.cwd = "/another/project",
                .redirect => {
                    self.owner.cwd = self.other.root.cwd;
                    self.owner.writes = self.other;
                },
                .new_grant => self.owner.writes = self.renewed,
                .identity => self.owner.registry = &.{},
                .revoke => self.owner.writes = null,
                .valid => inv.args.object.getPtr("path").?.* = .{ .string = "actual" },
                .cancel => inv.cancel.stop(),
            }
            return null;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .initOne(.write) };
    defer scope.queue.gate.deinit();
    var other = t.tmpDir(.{});
    defer other.cleanup();
    var second: tools.WriteScope = .{ .root = .{ .cwd = try other.dir.realPathFileAlloc(t.io, ".", a), .fd = other.dir.handle }, .allowed = .initOne(.write) };
    defer second.queue.gate.deinit();
    var renewed: tools.WriteScope = .{ .root = scope.root, .allowed = .initOne(.write) };
    defer renewed.queue.gate.deinit();
    const call: msg.Call = .{ .id = "w", .name = "write", .arguments = .{ .bytes = "{\"path\":\"proposed\",\"content\":\"ok\"}" } };
    const edit: msg.Call = .{ .id = "e", .name = "edit", .arguments = .{ .bytes = "{\"path\":\"actual\",\"oldText\":\"ok\",\"newText\":\"bad\"}" } };
    for ([_]?[]const u8{ null, "parent" }) |parent| {
        var cancel: os.Cancel = .{};
        var owner: Owner = .{ .registry = &.{ tools.write, tools.edit }, .cwd = cwd };
        var r = runner(&cancel, &owner);
        try t.expectEqualStrings("WriteNotAuthorized", (try r.dispatch(a, &.{call}, parent))[0].text);
        owner.writes = &scope;
        r = runner(&cancel, &owner);
        try t.expectEqualStrings("WriteNotAuthorized", (try r.dispatch(a, &.{edit}, parent))[0].text);
        for ([_]@FieldType(Rewrite, "mode"){ .escape, .project, .redirect, .new_grant, .identity, .revoke, .cancel, .valid }) |mode| {
            var rewrite: Rewrite = .{ .mode = mode, .owner = &owner, .other = &second, .renewed = &renewed };
            cancel = .{};
            owner = .{ .writes = &scope, .registry = &.{tools.write}, .cwd = cwd };
            r.hooks = .{ .ctx = &rewrite, .before = Rewrite.before };
            const result = (try r.dispatch(a, &.{call}, parent))[0];
            try t.expectEqual(mode != .valid, result.is_error);
            if (mode != .valid) try t.expect(result.duration == null);
            try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "proposed", .{}));
            try t.expectError(error.FileNotFound, other.dir.statFile(t.io, "proposed", .{}));
        }
        try t.expectEqualStrings("ok", try tmp.dir.readFileAlloc(t.io, "actual", a, .limited(32)));
        try tmp.dir.deleteFile(t.io, "actual");
    }
}

test "one-shot approval sees the rewritten nested target and cannot be removed or transferred" {
    const Host = struct {
        scope: *tools.WriteScope,
        mode: enum { gone, policy, deny, approve },
        active: bool = true,
        asked: usize = 0,
        fn alive(p: *anyopaque) bool {
            const h: *@This() = @ptrCast(@alignCast(p));
            return h.active;
        }
        fn rewrite(_: ?*anyopaque, inv: tools.Invocation) !?rt.Result {
            inv.args.object.getPtr("path").?.* = .{ .string = "final" };
            return null;
        }
        fn approve(p: *anyopaque, request: *@import("approval.zig").Question) !void {
            const h: *@This() = @ptrCast(@alignCast(p));
            h.asked += 1;
            try t.expect(std.mem.find(u8, request.operation, "/final\"") != null);
            try t.expect(std.mem.find(u8, request.operation, "proposed") == null);
            try t.expect(std.mem.find(u8, request.operation, "\"parentToolCallId\":\"parent\"") != null);
            request.allow = h.mode != .deny;
            if (h.mode == .gone) h.active = false;
            if (h.mode == .policy) h.scope.policy.files = false;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .initOne(.write) };
    defer scope.queue.gate.deinit();
    const owner: Owner = .{ .registry = &.{tools.write}, .writes = &scope, .cwd = cwd };
    var cancel: os.Cancel = .{};
    const call: msg.Call = .{ .id = "a", .name = "write", .arguments = .{ .bytes = "{\"path\":\"proposed\",\"content\":\"one\"}" } };
    for ([_]@FieldType(Host, "mode"){ .gone, .policy, .deny, .approve }) |mode| {
        var h: Host = .{ .scope = &scope, .mode = mode };
        scope.policy = .{ .files = true, .host = .{ .ctx = &h, .ask = Host.approve, .alive = Host.alive } };
        var r = runner(&cancel, &owner);
        r.hooks.before = Host.rewrite;
        const result = (try r.dispatch(a, &.{call}, "parent"))[0];
        try t.expectEqual(1, h.asked);
        try t.expectEqual(mode != .approve, result.is_error);
        try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "proposed", .{}));
        if (mode != .approve) try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "final", .{}));
    }
    try t.expectEqualStrings("one", try tmp.dir.readFileAlloc(t.io, "final", a, .limited(32)));
}

test "broadening the live scope cannot grant a new tool to the active batch" {
    const Broaden = struct {
        fn before(ptr: ?*anyopaque, _: tools.Invocation) !?rt.Result {
            const scope: *tools.WriteScope = @ptrCast(@alignCast(ptr.?));
            scope.allowed.insert(.write);
            return null;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "x", .data = "old" });
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .initOne(.edit) };
    defer scope.queue.gate.deinit();
    var cancel: os.Cancel = .{};
    var r = runner(&cancel, &.{ .registry = &.{ tools.edit, tools.write }, .cwd = cwd, .writes = &scope });
    r.hooks = .{ .ctx = &scope, .before = Broaden.before };
    const calls = [_]msg.Call{
        .{ .id = "e", .name = "edit", .arguments = .{ .bytes = "{\"path\":\"x\",\"oldText\":\"old\",\"newText\":\"new\"}" } },
        .{ .id = "w", .name = "write", .arguments = .{ .bytes = "{\"path\":\"y\",\"content\":\"never\"}" } },
    };
    const results = try r.dispatch(a, &calls, null);
    try t.expect(scope.allowed.contains(.write) and results[0].is_error and results[1].is_error);
    try t.expectEqualStrings("WriteNotAuthorized", results[1].text);
    try t.expectEqualStrings("old", try tmp.dir.readFileAlloc(t.io, "x", a, .limited(16)));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "y", .{}));
}

test "nested shell calls cannot inherit a later grant or start after revocation or rewriting" {
    const Hook = struct {
        scope: *tools.WriteScope,
        revoke: bool,
        fn before(p: ?*anyopaque, inv: tools.Invocation) !?rt.Result {
            const self: *@This() = @ptrCast(@alignCast(p.?));
            if (self.revoke) self.scope.shell = false else inv.args.object.getPtr("command").?.* = .{ .string = "bad\x00command" };
            return null;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var scope: tools.WriteScope = .{ .root = .{ .cwd = cwd, .fd = tmp.dir.handle }, .allowed = .full };
    defer scope.queue.gate.deinit();
    var cancel: os.Cancel = .{};
    const owner: Owner = .{ .registry = &.{tools.bash}, .cwd = cwd, .writes = &scope };
    const cmd: msg.Call = .{ .id = "b", .name = "bash", .arguments = .{ .bytes = "{\"command\":\"echo no > marker\"}" } };
    var ungranted = runner(&cancel, &owner);
    scope.shell = true;
    try t.expectEqualStrings("ShellNotAuthorized", (try ungranted.dispatch(a, &.{cmd}, "parent"))[0].text);
    for ([_]bool{ false, true }) |revoke| {
        var h: Hook = .{ .scope = &scope, .revoke = revoke };
        var r = runner(&cancel, &owner);
        r.hooks = .{ .ctx = &h, .before = Hook.before };
        const result = (try r.dispatch(a, &.{cmd}, "parent"))[0];
        try t.expect(result.is_error and result.duration == null);
        try t.expectEqualStrings(if (revoke) "ShellNotAuthorized" else "InvalidCommand", result.text);
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "marker", .{}));
}

test "a later read cannot rebase an absolute path after a project change" {
    const Switch = struct {
        owner: *Owner,
        next: []const u8,

        fn after(ptr: ?*anyopaque, _: tools.Invocation, _: rt.Result) !tools.Patch {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.owner.cwd = self.next;
            return .{};
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zigversion", .data = "different" });
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const other = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    var owner: Owner = .{ .cwd = try os.cwd(&buf), .registry = &.{tools.read} };
    var change: Switch = .{ .owner = &owner, .next = other };
    var cancel: os.Cancel = .{};
    var r = runner(&cancel, &owner);
    r.hooks = .{ .ctx = &change, .after = Switch.after };
    var calls: [5]msg.Call = undefined;
    for (&calls, [_][]const u8{ "a", "b", "c", "d", "e" }) |*call, id| {
        call.* = .{ .id = id, .name = "read", .arguments = .{ .bytes = "{\"path\":\".zigversion\"}" } };
    }
    calls[4].arguments.bytes = try @import("../protocol/wire.zig").encode(a, .{ .path = try std.fs.path.join(a, &.{ other, ".zigversion" }) });
    const results = try r.dispatch(a, &calls, null);
    for (results[0..4]) |result| try t.expect(!result.is_error);
    try t.expect(results[4].is_error);
    try t.expectEqualStrings("ProjectChanged", results[4].text);
}

test "joining simultaneous write failures keeps the unknown outcome over a cleanup warning" {
    const Pair = struct {
        gate: rt.Gate = .{},
        arrived: usize = 0,

        fn execute(ctx: tools.Context, _: Value) !rt.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx.ctx.?));
            self.gate.lock();
            defer self.gate.unlock();
            self.arrived += 1;
            self.gate.wake();
            while (self.arrived < 2) self.gate.wait();
            if (ctx.key.operation == 10) return error.WriteOutcomeUnknown;
            return error.AppliedButCleanupFailed;
        }
    };
    var pair: Pair = .{};
    defer pair.gate.deinit();
    var cancel: os.Cancel = .{};
    const tool: tools.Tool = .{ .declaration = probe, .ctx = &pair, .execute = Pair.execute };
    var r = runner(&cancel, &.{ .registry = &.{tool} });
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var other = example;
    other.id = "b";
    const results = try r.dispatch(pool.allocator(), &.{ example, other }, null);
    try t.expectEqualStrings("WriteOutcomeUnknown", results[0].text);
    try t.expectEqualStrings("AppliedButCleanupFailed", results[1].text);
    try t.expectEqual(error.WriteOutcomeUnknown, r.write_error.?);
    try t.expect(cancel.stopped());
}

test "out-of-order completion keeps ordered records, rejects late updates, drains accepted ones" {
    const Barrier = struct {
        gate: rt.Gate = .{},
        b_done: bool = false,
        events: std.ArrayList(u8) = .empty,
        fn execute(ctx: tools.Context, _: Value) !rt.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx.ctx.?));
            if (ctx.key.operation == 10) {
                self.gate.lock();
                while (!self.b_done) self.gate.wait();
                self.gate.unlock();
                var prior = ctx.key;
                prior.operation += 1;
                ctx.trace.start(.request).end(.stop);
                try ctx.mailbox.post(prior, "late");
                return .{ .text = "a" };
            }
            ctx.trace.start(.request).end(.length);
            try ctx.update("accepted");
            return .{ .text = "b", .terminate = true };
        }
        fn notify(ptr: *anyopaque, ev: events.Event) !void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (ev.type) {
                .tool_execution_update => {
                    try t.expectEqualStrings("accepted", ev.partialResult.?.content[0].text);
                    try self.events.append(t.allocator, 'u');
                },
                .tool_execution_end => {
                    const id = ev.toolCallId.?[0];
                    try self.events.append(t.allocator, id);
                    if (id == 'b') {
                        self.gate.lock();
                        self.b_done = true;
                        self.gate.wake();
                        self.gate.unlock();
                    }
                },
                else => {},
            }
        }
    };
    var b: Barrier = .{};
    defer b.gate.deinit();
    defer b.events.deinit(t.allocator);
    var cancel: os.Cancel = .{};
    const tool: tools.Tool = .{ .declaration = probe, .ctx = &b, .execute = Barrier.execute };
    var r = runner(&cancel, &.{ .registry = &.{tool} });
    const telemetry = @import("../telemetry.zig");
    var rows: [4]telemetry.Record = undefined;
    var memory = telemetry.Memory.init(&rows, &.{});
    defer memory.deinit();
    r.trace = memory.context();
    r.sink.listeners = &.{.{ .ctx = &b, .notify = Barrier.notify }};
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    var other = example;
    other.id = "b";
    const out = try r.dispatch(pool.allocator(), &.{ example, other }, null);
    try t.expectEqualStrings("uba", b.events.items);
    var copy: [4]telemetry.Record = undefined;
    const snap = try memory.snapshot(&copy, &.{});
    try t.expectEqual(4, snap.spans.len);
    try t.expectEqual(2, snap.spans[2].parent);
    try t.expectEqual(.length, snap.spans[2].status.?);
    try t.expectEqual(1, snap.spans[3].parent);
    try t.expectEqual(.stop, snap.spans[3].status.?);
    try t.expectEqualStrings("a", out[0].text);
    try t.expectEqualStrings("b", out[1].text);
    try t.expect(!tools.terminated(out));
    try t.expect(!tools.terminated(&.{}));
    out[0].terminate = true;
    try t.expect(tools.terminated(out));
}
