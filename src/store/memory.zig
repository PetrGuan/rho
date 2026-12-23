//! In-memory raw ordinals never move. Only the projected view starts at a checkpoint.
const std = @import("std");
const msg = @import("../protocol/message.zig");
const wire = @import("../protocol/wire.zig");
const os = @import("../platform.zig");
const limits = @import("../limits.zig");
const planning = @import("compaction.zig");
const Journal = @import("journal.zig").Journal;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn message(a: Allocator, item: msg.Entry, id: Bytes, parent: std.json.Value) !wire.Raw {
    var buf: [32]u8 = undefined;
    return .{ .bytes = try wire.encode(a, .{ .type = .message, .id = id, .parentId = parent, .timestamp = try os.timestampMs(&buf, item.message.timestamp), .message = item.message, .argumentText = try Journal.originals(a, item.message) }) };
}

const Model = @import("../providers/chat.zig").Model;

fn selectionApi(model: Model) Bytes {
    return if (model.virtual) @import("../models/virtual.zig").api else @import("../providers/chat_context.zig").api;
}

/// A fork can stop at the user input, before any reply identifying the recipient.
pub fn pendingSelection(history: *const msg.History, model: Model) enum { none, model, level } {
    if (model.id.len == 0) return .none; // Startup notes can precede model selection.
    const i = history.selection orelse return .model;
    const previous = &history.entries.items[i].message;
    if (!std.mem.eql(u8, previous.model orelse "", model.id) or !std.mem.eql(u8, previous.provider orelse "", model.provider) or !std.mem.eql(u8, previous.api orelse "", selectionApi(model))) return .model;
    return if (std.mem.eql(u8, previous.thinkingLevel orelse "", model.thinking)) .none else .level;
}

fn changes(history: *const msg.History, model: Model) ![2]?msg.Message {
    const pending = pendingSelection(history, model);
    if (pending == .none) return .{ null, null };
    if (!msg.validModel(model.id) or !std.unicode.utf8ValidateSlice(model.id)) return error.InvalidSavedModel;
    if (std.meta.stringToEnum(msg.SavedProvider, model.provider) == null) return error.UnsupportedProvider;
    if (std.meta.stringToEnum(msg.Thinking, model.thinking) == null) return error.InvalidSavedThinking;
    const row = msg.Message{ .role = .custom, .model = model.id, .provider = model.provider, .api = selectionApi(model) };
    var level = row;
    level.thinkingLevel = model.thinking;
    return .{ if (pending == .model) row else null, level };
}

pub fn selectionBytes(gpa: Allocator, history: *const msg.History, model: Model) !usize {
    var bytes: usize = 0;
    for (try changes(history, model)) |change_row| if (change_row) |m| {
        bytes += try msg.Entry.ownedSize(gpa, m);
    };
    return bytes;
}

/// Called under the same rollback guard as the pending message.
pub fn remember(gpa: Allocator, history: *msg.History, model: Model) !void {
    for (try changes(history, model)) |change_row| if (change_row) |m| {
        var row = m;
        row.timestamp = os.nowMs(.REALTIME);
        const i = history.entries.items.len;
        _ = try history.append(gpa, row);
        const entry = &history.entries.items[i];
        entry.source = i;
        entry.memory = if (entry.message.thinkingLevel == null) .model_change else .thinking_level_change;
        history.hide(i);
        history.selection = i;
    };
}

pub fn change(a: Allocator, items: []const msg.Entry, session: [32]u8, i: usize) !wire.Raw {
    const item = items[i];
    var buf: [32]u8 = undefined;
    const m = item.message;
    const id = try item.memoryId(a, session, i + 1);
    const stamp = try os.timestampMs(&buf, m.timestamp);
    if (item.memory == .model_change or item.memory == .thinking_level_change) {
        const parent: std.json.Value = if (i == 0) .null else .{ .string = try items[i - 1].memoryId(a, session, i) };
        if (item.memory == .thinking_level_change) return .{ .bytes = try wire.encode(a, .{ .type = .thinking_level_change, .id = id, .parentId = parent, .timestamp = stamp, .thinkingLevel = m.thinkingLevel }) };
        const virtual = std.mem.eql(u8, m.api.?, @import("../models/virtual.zig").api);
        return .{ .bytes = try wire.encode(a, .{ .type = .model_change, .id = id, .parentId = parent, .timestamp = stamp, .provider = m.provider, .modelId = m.model, .rhoVirtual = if (virtual) @as(?bool, true) else null }) };
    }
    if (i == 0) return error.MissingSource;
    const parent = try items[i - 1].memoryId(a, session, i);
    const target = switch (item.memory) {
        .model_change, .thinking_level_change => unreachable,
        .omit, .keep => |at| at,
        .route_state => return .{ .bytes = try wire.encode(a, .{ .type = .custom, .id = id, .parentId = parent, .timestamp = stamp, .customType = @import("route_state.zig").tag, .data = .{ .provider = m.provider, .modelId = m.model, .state = m.details } }) },
        .cache_warm => return .{ .bytes = try wire.encode(a, .{ .type = .usage, .id = id, .parentId = parent, .timestamp = stamp, .kind = .cache_warm, .provider = m.provider, .model = m.model, .usage = m.usage }) },
        .none => return error.MissingSource,
    };
    if (target >= i) return error.MissingSource;
    const ref = try items[target].memoryId(a, session, target + 1);
    const raw = if (item.memory == .omit)
        try wire.encode(a, .{ .type = .context_edit, .id = id, .parentId = parent, .timestamp = stamp, .targetId = ref, .replacement = std.json.Value.null })
    else
        try wire.encode(a, .{ .type = .compaction, .id = id, .parentId = parent, .timestamp = stamp, .summary = m.summary, .firstKeptEntryId = ref, .tokensBefore = m.tokensBefore, .usage = m.usage, .details = m.details, .rhoOpenAIHistory = if (std.mem.eql(u8, m.provider orelse "", "openai")) @as(?bool, true) else null });
    return .{ .bytes = raw };
}

pub fn require(used: usize, checkpoint: usize, reserve: usize) !void {
    limits.check(used, checkpoint +| reserve, limits.max.history) catch return error.HistoryLimitExceeded;
}

pub fn summaryProvider(history: *const msg.History, model: Model) ?Bytes {
    return if (history.first_openai != null or std.mem.eql(u8, model.provider, "openai")) "openai" else null;
}

/// Stage just the new entry; old arenas stay owned by history even after the cut.
pub fn preview(gpa: Allocator, a: Allocator, history: *const msg.History, session: [32]u8, plan: planning.Plan, summary: Bytes, usage: ?msg.Usage, stage: *msg.History, cancel: *const os.Cancel) !Journal.Checkpoint {
    const items = history.entries.items;
    if (plan.first >= items.len) return error.MissingSource;
    _ = stage.append(gpa, .{ .role = .compactionSummary, .provider = summaryProvider(history, plan.model), .summary = summary, .tokensBefore = plan.tokensBefore, .timestamp = os.nowMs(.REALTIME), .usage = usage, .details = .{ .bytes = try wire.encode(a, plan.details) } }) catch |err| return if (err == error.LimitExceeded) error.HistoryLimitExceeded else err;
    const entry = &stage.entries.items[0];
    entry.source = items.len;
    entry.memory = .{ .keep = plan.first };
    try require(history.bytes, stage.bytes, 0);
    var filter: msg.History.Retained = .{};
    const retained = try a.alloc(msg.Entry, 1 + @min(history.count(), items.len - plan.first));
    retained[0] = entry.*;
    var count: usize = 1;
    for (items[plan.first..]) |item| {
        try cancel.check();
        if (!filter.accept(item)) continue;
        retained[count] = item;
        count += 1;
    }
    const after = try planning.tokens(a, retained[0..count], plan.model, plan.system, items.len);
    return .{ .id = try entry.memoryId(a, session, items.len + 1), .line = "", .result = try plan.result(a, summary, usage, after), .estimated_after = after };
}

/// Under the commit lock. Do not mutate the previous projection on cancellation or allocation failure.
pub fn publish(gpa: Allocator, history: *msg.History, stage: *msg.History, cancel: *const os.Cancel) !void {
    const n = history.entries.items.len;
    if (stage.entries.items.len != 1 or stage.entries.items[0].source != n) return error.SessionChanged;
    limits.check(history.bytes, stage.bytes, limits.max.history) catch return error.HistoryLimitExceeded;
    try history.entries.ensureUnusedCapacity(gpa, 1);
    try cancel.check();
    history.entries.appendAssumeCapacity(stage.entries.pop().?);
    if (stage.first_openai != null and history.first_openai == null) history.first_openai = n;
    stage.first_openai = null;
    history.bytes += stage.bytes;
    stage.bytes = 0;
    history.applyCheckpoint(n);
}

test "a cancelled or oversized memory checkpoint cannot transfer ownership or hide entries" {
    const t = std.testing;
    var history: msg.History = .{};
    defer history.deinit(t.allocator);
    var stage: msg.History = .{};
    defer stage.deinit(t.allocator);
    _ = try history.append(t.allocator, .{ .role = .user });
    _ = try history.append(t.allocator, .{ .role = .assistant, .stopReason = .stop });
    _ = try stage.append(t.allocator, .{ .role = .compactionSummary, .summary = "summary" });
    stage.entries.items[0].source = 2;
    stage.entries.items[0].memory = .{ .keep = 1 };
    var cancel: os.Cancel = .{};
    history.bytes = limits.max.history - stage.bytes + 1;
    try t.expectError(error.HistoryLimitExceeded, publish(t.allocator, &history, &stage, &cancel));
    history.bytes -= 1;
    cancel.stop();
    try t.expectError(error.Aborted, publish(t.allocator, &history, &stage, &cancel));
    try t.expect(history.checkpoint == null and history.excluded == 0 and stage.count() == 1);
    try publish(t.allocator, &history, &stage, &.{});
    try t.expect(history.bytes == limits.max.history and stage.count() == 0);
    const visible = try history.snapshot(t.allocator);
    defer t.allocator.free(visible);
    try t.expect(visible.len == 2 and visible[0].message.role == .compactionSummary and visible[1].message.role == .assistant);
    try t.expectEqual(msg.Role.assistant, history.lastRole().?);
}
