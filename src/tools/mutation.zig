//! File and shell grants belong to the launching process, never to a model declaration.
// Pi core/tools/{write,edit}.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const rt = @import("../runtime.zig");
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const tree = @import("../platform/path.zig");
const replace = @import("../platform/replace.zig");
const editor = @import("edit.zig");
const queue = @import("mutation_queue.zig");
const approval = @import("approval.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Kind = enum { edit, write };
pub const Scope = struct {
    root: replace.Root,
    allowed: std.EnumSet(Kind),
    shell: bool = false,
    policy: approval.Policy = .{},
    queue: queue.Queue = .{},

    pub fn open(cwd: Bytes, allow_edit: bool, allow_write: bool, allow_shell: bool) !Scope {
        return .{ .root = try replace.Root.launch(cwd), .allowed = .init(.{ .edit = allow_edit, .write = allow_write }), .shell = allow_shell };
    }
    pub fn require(self: *const Scope, cwd: Bytes, kind: Kind) !void {
        if (!self.allowed.contains(kind) or !std.mem.eql(u8, cwd, self.root.cwd)) return error.WriteNotAuthorized;
    }
    pub fn close(self: *Scope) void {
        self.queue.gate.deinit();
        self.root.close();
    }
};

const Destination = struct {
    credentials: tree.CredentialFiles,
    arena: Allocator,
    name: Bytes,
    cancel: *const os.Cancel,
    pub fn verifyTarget(self: Destination, root: tree.Root) !void {
        try self.credentials.checkWrite(self.arena, root, self.name, self.cancel);
    }
};

pub const Request = struct {
    scope: *Scope,
    credential_files: tree.CredentialFiles = .{},
    entry: queue.Entry = .{},
    path: tree.Path,
    approved_name: ?Bytes = null,
    host: ?approval.Host = null,
    action: union(Kind) { edit: []const editor.Edit, write: Bytes },

    pub fn init(a: Allocator, scope: *Scope, cwd: Bytes, kind: Kind, args: std.json.Value) !Request {
        try scope.require(cwd, kind);
        const spelling = try wire.str(args, "path") orelse return error.MissingPath;
        const path = try tree.Path.parse(a, cwd, spelling);
        try tree.checkModelWrite(try std.fs.path.join(a, &.{ cwd, path.name }));
        return .{
            .scope = scope,
            .path = path,
            .action = switch (kind) {
                .write => blk: {
                    const data = try wire.str(args, "content") orelse return error.MissingContent;
                    try editor.checkText(data);
                    break :blk .{ .write = data };
                },
                .edit => .{ .edit = try editor.replacements(a, args) },
            },
        };
    }

    /// Resolve edit aliases without creating parents or holding a file lock over a dialog.
    /// Missing targets may be created by a sibling write, but only at the literal path.
    pub fn pinName(self: *Request, a: Allocator, cancel: *const os.Cancel) !Bytes {
        const root = self.scope.root;
        try root.verify();
        var selected = self.path.name;
        if (self.action == .edit) for (try self.path.candidates(a)) |name| {
            const parent = tree.Parent.open(root.fd, name, false, cancel) catch |err| {
                if (err == error.FileNotFound) continue;
                return err;
            };
            defer parent.close();
            const z = try std.posix.toPosixPath(parent.leaf);
            const info = try tree.lookup(parent.dir, &z) orelse continue;
            try tree.checkReplaceable(info);
            selected = name;
            break;
        };
        try tree.checkModelWrite(try std.fs.path.join(a, &.{ root.cwd, selected }));
        self.approved_name = selected;
        return selected;
    }
    pub fn reserve(self: *Request) !void {
        try self.scope.queue.reserve(&self.entry);
    }
    pub fn release(self: *Request) void {
        self.scope.queue.release(&self.entry);
    }

    pub fn run(self: *Request, arena: Allocator, gpa: Allocator, cancel: *const os.Cancel) !rt.Result {
        const root = self.scope.root;
        const candidates: []const Bytes = if (self.action == .edit) try self.path.candidates(arena) else &.{self.path.name};
        const names = try queue.keys(arena, root.cwd, candidates);
        try self.scope.queue.wait(&self.entry, names, cancel);
        try root.verify();
        if (self.host) |host| try host.check();
        if (self.action == .write) try self.credential_files.checkWrite(arena, root, self.path.name, cancel);
        const targets: []const Bytes = if (self.approved_name) |name| &.{name} else candidates;
        const target = for (targets) |name| {
            try cancel.check();
            break replace.Target.open(root, name, self.action == .write, cancel) catch |err| {
                if (err == error.FileNotFound and self.action == .edit) continue;
                return err;
            };
        } else return error.FileNotFound;
        defer target.close();
        if (target.original) |src| try self.credential_files.check(target.parent.dir, target.parent.leaf, src.info);
        try cancel.check();
        // Original and normalized buffers live only through this worker's commit, not the batch.
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const shown = try self.path.display(a, root.cwd, target.name);
        var result: rt.Result = undefined;
        const data = switch (self.action) {
            .write => |content| blk: {
                result = .{ .text = try std.fmt.allocPrint(arena, "Successfully wrote to {s}", .{shown}) };
                break :blk content;
            },
            .edit => |edits| blk: {
                try self.credential_files.checkWrite(a, root, target.name, cancel);
                const plan = try editor.plan(a, shown, try target.read(a, cancel), edits, cancel);
                const details = try wire.encode(arena, plan.details);
                if (details.len > limits.max.diff) return error.DiffTooLarge;
                result = .{
                    .text = try std.fmt.allocPrint(arena, "Successfully replaced {d} block(s) in {s}.", .{ edits.len, shown }),
                    .details = .{ .bytes = details },
                };
                break :blk plan.bytes;
            },
        };
        if (self.host) |host| try host.check();
        try target.commitGuarded(data, cancel, Destination{ .credentials = self.credential_files, .arena = a, .name = target.name, .cancel = cancel });
        return result;
    }
};
