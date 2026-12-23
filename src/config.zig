//! Read defaults without creating files. The effective view is never used as a save payload.
// Pi core/settings-manager.ts (MIT, Earendil Inc.).
const std = @import("std");
const cli = @import("cli.zig");
const os = @import("platform.zig");
const tree = @import("platform/path.zig");
const wire = @import("protocol/wire.zig");
const document = @import("store/document.zig");
const trust = @import("store/trust.zig");
const Location = @import("store/directory.zig").Location;
const http = @import("providers/http.zig");
const rules = @import("resource_rules.zig");
const ProviderId = @import("protocol/message.zig").ProviderId;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const retry_numbers = .{ "maxRetries", "baseDelayMs", "maxAgentDelayMs", "maxRetryDelayMs" };

fn child(data: Value, key: Bytes) !Value {
    const result = data.object.get(key) orelse return .{ .object = .empty };
    if (result != .object) return error.InvalidSetting;
    return result;
}
fn default(a: Allocator, data: *Value, key: Bytes, value: Value) !void {
    if (!data.object.contains(key)) try data.object.put(a, key, value);
}
fn migrate(a: Allocator, data: *Value, saving: bool) !void {
    if (data.object.get("queueMode")) |old| {
        try default(a, data, "steeringMode", old);
        _ = data.object.orderedRemove("queueMode");
    }
    if (data.object.get("websockets")) |old| {
        if (old != .bool) return error.InvalidSetting;
        try default(a, data, "transport", .{ .string = if (old.bool) "websocket" else "sse" });
        _ = data.object.orderedRemove("websockets");
    }
    if (data.object.get("showCacheMissNotices")) |old| {
        if (old != .bool) return error.InvalidSetting;
        var notices = try child(data.*, "notices");
        for ([_]Bytes{ "cacheMisses", "cacheWarming", "compactionCosts", "reasoningDrops" }) |key| try default(a, &notices, key, old);
        try data.object.put(a, "notices", notices);
        _ = data.object.orderedRemove("showCacheMissNotices");
    }
    if (data.object.get("skills")) |skills| if (skills == .object) legacy: {
        for (skills.object.keys()) |key| {
            if (!std.mem.eql(u8, key, "enableSkillCommands") and !std.mem.eql(u8, key, "customDirectories")) {
                if (saving) return error.UnsupportedLegacySkills;
                break :legacy;
            }
        }
        if (skills.object.get("enableSkillCommands")) |old| try default(a, data, "enableSkillCommands", old);
        if (skills.object.get("customDirectories")) |dirs| {
            if (dirs != .array) return error.InvalidSetting;
            try data.object.put(a, "skills", dirs);
        } else _ = data.object.orderedRemove("skills");
    };
    if (data.object.getPtr("retry")) |retry| {
        if (retry.* != .object) return error.InvalidSetting;
        if (retry.object.get("maxDelayMs")) |old| {
            if (old != .integer and old != .float) return error.InvalidSetting;
            var provider = try child(retry.*, "provider");
            if ((provider.object.get("maxRetryDelayMs") orelse Value.null) == .null) try provider.object.put(a, "maxRetryDelayMs", old);
            try retry.object.put(a, "provider", provider);
            _ = retry.object.orderedRemove("maxDelayMs");
        }
        // Old settings were JSON numbers, so 2000.0 and 2e3 are valid integral delays.
        inline for (retry_numbers) |key| {
            const parent: ?*Value = if (comptime std.mem.eql(u8, key, "maxRetryDelayMs")) retry.object.getPtr("provider") else retry;
            if (parent) |scope| if (scope.* == .object) {
                if (scope.object.getPtr(key)) |v| if (v.* == .float and v.float >= 0 and v.float <= 3600000 and v.float == @trunc(v.float)) {
                    // Read before result-location semantics switch the active union tag.
                    const n: i64 = @intFromFloat(v.float);
                    v.* = .{ .integer = n };
                };
            };
        }
    }
}

fn merge(a: Allocator, base: *Value, patch: Value) !void {
    for (patch.object.keys(), patch.object.values()) |key, value| {
        if (base.object.getPtr(key)) |prior| {
            if (prior.* == .object and value == .object) {
                try merge(a, prior, value);
                continue;
            }
        }
        try base.object.put(a, key, value);
    }
}

fn field(data: Value, key: Bytes) !?Bytes {
    const v = data.object.get(key) orelse return null;
    if (v != .string or v.string.len == 0 or v.string.len > 4096) return error.InvalidSetting;
    for (v.string) |byte| if (byte < 32 or byte == 127) return error.InvalidSetting;
    return v.string;
}

const View = struct {
    provider: ProviderId = .local,
    model: ?Bytes = null,
    base_url: ?Bytes = null,
    thinking: cli.Thinking = .off,
    block_images: bool = false,
    auto_resize: bool = true,
    skill_commands: bool = true,
    theme: ?Bytes = null,
    true_color: ?bool = null,
    resources: rules.Settings = .{},
    compaction: @import("recovery.zig").Policy = .{},
    retry: @import("retry.zig").Policy = .{},
    tools: cli.Tools = cli.defaults,
    steering: cli.QueueMode = .@"one-at-a-time",
    follow_up: cli.QueueMode = .@"one-at-a-time",
    policy: trust.Policy = .ask,

    fn apply(self: *View, a: Allocator, data: Value, project: bool) !void {
        const paths = try rules.Layer.from(a, data);
        if (project) self.resources.project = paths else self.resources.user = paths;
        if (!project and data.object.contains("retry")) {
            const policy = try child(data, "retry");
            if (wire.field(policy, "enabled")) |v| {
                if (v != .bool) return error.InvalidSetting;
                self.retry.enabled = v.bool;
            }
            inline for (retry_numbers) |key| {
                const scope = if (comptime std.mem.eql(u8, key, "maxRetryDelayMs")) try child(policy, "provider") else policy;
                if (wire.field(scope, key)) |v| {
                    const maximum = if (comptime std.mem.eql(u8, key, "maxRetries")) 8 else 3600000;
                    if (v != .integer or v.integer < 0 or v.integer > maximum) return error.InvalidSetting;
                    @field(self.retry, key) = @intCast(v.integer);
                }
            }
        }
        if (!project) if (try field(data, "defaultProvider")) |name| {
            self.provider = std.meta.stringToEnum(ProviderId, name) orelse return error.UnsupportedProvider;
        };
        if (try field(data, "theme")) |setting| {
            _ = try cli.themeNames(setting);
            self.theme = setting;
        }
        if (wire.field(try child(data, "terminal"), "trueColor")) |v| {
            self.true_color = if (v == .bool) v.bool else if (v == .string and std.mem.eql(u8, v.string, "auto")) null else return error.InvalidSetting;
        }
        if (try field(data, "defaultModel")) |name| self.model = name;
        if (try field(data, "defaultThinkingLevel")) |level| self.thinking = std.meta.stringToEnum(cli.Thinking, level) orelse return error.InvalidSetting;
        if (try field(data, "steeringMode")) |mode| self.steering = std.meta.stringToEnum(cli.QueueMode, mode) orelse return error.InvalidSetting;
        if (try field(data, "followUpMode")) |mode| self.follow_up = std.meta.stringToEnum(cli.QueueMode, mode) orelse return error.InvalidSetting;
        // Unknown legacy fields prevent a destructive migration, not a read of the user's opt-out.
        const skill_commands = wire.field(data, "enableSkillCommands") orelse wire.field(wire.field(data, "skills") orelse Value.null, "enableSkillCommands");
        if (skill_commands) |flag| {
            if (flag != .bool) return error.InvalidSetting;
            self.skill_commands = self.skill_commands and flag.bool;
        }
        if (!project) if (wire.field(try child(data, "images"), "autoResize")) |value| {
            if (value != .bool) return error.InvalidSetting;
            self.auto_resize = value.bool;
        };
        if (wire.field(try child(data, "images"), "blockImages")) |value| {
            if (value != .bool) return error.InvalidSetting;
            // A project may restrict image transmission, never relax the user's restriction.
            self.block_images = self.block_images or value.bool;
        }
        if (!project and data.object.contains("compaction")) {
            const policy = try child(data, "compaction");
            if (wire.field(policy, "enabled")) |v| {
                if (v != .bool) return error.InvalidSetting;
                self.compaction.enabled = v.bool;
            }
            inline for (.{ "keepRecentTokens", "reserveTokens", "contextWindow", "maxTokens" }) |key| {
                if (wire.field(policy, key)) |v| {
                    if (v != .integer or v.integer < 1 or v.integer > std.math.maxInt(u32)) return error.InvalidSetting;
                    @field(self.compaction, key) = @as(u32, @intCast(v.integer));
                }
            }
        }
        if (data.object.get("defaultTools")) |values| {
            if (values != .array or values.array.items.len > 256) return error.InvalidSetting;
            var names: std.ArrayList(Bytes) = .empty;
            for (values.array.items) |v| {
                if (v != .string or v.string.len == 0 or std.mem.findAny(u8, v.string, ", \t\r\n") != null) return error.InvalidSetting;
                try names.append(a, v.string);
            }
            self.tools = try cli.toolList(try std.mem.join(a, ",", names.items), false, self.tools);
        }
        if (!project) {
            if (try field(data, "defaultProjectTrust")) |policy| self.policy = std.meta.stringToEnum(trust.Policy, policy) orelse return error.InvalidSetting;
            if (try field(data, "localBaseUrl")) |url| {
                _ = try http.loopback(a, url);
                self.base_url = url;
            }
        }
    }
};

fn load(a: Allocator, pin: *const document.Pin, view: *View) !void {
    var data = try pin.read(a, "settings.json");
    try migrate(a, &data, false);
    try view.apply(a, data, if (pin.location) |place| place.project else false);
}

/// Only explicit dirty keys (recursively for nested objects) override the locked reread.
fn save(a: Allocator, location: Location, raw: Bytes) !void {
    var patch = try document.object(a, raw);
    try migrate(a, &patch, true);
    for (patch.object.keys()) |key| {
        if (std.mem.eql(u8, key, "allowEffects") or std.mem.eql(u8, key, "apiKey")) return error.InvalidSetting;
        if (location.project and (std.mem.eql(u8, key, "defaultProvider") or std.mem.eql(u8, key, "localBaseUrl") or std.mem.eql(u8, key, "defaultProjectTrust"))) return error.InvalidSetting;
    }
    var check: View = .{};
    try check.apply(a, patch, location.project);
    try check.resources.user.check();
    try check.resources.project.check();
    var transaction = try document.Edit.begin(a, location, "settings.json");
    defer transaction.close();
    try migrate(a, &transaction.data, true);
    check = .{};
    try check.apply(a, transaction.data, location.project);
    try @import("packages.zig").preserveFilters(a, transaction.data, patch);
    try merge(a, &transaction.data, patch);
    check = .{};
    try check.apply(a, transaction.data, location.project);
    if (check.compaction.enabled) try check.compaction.validate();
    try check.resources.user.check();
    try check.resources.project.check();
    try transaction.save(a);
}

fn source(err: anyerror, layer: anyerror) anyerror {
    return switch (err) {
        error.OutOfMemory, error.Aborted, error.ResourceRootsChanged, error.StateBusy, error.NoUserState, error.AgentDirInProject, error.PiStateIsReadOnly, error.WriteOutcomeUnknown, error.AppliedButCleanupFailed, error.StagingCleanupFailed => err,
        else => layer,
    };
}

fn manageTrust(a: Allocator, user: ?Location, cwd: Bytes, command: cli.TrustCommand) !void {
    if (command != .status) try trust.put(a, user, cwd, switch (command) {
        .yes => true,
        .no => false,
        .clear => null,
        .status => unreachable,
    });
    const decision = try trust.saved(a, user, cwd);
    try os.write(1, if (decision) |allow| (if (allow) "trusted\n" else "denied\n") else "undecided\n");
}

pub const Startup = struct {
    user: ?Location,
    credential_files: tree.CredentialFiles = .{},
    project_root: ?Bytes = null,
    resources: rules.Settings = .{},
    handled: bool = false,
    global: document.Pin = .{},
    local: document.Pin = .{},
    pub fn close(self: *Startup) void {
        self.local.close();
        self.global.close();
    }
    pub fn verify(self: *const Startup) !void {
        try self.global.verify();
        if (self.project_root != null and self.local.location == null and try tree.lookup(std.c.AT.FDCWD, ".rho") != null) return error.ResourceRootsChanged;
        try self.local.verify();
    }
};

pub fn start(owned: Allocator, gpa: Allocator, cwd: Bytes, options: *cli.Options, ui: ?trust.Handler) !Startup {
    const user = try Location.agent(owned, cwd, options.agent_dir);
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const done: Startup = .{ .user = user, .handled = true };
    if (options.management) |cmd| switch (cmd) {
        .trust => |command| {
            if (options.trust != null) return error.InvalidManagementOptions;
            manageTrust(a, user, cwd, command) catch |err| return source(err, error.InvalidTrustStore);
            return done;
        },
        .user => |patch| {
            save(a, user orelse return error.NoUserState, patch) catch |err| return source(err, error.InvalidUserSettings);
            return done;
        },
        .project => {},
    };
    const files = try @import("store/directory.zig").credentialFiles(owned, cwd, user, &(@import("auth/store.zig").lock_names ++ [_][:0]const u8{".auth-mcp.lock"}));
    var result: Startup = .{ .user = user, .credential_files = files };
    errdefer result.close();
    var view: View = .{};
    result.global = document.Pin.open(user, options.trust == null) catch |err| return source(err, error.InvalidUserSettings);
    if (@hasDecl(@import("root"), "settingsPinned")) @import("root").settingsPinned();
    load(a, &result.global, &view) catch |err| return source(err, error.InvalidUserSettings);
    const user_view = view;
    if (options.openai_shorthand and (user == null or user_view.base_url != null)) return error.AmbiguousProvider;
    if (user_view.provider != .local) {
        view.model = null;
        view.thinking = .off;
    }
    const needs = options.management != null or (try tree.lookup(std.c.AT.FDCWD, ".rho")) != null;
    // Context files may be present without .rho. Decide trust before probing their names.
    const discover = needs or !options.no_context_files or !options.no_skills;
    const project_root = trust.resolve(a, user, cwd, .{ .explicit = options.trust, .policy = view.policy, .needs_trust = discover, .ui = ui, .pin = &result.global }) catch |err| return source(err, error.InvalidTrustStore);
    const trusted = project_root != null;
    if (options.management) |cmd| {
        if (!trusted) return error.ProjectNotTrusted;
        save(a, try Location.local(a, cwd), cmd.project) catch |err| return source(err, error.InvalidProjectSettings);
        result.close();
        return done;
    }
    // The no-resource fast path is not permission to load a directory that appears later.
    if (trusted and needs) {
        result.local = document.Pin.open(try Location.local(owned, cwd), false) catch |err| return source(err, error.InvalidProjectSettings);
        load(a, &result.local, &view) catch |err| return source(err, error.InvalidProjectSettings);
    }
    const provider = options.provider orelse user_view.provider;
    options.provider = provider;
    // An endpoint and model for a paid provider must both originate outside the project.
    const chosen = if (provider == .openai) user_view else view;
    if (options.model == null and (provider == .local or provider == user_view.provider)) if (chosen.model) |value| {
        options.model = try owned.dupe(u8, value);
    };
    if (provider == .local and options.base_url == null) if (view.base_url) |value| {
        options.base_url = try owned.dupe(u8, value);
    };
    if (!options.explicit_thinking) options.thinking = chosen.thinking;
    options.block_images = options.block_images or view.block_images;
    options.auto_resize = view.auto_resize;
    options.skill_commands = view.skill_commands;
    if (options.theme == null) if (view.theme) |name| {
        options.theme = try owned.dupe(u8, name);
    };
    options.true_color = view.true_color;
    options.compaction = user_view.compaction;
    if (options.compaction.enabled) options.compaction.validate() catch return error.InvalidUserSettings;
    options.retry = user_view.retry;
    try options.selectTools(view.tools);
    if ((options.allow_write or options.confirm_effects) and (options.tools.contains(.edit) or options.tools.contains(.write))) {
        @import("store/directory.zig").checkFileScope(a, cwd, user) catch |err| {
            if (options.allow_write or err == error.OutOfMemory or err == error.Aborted) return err;
            // A confirmation is not permission to overlap user or Pi storage.
            options.tools.remove(.edit);
            options.tools.remove(.write);
        };
    }
    options.steering = view.steering;
    options.follow_up = view.follow_up;
    result.project_root = if (discover) project_root else null;
    result.resources = .{ .user = try view.resources.user.own(owned), .project = try view.resources.project.own(owned) };
    return result;
}

test "migration is idempotent; nested patches retain unknown, unrelated and explicitly set keys" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var data = try document.object(a,
        \\{"queueMode":"all","steeringMode":"one-at-a-time","showCacheMissNotices":false,"notices":{"cacheMisses":true},"retry":{"maxDelayMs":8,"provider":{"maxRetryDelayMs":42,"other":7}},"unknown":true}
    );
    try migrate(a, &data, true);
    const once = try wire.encode(a, data);
    try migrate(a, &data, true);
    try t.expectEqualStrings(once, try wire.encode(a, data));
    try merge(a, &data, try document.object(a, "{\"retry\":{\"provider\":{\"timeoutMs\":20}}}"));
    try t.expectEqualStrings("one-at-a-time", data.object.get("steeringMode").?.string);
    const provider = data.object.get("retry").?.object.get("provider").?;
    try t.expectEqual(42, provider.object.get("maxRetryDelayMs").?.integer);
    try t.expectEqual(7, provider.object.get("other").?.integer);
    try t.expectEqual(20, provider.object.get("timeoutMs").?.integer);
    try t.expect(data.object.get("unknown").?.bool and data.object.get("notices").?.object.get("cacheMisses").?.bool);
}
