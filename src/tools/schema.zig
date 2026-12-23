//! Built-in tool schemas only; dynamic MCP schemas need their own admission check.
// Pi packages/ai/src/utils/validation.ts (MIT, Earendil Inc.).
const std = @import("std");
const wire = @import("../protocol/wire.zig");
const msg = @import("../protocol/message.zig");
const limits = @import("../limits.zig");
const Value = std.json.Value;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const field = wire.field;

pub fn arguments(arena: Allocator, call: msg.Call) !Value {
    if (call.argumentsError != null) return error.InvalidArguments;
    // Parsing separately keeps both mutations and coercions out of the stored wire arguments.
    const raw = try wire.parse(arena, call.arguments.bytes);
    if (raw != .object) return error.ExpectedObject;
    return raw;
}

fn unescape(a: Allocator, text: Bytes, dots: bool) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '~' and i + 1 < text.len and (text[i + 1] == '1' or text[i + 1] == '0')) {
            i += 1;
            try out.append(a, if (text[i] == '1') '/' else '~');
        } else try out.append(a, if (dots and text[i] == '/') '.' else text[i]);
    }
    return out.items;
}

fn displayPath(a: Allocator, pointer: Bytes) !Bytes {
    if (pointer.len == 0) return "root";
    return unescape(a, pointer[1..], true);
}

fn childPath(a: Allocator, path: Bytes, name: Bytes) !Bytes {
    var p: std.ArrayList(u8) = .empty;
    try p.appendSlice(a, path);
    try p.append(a, '/');
    for (name) |ch| switch (ch) {
        '/' => try p.appendSlice(a, "~1"),
        '~' => try p.appendSlice(a, "~0"),
        else => try p.append(a, ch),
    };
    return p.items;
}

fn matches(kind: Bytes, v: Value) bool {
    if (std.mem.eql(u8, kind, "number")) return v == .float or v == .integer;
    if (std.mem.eql(u8, kind, "boolean")) return v == .bool;
    return std.mem.eql(u8, kind, @tagName(v)) and v != .number_string;
}

fn requiredKeys(schema: Value) ![]const Value {
    const required = field(schema, "required") orelse return &.{};
    if (required != .array) return error.InvalidSchema;
    for (required.array.items) |key| if (key != .string) return error.InvalidSchema;
    return required.array.items;
}

/// Native factories use a smaller subset than the built-in runner; no references or unions.
pub fn admit(schema: Value) !void {
    try admitNode(schema, 0);
}

fn admitNode(schema: Value, depth: usize) error{InvalidSchema}!void {
    if (depth > limits.max.depth or schema != .object) return error.InvalidSchema;
    const tag = field(schema, "type") orelse return error.InvalidSchema;
    if (tag != .string) return error.InvalidSchema;
    const kind = std.meta.stringToEnum(enum { object, array, string, number, integer, boolean, null }, tag.string) orelse return error.InvalidSchema;
    if (depth == 0 and kind != .object) return error.InvalidSchema;
    if (kind == .object and field(schema, "additionalProperties") == null) return error.InvalidSchema;
    if (kind == .array and field(schema, "items") == null) return error.InvalidSchema;
    for (schema.object.keys()) |key| {
        const name = std.meta.stringToEnum(enum { type, description, properties, required, additionalProperties, items, minItems, maxItems, minimum }, key) orelse return error.InvalidSchema;
        const value = field(schema, key).?;
        switch (name) {
            .type => {},
            .description => if (value != .string) return error.InvalidSchema,
            .properties => {
                if (kind != .object or value != .object) return error.InvalidSchema;
                for (value.object.values()) |child| try admitNode(child, depth + 1);
            },
            .required => {
                if (kind != .object) return error.InvalidSchema;
                for (try requiredKeys(schema)) |item| {
                    const props = field(schema, "properties") orelse return error.InvalidSchema;
                    if (field(props, item.string) == null) return error.InvalidSchema;
                }
            },
            .additionalProperties => if (kind != .object or value != .bool or value.bool) return error.InvalidSchema,
            .items => {
                if (kind != .array) return error.InvalidSchema;
                try admitNode(value, depth + 1);
            },
            .minItems, .maxItems => if (kind != .array or value != .integer or value.integer < 0) return error.InvalidSchema,
            .minimum => if (kind != .integer or value != .integer) return error.InvalidSchema,
        }
    }
}

pub const Validator = struct {
    arena: Allocator,
    root: Value,
    problem: Bytes = "root: invalid arguments",

    pub fn init(a: Allocator, parameters: wire.Raw) !Validator {
        return .{ .arena = a, .root = try wire.parse(a, parameters.bytes) };
    }

    /// First pass can coerce; the final check after hooks validates without changing the target.
    pub fn validate(self: *Validator, value: *Value, coerce: bool) !void {
        if (!try self.visit(self.root, value, "", 0, coerce)) return error.InvalidArguments;
    }

    fn fail(self: *Validator, path: Bytes, why: Bytes) !bool {
        self.problem = try std.fmt.allocPrint(self.arena, "{s}: {s}", .{ try displayPath(self.arena, path), why });
        return false;
    }

    fn resolve(self: *Validator, ref: Bytes) !?Value {
        const rest = std.mem.cutPrefix(u8, ref, "#/") orelse return null;
        var v = self.root;
        var keys = std.mem.splitScalar(u8, rest, '/');
        while (keys.next()) |key| v = field(v, try unescape(self.arena, key, false)) orelse return null;
        return v;
    }

    fn visit(self: *Validator, schema: Value, v: *Value, path: Bytes, depth: usize, coerce: bool) anyerror!bool {
        if (depth > limits.max.depth) return self.fail(path, "schema depth exceeded");
        if (try wire.str(schema, "$ref")) |ref| {
            const def = try self.resolve(ref) orelse return self.fail(path, "unresolved reference");
            return self.visit(def, v, path, depth + 1, coerce);
        }
        if (field(schema, "anyOf") orelse field(schema, "oneOf")) |choices| {
            if (choices != .array) return error.InvalidSchema;
            // Prefer a branch already matching the original (especially null) over a conversion.
            for ([_]bool{ false, true }) |convert| {
                if (convert and !coerce) break;
                var matched: ?Value = null;
                for (choices.array.items) |choice| {
                    var candidate = if (convert) try wire.parse(self.arena, try wire.encode(self.arena, v.*)) else v.*;
                    if (!try self.visit(choice, &candidate, path, depth + 1, convert)) continue;
                    if (matched != null) return self.fail(path, "ambiguous oneOf");
                    matched = candidate;
                    if (field(schema, "oneOf") == null) break;
                }
                if (matched) |result| {
                    v.* = result;
                    return true;
                }
            }
            return self.fail(path, "no matching type");
        }
        const types = field(schema, "type") orelse return self.fail(path, "missing schema type");
        const kinds = if (types == .array) types.array.items else &[_]Value{types};
        var ok = false;
        for (kinds) |kind| {
            if (kind != .string) return error.InvalidSchema;
            if (matches(kind.string, v.*)) {
                ok = true;
                break;
            }
        }
        if (!ok and coerce) for (kinds) |kind| {
            if (std.mem.eql(u8, kind.string, "array")) {
                var array = std.json.Array.init(self.arena);
                try array.append(v.*);
                v.* = .{ .array = array };
                ok = true;
            } else if (v.* == .string and (std.mem.eql(u8, kind.string, "integer") or std.mem.eql(u8, kind.string, "number"))) {
                const n = wire.parse(self.arena, v.string) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                if (matches(kind.string, n)) {
                    v.* = n;
                    ok = true;
                }
            }
            if (ok) break;
        };
        if (!ok) return self.fail(path, "wrong type");
        if (v.* == .integer) if (field(schema, "minimum")) |min| {
            if (min != .integer) return error.InvalidSchema;
            if (v.integer < min.integer) return self.fail(path, "below minimum");
        };
        if (v.* == .array) {
            if (try wire.number(schema, "minItems")) |min| if (v.array.items.len < min) return self.fail(path, "too few items");
            if (try wire.number(schema, "maxItems")) |max| if (v.array.items.len > max) return self.fail(path, "too many items");
            const items = field(schema, "items") orelse return true;
            for (v.array.items, 0..) |*el, i| {
                const p = try std.fmt.allocPrint(self.arena, "{s}/{d}", .{ path, i });
                if (!try self.visit(items, el, p, depth + 1, coerce)) return false;
            }
        }
        if (v.* != .object) return true;
        const props = field(schema, "properties") orelse Value{ .object = .empty };
        if (props != .object) return error.InvalidSchema;
        const required = try requiredKeys(schema);
        for (required) |key| if (!v.object.contains(key.string)) return self.fail(try childPath(self.arena, path, key.string), "missing");
        var i: usize = 0;
        while (i < v.object.count()) {
            const key = v.object.keys()[i];
            const entry = &v.object.values()[i];
            const p = try childPath(self.arena, path, key);
            const def = field(props, key) orelse return self.fail(p, "unknown field");
            if (entry.* == .null and coerce) {
                const mandatory = for (required) |name| {
                    if (std.mem.eql(u8, name.string, key)) break true;
                } else false;
                if (!mandatory and !try self.visit(def, entry, p, depth + 1, false)) {
                    if (try wire.str(def, "$ref")) |ref| if (try self.resolve(ref) == null) return false;
                    _ = v.object.orderedRemove(key);
                    continue;
                }
            }
            if (!try self.visit(def, entry, p, depth + 1, coerce)) return false;
            i += 1;
        }
        return true;
    }
};

test "native tool admission and runner reject malformed required fields" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectError(error.InvalidSchema, admit(try wire.parse(a,
        \\{"type":"object","additionalProperties":false,"properties":{"list":{"type":"array"}}}
    )));
    for ([_]Bytes{ "true", "[0]" }) |bad| {
        const schema = try a.print("{{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{{\"nested\":{{\"type\":\"object\",\"additionalProperties\":false,\"required\":{s}}}}}}}", .{bad});
        var validator = try Validator.init(a, .{ .bytes = schema });
        try t.expectError(error.InvalidSchema, admit(validator.root));
        var value = try wire.parse(a, "{\"nested\":{}}");
        try t.expectError(error.InvalidSchema, validator.validate(&value, true));
    }
}

test "schema coercion on a copy, local ref, nullable union and precise escaped paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const def =
        \\{"type":"object","required":["n"],"properties":{
        \\ "n":{"type":"integer"}, "one":{"type":"array","items":{"type":"number"}},
        \\ "skip":{"type":"string"},"ok":{"$ref":"#/$defs/nullable"},
        \\ "a/b~c":{"$ref":"#/$defs/missing"}},"$defs":{"nullable":{"anyOf":[{"type":"number"},{"type":"null"}]}}}
    ;
    var v = try Validator.init(a, .{ .bytes = def });
    const input = "{\"n\":\"42\",\"one\":\"7\",\"skip\":null,\"ok\":null}";
    var call: msg.Call = .{ .name = "test", .id = "0", .arguments = .{ .bytes = input } };
    var data = try arguments(a, call);
    try v.validate(&data, true);
    try v.validate(&data, false);
    try t.expectEqual(42, field(data, "n").?.integer);
    try t.expectEqual(7, field(data, "one").?.array.items[0].integer);
    try t.expect(field(data, "skip") == null);
    try t.expect(field(data, "ok").? == .null);
    data.object.getPtr("n").?.* = .{ .integer = 0 };
    try t.expectEqualStrings("42", field(try arguments(a, call), "n").?.string);
    try data.object.put(a, "a/b~c", .null);
    try t.expectError(error.InvalidArguments, v.validate(&data, true));
    try t.expectEqualStrings("a/b~c: unresolved reference", v.problem);
    try t.expectEqualStrings("root", try displayPath(a, ""));
    try t.expectEqualStrings("edits.0.old/Text~", try displayPath(a, "/edits/0/old~1Text~0"));
    call.argumentsError = "invalid source";
    call.arguments.bytes = "{";
    try t.expectError(error.InvalidArguments, arguments(a, call));
}
