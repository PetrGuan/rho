const std = @import("std");
const t = std.testing;
const local = @import("../local_models.zig");
const service = local.service;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

const Fake = struct {
    const base = "http://127.0.0.1:8080";
    catalog: Bytes =
        \\{"data":[{"id":"hidden","source":"preset","status":{"value":"loading","args":["--hf-repo-draft","org/draft"]}},
        \\{"id":"a/b","status":{"value":"loaded"},"meta":{"n_ctx":8000}},
        \\{"id":"sleep","status":{"value":"sleeping","args":["-c","4096"]}},
        \\{"id":"org/draft:q4","source":"cache","status":{"value":"unloaded"},"context_length":20000},
        \\{"id":"failed","status":{"value":"unloaded","failed":true}},
        \\{"id":"image","status":{"value":"loaded"},"architecture":{"output_modalities":["image"]}},
        \\{"id":"decision","status":{"value":"loaded"},"architecture":{"output_modalities":["decisions"]}}]}
    ,
    autoload: bool = true,
    probes: usize = 0,
    lists: usize = 0,
    loads: usize = 0,
    downloads: usize = 0,
    inference: usize = 0,
    interrupt: ?*local.Cancel = null,
    reject: bool = false,

    fn transport(self: *Fake) service.Transport {
        return .{ .ctx = self, .exchange = exchange };
    }
    fn exchange(ctx: *anyopaque, a: Allocator, req: service.Request, _: *const local.Cancel) !service.Response {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        if (f.reject) return .{ .status = 404, .body = "{}" };
        return .{ .status = 200, .body = try f.answer(a, req) };
    }
    fn answer(f: *Fake, a: Allocator, req: service.Request) !Bytes {
        const path = std.mem.cutPrefix(u8, req.url, base) orelse return error.UnexpectedEndpoint;
        if (req.method == .POST) {
            if (std.mem.eql(u8, path, "/v1/chat/completions")) {
                f.inference += 1;
                return error.LocalServiceUnavailable;
            }
            try t.expectEqualStrings("{\"model\":\"org/draft:q4\"}", req.body);
            if (std.mem.eql(u8, path, "/models/load")) f.loads += 1 else if (std.mem.eql(u8, path, "/models")) f.downloads += 1 else return error.UnexpectedEndpoint;
            return "{}";
        }
        if (std.mem.eql(u8, path, "/models")) {
            f.lists += 1;
            return a.dupe(u8, f.catalog);
        }
        if (std.mem.eql(u8, path, "/props")) return if (f.autoload) "{\"models_autoload\":true}" else error.NotSupported;
        if (!std.mem.eql(u8, path, "/props?model=a%2Fb&autoload=false") and !std.mem.eql(u8, path, "/props?model=sleep&autoload=false")) return error.UnexpectedProbe;
        f.probes += 1;
        if (f.interrupt) |cancel| cancel.stop();
        if (std.mem.startsWith(u8, path, "/props?model=sleep")) return "{\"default_generation_settings\":{\"n_ctx\":2048}}";
        return "{\"chat_template_caps\":{\"reasoning_effort_levels\":[\"medium\"]}}";
    }
};

test "local refresh probes only resident chat templates and keeps unloaded metadata scoped to one origin" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f = Fake{};
    try t.expectError(error.LoopbackOnly, service.Service.init(a, "https://remote.invalid:8080", f.transport()));
    const client = try service.Service.init(a, "http://localhost:8080/", f.transport());
    const cached = service.Catalog{ .base = Fake.base, .rows = &.{.{ .kind = .cache, .model = .{ .id = "org/draft:q4", .context_window = 8192, .thinking = true } }} };
    try t.expectEqual(1, (try client.refresh(a, cached, false, &.{})).rows.len);
    try t.expectEqual(0, f.lists);
    const view = try client.refresh(a, cached, true, &.{});
    try t.expect(view.rows.len == 4 and f.probes == 2 and f.loads == 0 and f.downloads == 0);
    try t.expect(view.find("a/b").?.thinking and view.find("sleep").?.context_window == 2048);
    const draft = view.find("org/draft:q4").?;
    try t.expect(draft.thinking and draft.context_window == 8192 and view.rows[2].kind == .preset_draft);
    try t.expectError(error.LocalModelUnavailable, client.infer(a, view, "decision", "{}", &.{}));
    try t.expectError(error.LocalServiceUnavailable, client.infer(a, view, "a/b", "{\"model\":\"a/b\"}", &.{}));
    try t.expectEqual(1, f.inference);
    f.autoload = false;
    try t.expect((try client.refresh(a, view, true, &.{})).find("org/draft:q4") == null);
    var cancel = local.Cancel{};
    f.interrupt = &cancel;
    try t.expectError(error.Aborted, client.refresh(a, view, true, &cancel));
    try t.expectEqual(4, view.rows.len);
}

test "download and load are explicit; progress polling cannot repeat a mutation or commit stale selection" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f = Fake{};
    const client = try service.Service.init(a, Fake.base, f.transport());
    var selector = local.Selector{ .gpa = t.allocator };
    defer selector.deinit();
    _ = try selector.begin("org/draft:q4");
    const target = try selector.confirm(a);
    f.reject = true;
    try t.expectError(error.LocalRequestRejected, client.start(a, .download, target, &.{}));
    f.reject = false;
    var download = try client.start(a, .download, target, &.{});
    for (0..2) |_| try t.expect((try client.poll(a, &download, &.{})).completed == null);
    f.catalog =
        \\{"data":[{"id":"org/draft:q4","status":{"value":"downloading","progress":{"part":{"done":7,"total":13}}}}]}
    ;
    const partial = try client.poll(a, &download, &.{});
    try t.expect(partial.completed == null and partial.done == 7 and partial.total == 13);
    f.catalog =
        \\{"data":[{"id":"org/draft:q4","status":{"value":"unloaded"}}]}
    ;
    try t.expect((try client.poll(a, &download, &.{})).completed != null and f.loads == 0);
    var load = try client.start(a, .load, target, &.{});
    _ = try selector.begin("other");
    f.catalog =
        \\{"data":[{"id":"org/draft:q4","status":{"value":"loaded"}}]}
    ;
    const ready = try client.poll(a, &load, &.{});
    try t.expect(ready.completed != null and !selector.finishLoad(ready.ticket, ready.completed));
    try t.expect(f.loads == 1 and f.downloads == 1 and selector.active.len == 0);
}
