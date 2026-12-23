//! Rebuild model-visible history from the active parent chain. No execution during restore.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const records = @import("records.zig");
const context = @import("context.zig");
const Cancel = @import("../platform.zig").Cancel;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;
const string = records.string;

// Only read spans from a full row that already passed duplicate, shape and depth checks.
const Span = wire.Span;
const Part = struct { arguments: ?Span = null };
const Body = struct { content: []const Part };
const CallRow = struct { message: Body };
const EditRow = struct { replacement: Body };

fn block(a: Allocator, v: Value, role: msg.Role, raw: Bytes, edited: bool, index: usize, parts: *?[]const Part) !msg.Block {
    const kind = try string(v, "type");
    if (std.mem.eql(u8, kind, "text")) {
        const text = try wire.str(v, "text") orelse return error.InvalidContent;
        if (role == .assistant and !edited) if (try wire.str(v, "textSignature")) |signature| {
            return .{ .signed_text = .{ .text = text, .textSignature = signature } };
        };
        return .{ .text = text };
    }
    if (std.mem.eql(u8, kind, "thinking") and role == .assistant) {
        const redacted = wire.field(v, "redacted") orelse Value.null;
        if (redacted != .null and redacted != .bool) return error.InvalidContent;
        return .{ .thinking = .{ .thinking = try wire.str(v, "thinking") orelse return error.InvalidContent, .thinkingSignature = try wire.str(v, "thinkingSignature"), .redacted = if (redacted == .bool) redacted.bool else null } };
    }
    if (std.mem.eql(u8, kind, "image") and (role == .user or role == .custom or role == .toolResult)) {
        const data = try wire.str(v, "data") orelse return error.InvalidContent;
        const mime = try wire.str(v, "mimeType") orelse return error.InvalidContent;
        return .{ .image = try @import("../attachments.zig").fromBlock(a, data, mime, role == .toolResult) };
    }
    if (std.mem.eql(u8, kind, "toolCall") and role == .assistant) {
        const args = wire.field(v, "arguments") orelse return error.InvalidArguments;
        if (args != .object) return error.InvalidArguments;
        if (parts.* == null) parts.* = if (edited) (try std.json.parseFromSliceLeaky(EditRow, a, raw, .{ .ignore_unknown_fields = true })).replacement.content else (try std.json.parseFromSliceLeaky(CallRow, a, raw, .{ .ignore_unknown_fields = true })).message.content;
        if (index >= parts.*.?.len) return error.InvalidArguments;
        const bytes = (parts.*.?[index].arguments orelse return error.InvalidArguments).bytes;
        try limits.check(0, bytes.len, limits.max.frame);
        return .{ .call = .{ .id = try string(v, "id"), .name = try string(v, "name"), .arguments = .{ .bytes = bytes }, .argumentsError = try wire.str(v, "argumentsError"), .thoughtSignature = try wire.str(v, "thoughtSignature"), .namespace = try wire.str(v, "namespace"), .customInputProperty = try wire.str(v, "customInputProperty") } };
    }
    return error.UnsupportedSessionBlock;
}

fn restoreArguments(a: Allocator, parts: []msg.Block, originals: Value) !void {
    if (originals != .array or originals.array.items.len != parts.len) return error.InvalidArguments;
    for (originals.array.items, parts) |source, *b| {
        if (source == .null) continue;
        if (source != .string or b.* != .call) return error.InvalidArguments;
        wire.validate(a, source.string, limits.max.frame) catch |err| return if (err == error.OutOfMemory) err else error.InvalidArguments;
        const encoded = try wire.encode(a, wire.Raw{ .bytes = source.string });
        if (!std.mem.eql(u8, std.mem.trim(u8, encoded, " \t"), b.call.arguments.bytes)) return error.InvalidArguments;
        b.call.arguments.bytes = source.string;
    }
}

const roleOf = records.roleOf;

fn content(a: Allocator, v: Value, role: msg.Role, raw: Bytes, edited: bool, originals: ?Value) ![]const msg.Block {
    const body = wire.field(v, "content") orelse return error.InvalidContent;
    switch (body) {
        .string => |text| return a.dupe(msg.Block, &.{.{ .text = text }}),
        .array => |items| {
            try limits.check(0, items.items.len, limits.max.blocks);
            const parts = try a.alloc(msg.Block, items.items.len);
            var spans: ?[]const Part = null;
            for (parts, items.items, 0..) |*part, item, i| part.* = try block(a, item, role, raw, edited, i, &spans);
            if (originals) |texts| try restoreArguments(a, parts, texts);
            return parts;
        },
        else => return error.InvalidContent,
    }
}

fn message(a: Allocator, v: Value, version: u64, raw: Bytes, originals: ?Value) !?msg.Message {
    const role = try roleOf(v, version);
    // Rebuild system instructions and the callable set from today's launch, never from disk.
    if (role == .system) return null;
    var m: msg.Message = .{ .role = role, .content = try content(a, v, role, raw, false, originals) };
    const time = try wire.number(v, "timestamp") orelse 0;
    m.timestamp = std.math.cast(i64, time) orelse return error.InvalidTimestamp;
    if (try wire.number(v, "durationMs")) |ms| m.durationMs = std.math.cast(i64, ms) orelse return error.InvalidTimestamp;
    if (role == .assistant) {
        inline for (.{ "model", "provider", "api", "thinkingLevel", "providerThinkingLevel", "rawStopReason", "errorMessage", "responseId", "responseModel", "reasoningPrefix" }) |key| @field(m, key) = try wire.str(v, key);
        m.stopReason = std.meta.stringToEnum(msg.Stop, try string(v, "stopReason")) orelse return error.InvalidFinishReason;
        if (m.stopReason == .pending) return error.IncompleteSessionTurn;
        if (wire.field(v, "requestOutcomeUnknown")) |unknown| {
            if (unknown != .bool) return error.InvalidSessionRecord;
            m.requestOutcomeUnknown = unknown.bool;
        }
    } else if (role == .toolResult) {
        m.toolCallId = try string(v, "toolCallId");
        m.toolName = try string(v, "toolName");
        if (wire.field(v, "isError")) |is_error| {
            if (is_error != .bool) return error.InvalidToolResult;
            m.isError = is_error.bool;
        }
        if (wire.field(v, "details")) |details| m.details = .{ .bytes = try wire.encode(a, details) };
    }
    if (role == .assistant or role == .toolResult) if (wire.field(v, "usage")) |usage| {
        m.usage = try msg.Usage.parse(usage);
    };
    return m;
}

/// Only these projection errors permit --continue to consider another candidate.
/// A failed index scan, an unknown record or an unresolved effect is not a projection error.
pub fn malformed(err: anyerror) bool {
    return switch (err) {
        error.InvalidSessionRecord, error.InvalidContent, error.OrphanToolResult, error.InvalidToolResult, error.InvalidImage, error.InvalidImageSize, error.InvalidCharacter, error.InvalidPadding, error.InvalidArguments, error.DuplicateToolId, error.InvalidFinishReason, error.InvalidUsage, error.ExpectedString, error.ExpectedUnsigned, error.InvalidTimestamp, error.InvalidSessionName, error.InvalidSavedModel, error.InvalidSavedThinking => true,
        else => false,
    };
}

pub const Saved = struct {
    // A later local turn, edit or checkpoint doesn't authorize a different local recipient.
    has_openai: bool = false,
    virtual: bool = false,
    provider: ?msg.SavedProvider = null,
    model: ?Bytes = null,
    thinking: ?msg.Thinking = null,
    title: ?Bytes = null,

    pub fn checkRouting(self: Saved, target: Bytes, id: Bytes, virtual_model: bool, explicit: bool) !void {
        if (self.provider == .@"github-copilot" and !std.mem.eql(u8, target, "github-copilot") and !explicit) return error.ExplicitModelRequired;
        if (virtual_model and self.has_openai) return error.ExplicitModelRequired;
        if (self.provider != .local or !std.mem.eql(u8, target, "local") or !std.mem.eql(u8, self.model orelse "", id)) return;
        if (self.virtual and !virtual_model) return error.VirtualModelUnavailable;
        if (!self.virtual and virtual_model and !explicit) return error.ExplicitModelRequired;
    }

    /// An OSC resume precondition is not a new grant to send history across providers.
    pub fn canResumeAs(self: Saved, target: Bytes, expected: Bytes) bool {
        if (self.virtual) return false;
        const provider = self.provider orelse return false;
        const id = self.model orelse return false;
        if (!std.mem.eql(u8, @tagName(provider), target) or !std.mem.eql(u8, id, expected)) return false;
        _ = self.resumeModel(target, expected) catch return false;
        return true;
    }

    /// A log never selects a remote route, a paid model or a different provider.
    pub fn resumeModel(self: Saved, target: Bytes, configured: Bytes) !Bytes {
        if (self.provider == .@"github-copilot" or std.mem.eql(u8, target, "github-copilot")) {
            if (self.provider != .@"github-copilot" or !std.mem.eql(u8, target, "github-copilot") or
                !std.mem.eql(u8, self.model orelse return error.ExplicitModelRequired, configured)) return error.ExplicitModelRequired;
            return configured;
        }
        if (std.mem.eql(u8, target, "openai")) {
            if (self.provider != .openai or self.model == null or !std.mem.eql(u8, self.model.?, configured)) return error.ExplicitModelRequired;
            return configured;
        }
        if (self.has_openai or self.provider == .openai) return error.ExplicitModelRequired;
        return self.model orelse configured;
    }
};

fn latestTitle(gpa: Allocator, owned: Allocator, index: *const records.Index, source: records.Source, problem: *usize) !?Bytes {
    var nodes = std.mem.reverseIterator(index.nodes.items);
    while (nodes.next()) |node| {
        if (node.kind != .session_info) continue;
        problem.* = node.line;
        var row = std.heap.ArenaAllocator.init(gpa);
        defer row.deinit();
        const name = try wire.str(try node.read(row.allocator(), source), "name") orelse return null;
        if (name.len > 4096) return error.InvalidSessionName;
        return if (name.len == 0) null else try owned.dupe(u8, name);
    }
    return null;
}

// Check pairing independently of projection. A bad image or model setting must not hide
// a later unresolved tool call and silently redirect --continue to another session.
const Turns = struct {
    pending: [limits.max.blocks]struct { id: Bytes, name: Bytes } = undefined,
    count: usize = 0,
    truncated: bool = false,
    line: usize = 0,
    pool: std.heap.ArenaAllocator,

    fn observe(self: *Turns, node: records.Node, value: Value, version: u64) !bool {
        if (node.kind != .message and node.kind != .custom_message) return true;
        const v = wire.field(value, "message") orelse Value.null;
        const role = if (node.kind == .custom_message) msg.Role.custom else try roleOf(v, version);
        if (role == .system) return true;
        if (role == .toolResult) {
            const id = try string(v, "toolCallId");
            const name = try string(v, "toolName");
            for (self.pending[0..self.count], 0..) |call, pos| {
                if (!std.mem.eql(u8, call.id, id)) continue;
                if (!std.mem.eql(u8, call.name, name)) return error.InvalidToolResult;
                self.count -= 1;
                self.pending[pos] = self.pending[self.count];
                return !self.truncated;
            }
            return error.OrphanToolResult;
        }
        if (self.count != 0 and !self.truncated) return error.IncompleteSessionTurn;
        self.count = 0;
        if (role != .assistant) return true;
        const reason = std.meta.stringToEnum(msg.Stop, try string(v, "stopReason")) orelse return error.InvalidFinishReason;
        if (reason == .pending) return error.IncompleteSessionTurn;
        if (reason == .aborted or reason == .@"error") return true;
        self.truncated = reason == .length;
        const body = wire.field(v, "content") orelse Value.null;
        if (body == .array) for (body.array.items) |part| {
            if (!std.mem.eql(u8, (wire.str(part, "type") catch null) orelse "", "toolCall")) continue;
            if (!self.truncated and reason != .toolUse) return error.InvalidToolResult;
            if (self.count == 0) _ = self.pool.reset(.free_all);
            try limits.check(self.count, 1, self.pending.len);
            const id = string(part, "id") catch |err| return if (self.truncated) err else error.IncompleteSessionTurn;
            const name = string(part, "name") catch |err| return if (self.truncated) err else error.IncompleteSessionTurn;
            for (self.pending[0..self.count]) |prior| if (std.mem.eql(u8, prior.id, id)) return error.DuplicateToolId;
            self.pending[self.count] = .{ .id = try self.pool.allocator().dupe(u8, id), .name = try self.pool.allocator().dupe(u8, name) };
            self.count += 1;
        };
        self.line = node.line;
        if (reason == .toolUse and self.count == 0) return error.IncompleteSessionTurn;
        return true;
    }
};

fn applyEdit(a: Allocator, m: *msg.Message, raw: Bytes) !bool {
    const row = try wire.parseLimited(a, raw, limits.max.record);
    const edit = wire.field(row, "replacement") orelse return error.InvalidContextEdit;
    if (edit == .null) return false;
    const parts = try content(a, edit, m.role, raw, true, null);
    // An edit may omit a call but cannot invent a new pairing with recorded output.
    for (parts, 0..) |part, i| {
        if (part != .call) continue;
        for (parts[0..i]) |prior| if (prior == .call and std.mem.eql(u8, prior.call.id, part.call.id)) return error.InvalidContextEdit;
        for (m.content) |original| {
            if (original == .call and std.mem.eql(u8, original.call.id, part.call.id) and std.mem.eql(u8, original.call.name, part.call.name)) break;
        } else return error.InvalidContextEdit;
    }
    m.content = parts;
    return true;
}

const Cut = struct {
    index: *const records.Index,
    source: records.Source,
    leaf: usize,

    fn metadata(node: records.Node) bool {
        return node.kind != .custom_message and (node.kind != .message or node.role == .system);
    }

    // A truncated batch may have no results, but a fork must not split off
    // actual matches. Labels and system rows on either side do not end a batch.
    fn check(self: Cut, gpa: Allocator, turns: *const Turns, cancel: *const Cancel) !void {
        var leaf = self.leaf;
        while (metadata(self.index.nodes.items[leaf])) leaf = self.index.nodes.items[leaf].parent orelse return;
        const nodes = self.index.nodes.items[leaf..];
        if (nodes.len == 1) return;
        const connected = try gpa.alloc(bool, nodes.len);
        defer gpa.free(connected);
        connected[0] = true;
        for (nodes[1..], 1..) |node, i| {
            try cancel.check();
            connected[i] = false;
            const parent = node.parent orelse continue;
            if (parent < leaf or !connected[parent - leaf]) continue;
            connected[i] = metadata(node);
            if (node.role != .toolResult) continue;
            var row = std.heap.ArenaAllocator.init(gpa);
            defer row.deinit();
            const value = try node.read(row.allocator(), self.source);
            const m = wire.field(value, "message") orelse continue;
            const id = string(m, "toolCallId") catch continue;
            const name = string(m, "toolName") catch continue;
            for (turns.pending[0..turns.count]) |call| {
                if (std.mem.eql(u8, id, call.id) and std.mem.eql(u8, name, call.name)) return error.IncompleteSessionTurn;
            }
        }
    }
};

pub const Options = struct { draft: ?Bytes = null, cut: ?Cut = null, cancel: *const Cancel = &.{} };

/// A torn assistant/tool pair is not a request to finish previously issued side effects.
pub fn restore(gpa: Allocator, owned: Allocator, index: *const records.Index, source: records.Source, version: u64, history: *msg.History, problem: *usize, options: Options) !Saved {
    const draft = options.draft;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    var selected: Saved = .{};
    var model_buf: [4096]u8 = undefined;
    var turns: Turns = .{ .pool = std.heap.ArenaAllocator.init(gpa) };
    defer turns.pool.deinit();
    var rejected: ?anyerror = null;
    var bad_line: usize = 0;
    const chain = try index.branch(pool.allocator(), index.leaf());
    const plan = try context.Plan.init(gpa, pool.allocator(), index, source, version, chain, history, problem, draft, options.cancel);
    var detached = false;
    for (chain) |i| {
        try options.cancel.check();
        const node = index.nodes.items[i];
        problem.* = node.line;
        if (turns.count != 0 and !turns.truncated and (i == plan.first or node.kind == .compaction or node.kind == .branch_summary)) return error.IncompleteSessionTurn;
        if (node.openai_summary) selected.has_openai = true;
        if (node.kind == .context_edit or node.kind == .compaction) continue;
        var row = std.heap.ArenaAllocator.init(gpa);
        defer row.deinit();
        const a = row.allocator();
        const raw = try node.raw(a, source);
        const value = try wire.parseLimited(a, raw, limits.max.record);
        records.compatible(node.kind, value, version) catch |err| return switch (err) {
            error.UnsupportedSessionRole => error.UnsupportedSessionRole,
            else => error.UnsupportedSessionBlock,
        };
        const keep = turns.observe(node, value, version) catch |err| {
            if (!malformed(err)) return err;
            if (turns.count != 0 and !turns.truncated) return error.IncompleteSessionTurn;
            if (rejected == null) {
                rejected = err;
                bad_line = node.line;
            }
            continue;
        };
        if (!keep) {
            if (plan.edits.get(i)) |edit| if (draft != null and edit == index.leaf()) return error.InvalidContextTarget;
            continue;
        }
        if (node.kind == .branch_summary) {
            if (i >= plan.first) try context.summary(gpa, history, value, i, node.kind);
            continue;
        }
        var m = (project(a, &selected, &model_buf, node.kind, value, raw, version) catch |err| {
            if (!malformed(err)) return err;
            if (rejected == null) {
                rejected = err;
                bad_line = node.line;
            }
            continue;
        }) orelse {
            if (plan.edits.contains(i)) return error.InvalidContextTarget;
            continue;
        };
        if (i < plan.first) continue;
        var visible = true;
        if (plan.edits.get(i)) |edit| {
            problem.* = index.nodes.items[edit].line;
            visible = try applyEdit(a, &m, try plan.raw(a, index, source, edit));
        }
        if (m.role == .assistant) detached = !visible;
        if (!visible) continue;
        _ = try history.append(gpa, m);
        const entry = &history.entries.items[history.entries.items.len - 1];
        entry.source = i;
        // The next visible result must not match a reused ID from an older batch.
        entry.detached_result = m.role == .toolResult and detached;
    }
    if (turns.count != 0 and !turns.truncated) {
        problem.* = turns.line;
        return error.IncompleteSessionTurn;
    }
    if (rejected) |err| {
        problem.* = bad_line;
        return err;
    }
    if (turns.count != 0) if (options.cut) |cut| try cut.check(gpa, &turns, options.cancel);
    selected.title = try latestTitle(gpa, owned, index, source, problem);
    if (selected.model) |id| selected.model = try owned.dupe(u8, id);
    problem.* = 0;
    return selected;
}

fn project(a: Allocator, selected: *Saved, model_buf: *[4096]u8, kind: records.Kind, value: Value, raw: Bytes, version: u64) !?msg.Message {
    const m = switch (kind) {
        .message => try message(a, wire.field(value, "message") orelse return error.InvalidSessionRecord, version, raw, wire.field(value, "argumentText")) orelse return null,
        .custom_message => blk: {
            var v = value;
            try v.object.put(a, "role", .{ .string = "custom" });
            _ = v.object.orderedRemove("timestamp");
            break :blk (try message(a, v, version, raw, null)).?;
        },
        .model_change => {
            const id = try string(value, "modelId");
            if (!msg.validModel(id)) return error.InvalidSavedModel;
            @memcpy(model_buf[0..id.len], id);
            const provider = std.meta.stringToEnum(msg.SavedProvider, try string(value, "provider"));
            const flag = wire.field(value, "rhoVirtual") orelse Value{ .bool = false };
            if (flag != .bool or (flag.bool and provider != .local)) return error.InvalidSavedModel;
            selected.virtual = flag.bool;
            if (provider == .openai) selected.has_openai = true;
            if (provider != selected.provider) selected.thinking = null;
            selected.provider = provider;
            selected.model = if (selected.provider != null) model_buf[0..id.len] else null;
            return null;
        },
        .thinking_level_change => {
            selected.thinking = std.meta.stringToEnum(msg.Thinking, try string(value, "thinkingLevel")) orelse return error.InvalidSavedThinking;
            return null;
        },
        .session_info, .usage, .custom, .label, .branch_summary, .compaction, .context_edit => return null,
    };
    if (m.role != .assistant) return m;
    const provider = std.meta.stringToEnum(msg.SavedProvider, m.provider orelse "");
    if (provider == .openai) selected.has_openai = true;
    // Only a later model_change can replace a virtual selection. Still validate the reply.
    const preserve = selected.virtual or std.mem.eql(u8, m.api orelse "", @import("../models/virtual.zig").api);
    if (!preserve) {
        if (m.provider == null) return m;
        if (provider == null or provider != selected.provider) {
            selected.model = null;
            selected.thinking = null;
        }
        selected.provider = provider;
        if (provider == null) return m;
    }
    if (m.model) |model| {
        if (!msg.validModel(model)) return error.InvalidSavedModel;
        if (!preserve) {
            @memcpy(model_buf[0..model.len], model);
            selected.model = model_buf[0..model.len];
        }
    }
    if (m.thinkingLevel) |level| {
        const thinking = std.meta.stringToEnum(msg.Thinking, level) orelse return error.InvalidSavedThinking;
        if (!preserve) selected.thinking = thinking;
    }
    return m;
}
