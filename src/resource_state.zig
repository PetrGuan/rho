//! The command owner replaces one resource generation only while idle. Settings
//! that would rebind transport or capabilities require a fresh launch instead.
const std = @import("std");
const cli = @import("cli.zig");
const config = @import("config.zig");
const os = @import("platform.zig");
const tree = @import("platform/path.zig");
const dirs = @import("store/directory.zig");
const resources = @import("resources.zig");
const Session = @import("session.zig").Session;
const Snapshots = @import("tools/read.zig").Snapshots;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn instructions(a: Allocator, prefix: Bytes, provider: Bytes, model: Bytes, cwd: Bytes) !Bytes {
    return a.print("{s}\n\n<model>\nYou are powered by the model {s} (provider: {s}).\n</model>\n\n<cwd>\n{s}\n</cwd>", .{ prefix, model, provider, cwd });
}

const Snapshot = struct {
    pool: std.heap.ArenaAllocator,
    catalog: resources.Catalog = .{},
    readable: Snapshots = .empty,
    prefix: Bytes = "",
    system: Bytes = "",
    default_system: Bytes = "",
    theme: Bytes = "system",
    true_color: ?bool = null,

    fn build(self: *Snapshot, state: *const State, options: *const cli.Options, startup: *const config.Startup, model: Bytes) !void {
        const a = self.pool.allocator();
        const cwd = state.cwd;
        if (options.theme) |setting| self.theme = try a.dupe(u8, setting);
        self.true_color = options.true_color;
        if (@hasDecl(@import("root"), "settingsLoaded")) @import("root").settingsLoaded();
        try startup.verify();
        const discover = !options.no_context_files or !options.no_skills or !options.no_templates or (options.load_themes and !options.no_themes);
        const check_roots = discover and (startup.project_root != null or startup.global.dir != null);
        var roots = std.heap.ArenaAllocator.init(state.gpa);
        defer roots.deinit();
        const reserved = if (check_roots) try dirs.resourceRoots(roots.allocator(), cwd, startup.user, startup.project_root != null) else dirs.Reserved{};
        defer reserved.close();
        const bound = if (reserved.project) startup.project_root else null;
        var system: std.ArrayList(u8) = .empty;
        try system.appendSlice(a, state.preamble);
        if (!options.no_context_files) @import("instructions.zig").append(a, state.gpa, &system, cwd, startup.global.root(), bound, startup.credential_files) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory => return err,
            else => return error.InvalidContextFile,
        };
        try resources.load(&self.catalog, a, state.gpa, cwd, options, startup, bound, &reserved);
        if (options.tools.contains(.read)) {
            for (self.catalog.commands) |cmd| if (cmd.source == .skill and !cmd.document.manual) {
                try self.readable.put(a, cmd.sourceInfo.path, cmd.document.raw);
            };
            if (self.readable.count() != 0) try self.catalog.appendSkills(a, &system);
        }
        self.prefix = system.items;
        const provider = @tagName(options.provider.?);
        self.system = try instructions(a, self.prefix, provider, model, cwd);
        self.default_system = if (std.mem.eql(u8, model, state.default_model)) self.system else try instructions(a, self.prefix, provider, state.default_model, cwd);
        if (check_roots) try reserved.verify(roots.allocator(), cwd, startup.user);
        try startup.verify();
    }
};

fn same(left: ?Bytes, right: ?Bytes) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

fn checkBinding(old: *const cli.Options, new: *const cli.Options) !void {
    if (!same(old.model, new.model) or !same(old.base_url, new.base_url)) return error.RestartRequired;
    inline for (.{ "provider", "thinking", "tools", "block_images", "auto_resize", "retry", "compaction", "steering", "follow_up" }) |field| {
        if (!std.meta.eql(@field(old, field), @field(new, field))) return error.RestartRequired;
    }
}

pub const State = struct {
    gpa: Allocator,
    cwd: Bytes,
    preamble: Bytes,
    default_model: Bytes,
    switched_system: ?Bytes = null,
    agent_path: ?Bytes,
    // Both snapshots borrow process-lifetime launch arguments, never the active journal.
    flags: *const cli.Options,
    initial: *const cli.Options,
    current: Snapshot,
    ready: bool = true,

    pub fn init(gpa: Allocator, cwd: Bytes, preamble: Bytes, default_model: Bytes, flags: *const cli.Options, initial: *const cli.Options, startup: *const config.Startup, model: Bytes) !State {
        var state = State{ .gpa = gpa, .cwd = cwd, .preamble = preamble, .default_model = default_model, .agent_path = if (startup.user) |u| u.name else null, .flags = flags, .initial = initial, .current = .{ .pool = std.heap.ArenaAllocator.init(gpa) } };
        errdefer state.deinit();
        // Repeated RPC reloads have a reply channel. Only initial launch writes diagnostics here.
        errdefer if (state.current.catalog.warnings.len != 0) os.write(2, state.current.catalog.warnings) catch {};
        try state.current.build(&state, initial, startup, model);
        return state;
    }
    pub fn deinit(self: *State) void {
        self.clearSwitched();
        self.current.pool.deinit();
    }
    fn clearSwitched(self: *State) void {
        if (self.switched_system) |text| self.gpa.free(text);
        self.switched_system = null;
    }
    /// Keep just one alternate prompt. Appending to the resource arena on each cycle would leak.
    pub fn switchModel(self: *State, s: *Session, item: @import("models/scope.zig").Member) !void {
        return self.switchWithExtensions(s, item, .{});
    }
    pub fn switchWithExtensions(self: *State, s: *Session, item: @import("models/scope.zig").Member, loaded: @import("extensions.zig").Generation) !void {
        if (s.busy() or s.pendingCount() != 0) return error.Busy;
        if (!self.ready) return error.ResourceReloadRequired;
        if (!std.mem.eql(u8, s.model.provider, "local")) return error.ProviderMismatch;
        if (std.mem.eql(u8, s.model.id, item.id)) return;
        const next = try std.math.add(u64, s.generation, 1);
        const custom = !std.mem.eql(u8, item.id, self.default_model);
        const system = if (custom) try instructions(self.gpa, self.current.prefix, s.model.provider, item.id, self.cwd) else self.current.default_system;
        errdefer if (custom) self.gpa.free(system);
        try loaded.checkSystem(self.gpa, system);
        if (s.history.first_openai != null and !s.explicitRoute(item.id)) return error.ExplicitModelRequired;
        if (s.journal) |j| {
            try j.check();
            // Loading a different provider's branch first must not bypass the route check either.
            if (j.saved.has_openai and !s.explicitRoute(item.id)) return error.ExplicitModelRequired;
            try j.saved.checkRouting(s.model.provider, item.id, false, false);
        }
        if (os.signalStatus() != 0) return error.Aborted;
        self.clearSwitched();
        if (custom) self.switched_system = system;
        s.history.invalidateSystem(s.history.entries.items.len);
        s.system = system;
        s.model = .{ .id = item.id, .thinking = @tagName(item.thinking), .images = s.model.images, .require_finish = s.model.require_finish, .auto_resize = s.model.auto_resize };
        item.configure(&s.model);
        if (s.warming) |w| w.plan = null;
        s.generation = next;
    }

    /// A failed refresh may reflect revoked trust. Never fall back to the last good authority.
    pub fn invalidate(self: *State, s: *Session) void {
        self.ready = false;
        s.history.invalidateSystem(s.history.entries.items.len);
        s.system = self.preamble;
        self.clearSwitched();
        self.current.pool.deinit();
        self.current = .{ .pool = std.heap.ArenaAllocator.init(self.gpa) };
        s.generation +|= 1;
    }

    /// Caller has joined any worker and rejected pending questions. No model or tools run here.
    pub fn reload(self: *State, s: *Session) !void {
        if (s.busy() or s.pendingCount() != 0) return error.Busy;
        const next = try std.math.add(u64, s.generation, 1);
        var candidate = Snapshot{ .pool = std.heap.ArenaAllocator.init(self.gpa) };
        defer candidate.pool.deinit();
        errdefer self.invalidate(s);
        const root = try tree.Root.launch(self.cwd);
        defer root.close();
        if (s.journal) |j| try j.check();
        var options = self.flags.*;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        var startup = try config.start(scratch.allocator(), self.gpa, self.cwd, &options, null);
        defer startup.close();
        try checkBinding(self.initial, &options);
        try candidate.build(self, &options, &startup, s.model.id);
        try root.verify();
        if (s.journal) |j| try j.check();
        if (os.signalStatus() != 0) return error.Aborted;
        if (!std.mem.eql(u8, s.system, candidate.system)) s.history.invalidateSystem(s.history.entries.items.len);
        // The read tool points to this field's stable address, not to a movable map allocation.
        std.mem.swap(Snapshot, &self.current, &candidate);
        s.system = self.current.system;
        self.clearSwitched();
        s.generation = next;
        self.ready = true;
    }
};
