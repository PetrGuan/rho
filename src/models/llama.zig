//! Host-driven llama.cpp router operations. Pi extensions/llama/{client,provider}.ts
//! (MIT, Earendil Inc.). Catalog reads never issue a mutation or an inference.
const std = @import("std");
const local = @import("../local_models.zig");
const wire = @import("../protocol/wire.zig");
const limits = @import("../limits.zig");
const http = @import("../providers/http.zig");
const validModel = @import("../protocol/message.zig").validModel;
const Model = local.Model;
const Cancel = local.Cancel;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Value = std.json.Value;

pub const Request = struct { method: enum { GET, POST }, url: Bytes, body: Bytes = "" };
pub const Response = struct {
    status: u16,
    body: Bytes,
    /// Only true for an explicit completion of this download, never mere acceptance.
    download_complete: bool = false,
};
pub const Transport = struct {
    ctx: *anyopaque,
    /// No redirects or proxies. Return response bytes owned by the supplied arena.
    exchange: *const fn (*anyopaque, Allocator, Request, *const Cancel) anyerror!Response,
};
pub const Row = struct { model: Model, kind: local.Kind };
pub const Catalog = struct {
    base: Bytes = "",
    rows: []const Row = &.{},

    pub fn find(self: Catalog, id: Bytes) ?Model {
        for (self.rows) |row| if (eq(row.model.id, id)) return row.model;
        return null;
    }
};
pub const Action = enum { download, load };
pub const Job = struct {
    base: Bytes,
    id: Bytes,
    action: Action,
    ticket: local.Ticket,
    saw_download: bool = false,
    confirmed: bool = false,
};
pub const Progress = struct {
    ticket: local.Ticket,
    action: Action,
    done: u64 = 0,
    total: u64 = 0,
    completed: ?Model = null,
};

fn eq(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}
fn contains(list: Value, name: Bytes) !bool {
    if (list == .null) return false;
    if (list != .array) return error.InvalidLocalCatalog;
    for (list.array.items) |v| {
        if (v != .string) return error.InvalidLocalCatalog;
        if (eq(v.string, name)) return true;
    }
    return false;
}
fn positive(doc: Value, key: Bytes) ?u64 {
    const n = (wire.number(doc, key) catch null) orelse return null;
    return if (n == 0 or n > std.math.maxInt(u53)) null else n;
}
fn configured(args: []const Bytes) ?u64 {
    if (args.len < 2) return null;
    for (args[0 .. args.len - 1], args[1..]) |flag, value| {
        if (!eq(flag, "--ctx-size") and !eq(flag, "-ctx") and !eq(flag, "-c")) continue;
        const n = std.fmt.parseInt(u53, value, 10) catch continue;
        if (n != 0) return n;
    }
    return null;
}
fn parseModel(a: Allocator, item: Value, cache: Catalog) !Model {
    const id = try wire.str(item, "id") orelse return error.InvalidLocalCatalog;
    if (!validModel(id)) return error.InvalidLocalCatalog;
    const status = wire.field(item, "status") orelse return error.NotLocalRouter;
    const state = std.meta.stringToEnum(@FieldType(Model, "status"), try wire.str(status, "value") orelse "") orelse return error.InvalidLocalStatus;
    const failed = wire.field(status, "failed") orelse Value{ .bool = false };
    if (failed != .bool) return error.InvalidLocalStatus;
    var args: std.ArrayList(Bytes) = .empty;
    if (wire.field(status, "args")) |array| {
        if (array != .array or array.array.items.len > 1024) return error.InvalidLocalCatalog;
        for (array.array.items) |v| {
            if (v != .string) return error.InvalidLocalCatalog;
            try args.append(a, v.string);
        }
    }
    const architecture = wire.field(item, "architecture") orelse Value.null;
    const output = wire.field(architecture, "output_modalities") orelse Value.null;
    const decision = try contains(output, "decisions");
    const chat = output == .null or try contains(output, "text");
    const meta = wire.field(item, "meta") orelse Value.null;
    const cached = cache.find(id);
    const previous = if (cached) |m| if (m.context_window != 0) m.context_window else null else null;
    return .{
        .id = id,
        .args = args.items,
        .status = state,
        .failed = failed.bool,
        .source = std.meta.stringToEnum(@FieldType(Model, "source"), try wire.str(item, "source") orelse "") orelse .unknown,
        .decision = decision,
        .chat = chat,
        .thinking = chat and cached != null and cached.?.chat and cached.?.thinking,
        .context_window = positive(meta, "n_ctx") orelse configured(args.items) orelse previous orelse
            positive(meta, "n_ctx_train") orelse positive(item, "context_length") orelse 128000,
    };
}
fn thinking(props: Value) !bool {
    if (props != .object) return error.InvalidLocalProperties;
    const caps = wire.field(props, "chat_template_caps") orelse Value.null;
    const levels = wire.field(caps, "reasoning_effort_levels") orelse Value.null;
    for ([_]Bytes{ "minimal", "low", "medium", "high", "xhigh", "max" }) |level| if (try contains(levels, level)) return true;
    return std.mem.find(u8, try wire.str(props, "chat_template") orelse "", "enable_thinking") != null;
}
fn escape(a: Allocator, id: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (id) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "-_.~", ch) != null) {
            try out.append(a, ch);
        } else try out.appendSlice(a, &.{ '%', hex[ch >> 4], hex[ch & 15] });
    }
    return out.items;
}

pub const Service = struct {
    base: Bytes,
    transport: Transport,

    pub fn init(a: Allocator, address: Bytes, transport: Transport) !Service {
        if (address.len == 0) return error.LocalServiceNotConfigured;
        const base = try http.localBase(a, address);
        if (std.mem.endsWith(u8, base, "/v1")) return error.ExpectedRouterRoot;
        return .{ .base = base, .transport = transport };
    }
    fn send(self: Service, a: Allocator, path: Bytes, body: ?Bytes, cancel: *const Cancel) !Response {
        try cancel.check();
        const request = Request{ .method = if (body == null) .GET else .POST, .url = try std.mem.concat(a, u8, &.{ self.base, path }), .body = body orelse "" };
        const reply = self.transport.exchange(self.transport.ctx, a, request, cancel) catch |err| {
            try cancel.check();
            return err;
        };
        try cancel.check();
        if (reply.status < 200 or reply.status >= 300) return error.LocalRequestRejected;
        try limits.check(0, reply.body.len, limits.max.frame);
        return reply;
    }
    fn list(self: Service, a: Allocator, cancel: *const Cancel) ![]const Value {
        const doc = try wire.parse(a, (try self.send(a, "/models", null, cancel)).body);
        const data = wire.field(doc, "data") orelse return error.NotLocalRouter;
        if (data != .array or data.array.items.len > 1024) return error.InvalidLocalCatalog;
        return data.array.items;
    }
    fn autoload(self: Service, a: Allocator, cancel: *const Cancel) !bool {
        const doc = try wire.parse(a, (try self.send(a, "/props", null, cancel)).body);
        const flag = wire.field(doc, "models_autoload") orelse return false;
        return flag == .bool and flag.bool;
    }
    /// Return a replacement only after all probes finish. Keep the prior arena live during refresh.
    pub fn refresh(self: Service, a: Allocator, prior: Catalog, allow_network: bool, cancel: *const Cancel) !Catalog {
        const cached = if (eq(prior.base, self.base)) prior else Catalog{ .base = self.base };
        try cancel.check();
        if (!allow_network) return cached;
        const data = try self.list(a, cancel);
        const models = try a.alloc(Model, data.len);
        var needs_router = false;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (data, models) |item, *model| {
            model.* = try parseModel(a, item, cached);
            if ((try seen.getOrPut(a, model.id)).found_existing) return error.DuplicateModel;
            if (model.status == .unloaded and !model.failed) needs_router = true;
        }
        const automatic = needs_router and (self.autoload(a, cancel) catch |err| switch (err) {
            error.Aborted, error.OutOfMemory => return err,
            else => false,
        });
        var rows: std.ArrayList(Row) = .empty;
        for (models) |entry| {
            if (!entry.chat and !entry.decision) continue;
            if (entry.failed or !(entry.status == .loaded or entry.status == .sleeping or (automatic and entry.status == .unloaded))) continue;
            var model = entry;
            if (model.probeTemplate()) {
                var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer scratch.deinit();
                const temp = scratch.allocator();
                const path = try temp.print("/props?model={s}&autoload=false", .{try escape(temp, model.id)});
                const props = try wire.parse(temp, (try self.send(temp, path, null, cancel)).body);
                model.thinking = try thinking(props);
                const settings = wire.field(props, "default_generation_settings") orelse Value.null;
                model.context_window = positive(settings, "n_ctx") orelse model.context_window;
            }
            try rows.append(a, .{ .model = model, .kind = local.classify(model, models) });
        }
        try cancel.check();
        return .{ .base = self.base, .rows = rows.items };
    }

    /// A mutation is issued once. Polling never reissues it or selects a model.
    pub fn start(self: Service, a: Allocator, action: Action, target: local.Load, cancel: *const Cancel) !Job {
        if (!validModel(target.id) or !std.unicode.utf8ValidateSlice(target.id)) return error.InvalidModel;
        if (action == .download and !local.repository(target.id)) return error.InvalidRepository;
        var job = Job{ .ticket = target.ticket, .base = self.base, .action = action, .id = try a.dupe(u8, target.id) };
        const body = try wire.encode(a, .{ .model = job.id });
        const reply = try self.send(a, if (action == .load) "/models/load" else "/models", body, cancel);
        job.confirmed = reply.download_complete and action == .download;
        return job;
    }
    pub fn poll(self: Service, a: Allocator, job: *Job, cancel: *const Cancel) !Progress {
        if (!eq(job.base, self.base)) return error.LocalServiceChanged;
        var progress = Progress{ .ticket = job.ticket, .action = job.action };
        var observed = job.saw_download;
        for (try self.list(a, cancel)) |item| {
            if (!eq(try wire.str(item, "id") orelse "", job.id)) continue;
            const model = try parseModel(a, item, .{});
            if (model.failed) return if (job.action == .load) error.LocalLoadFailed else error.LocalDownloadFailed;
            const status = wire.field(item, "status").?;
            if (wire.field(status, "progress")) |values| {
                if (values != .object) return error.InvalidProgress;
                for (values.object.values()) |stage| {
                    const done = try wire.number(stage, "done") orelse return error.InvalidProgress;
                    const total = try wire.number(stage, "total") orelse return error.InvalidProgress;
                    if (done > total) return error.InvalidProgress;
                    progress.done = try std.math.add(u64, progress.done, done);
                    progress.total = try std.math.add(u64, progress.total, total);
                }
            }
            if (model.status == .downloading) observed = true;
            const downloaded = job.action == .download and (observed or job.confirmed) and
                (model.status == .loaded or model.status == .unloaded or model.status == .sleeping);
            if ((job.action == .load and model.status == .loaded) or downloaded) progress.completed = model;
            break;
        }
        try cancel.check();
        job.saw_download = observed;
        return progress;
    }
    pub fn infer(self: Service, a: Allocator, catalog: Catalog, id: Bytes, body: Bytes, cancel: *const Cancel) !Bytes {
        if (!eq(catalog.base, self.base)) return error.LocalServiceChanged;
        const model = catalog.find(id) orelse return error.LocalModelUnavailable;
        if (!model.chat or model.failed) return error.LocalModelUnavailable;
        const request = try wire.parseLimited(a, body, limits.max.record);
        if (!eq(try wire.str(request, "model") orelse "", id)) return error.WrongModel;
        return (try self.send(a, "/v1/chat/completions", body, cancel)).body;
    }
};

test {
    _ = @import("llama_test.zig");
}
