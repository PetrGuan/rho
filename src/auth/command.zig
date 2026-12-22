//! Only an explicit OpenAI API key operation. Pi cli/auth-{login,logout}.ts (MIT, Earendil Inc.).
const std = @import("std");
const c = std.c;
const os = @import("../platform.zig");
const tty = @import("../platform/tty.zig");
const auth = @import("store.zig");
const sync = @import("runtime.zig");
const key = @import("key.zig");
const Bytes = []const u8;
const listing = @import("../platform/listing.zig");

const Command = struct {
    store: *auth.Store,
    before: ?Bytes,
    after: ?Bytes = null,
    input: [key.max_key]u8 = undefined,

    fn prompt(self: *Command, term: *tty.Terminal, cancel: *const os.Cancel) !auth.Credential {
        var window = try @import("login.zig").Window.start(.{}, cancel, 300_000);
        window.terminal = term.fd;
        term.startHidden() catch |err| return if (err == error.BackgroundTerminal) error.LoginRequiresTerminal else err;
        _ = try window.remaining();
        try term.write(if (self.before != null) "Replace stored OpenAI API key (hidden; Ctrl+C cancels): " else "Enter OpenAI API key (hidden; Ctrl+C cancels): ");
        var line = @import("input.zig").Line{ .data = &self.input };
        var fds = [_]c.pollfd{.{ .fd = term.fd, .events = c.POLL.IN, .revents = 0 }};
        while (true) {
            const n = c.poll(&fds, 1, @intCast(@min(50, try window.remaining())));
            if (n < 0 and c.errno(n) != .INTR) return error.WaitFailed;
            if (n <= 0) continue;
            _ = try window.remaining();
            const value = try line.read(term.fd, .api_key) orelse continue;
            key.validateOpenAI(value) catch return error.InvalidOpenAIKey;
            _ = try window.remaining();
            return .{ .api_key = value };
        }
    }
    fn acquire(ctx: *anyopaque, _: auth.Provider, cancel: *const os.Cancel) !auth.Credential {
        const self: *Command = @ptrCast(@alignCast(ctx));
        var term = tty.Terminal.open() catch return error.LoginRequiresTerminal;
        const value = self.prompt(&term, cancel);
        try term.closeHidden();
        return value;
    }
    fn persist(ctx: *anyopaque, id: auth.Provider, change: sync.Change, review: bool, cancel: *const os.Cancel) !auth.Outcome {
        const self: *Command = @ptrCast(@alignCast(ctx));
        if (review) return error.RotationNeedsReview;
        self.after = switch (change) {
            .login => |value| value.api_key,
            .logout => null,
            else => unreachable,
        };
        return self.store.changeKey(id, self.before, self.after, cancel);
    }
    fn inspect(ctx: *anyopaque, id: auth.Provider, cancel: *const os.Cancel) !sync.Availability {
        const self: *Command = @ptrCast(@alignCast(ctx));
        if (@hasDecl(@import("root"), "keyApplied")) @import("root").keyApplied();
        const stored = try self.store.readKey(id, cancel) orelse {
            if (self.after != null) return error.CredentialChanged;
            return .{};
        };
        defer stored.deinit();
        if (self.after == null or !std.mem.eql(u8, self.after.?, stored.bytes)) return error.CredentialChanged;
        return .{ .configured = true, .stored = .api_key };
    }
};

fn execute(store: *auth.Store, login: bool, comptime headless: bool) !sync.Receipt {
    if (login and (headless or c.isatty(0) == 0 or c.isatty(1) == 0)) return error.LoginRequiresTerminal;
    var cancel = os.Cancel{};
    const before = try store.readKey(.openai, &cancel);
    defer if (before) |value| value.deinit();
    store.reader.forgetSecrets();
    var command = Command{ .store = store, .before = if (before) |value| value.bytes else null };
    defer std.crypto.secureZero(u8, &command.input);
    var owner = sync.Owner{ .storage = .{ .ctx = &command, .write = Command.persist } };
    defer owner.deinit();
    defer owner.close();
    const runtime = try owner.replace(.{ .ctx = &command, .inspect = Command.inspect });
    if (!headless and login) return runtime.loginWith(.openai, .{ .ctx = &command, .acquire = Command.acquire }, &cancel);
    return runtime.change(.openai, .logout, &cancel);
}

fn warn(text: Bytes) u8 {
    listing.send(2, &.{text}, 200) catch {};
    return 1;
}

pub fn run(store: *auth.Store, login: bool, comptime headless: bool) !u8 {
    const result = execute(store, login, headless) catch |err| switch (err) {
        error.UnsupportedCredentialSource => return warn("rho: this command cannot replace or remove an OAuth account or dynamic key source\n"),
        else => return err,
    };
    store.reader.forgetSecrets();
    const outcome = switch (result) {
        .synchronized => |v| v,
        .not_started, .not_committed => |err| return err,
        .review_required => return error.RotationNeedsReview,
        .unknown => return warn("rho: credential update not confirmed; inspect private state before retrying\n"),
        .unsynchronized => |v| {
            if (v.storage == .unchanged) return error.CredentialChanged;
            return warn(if (v.cause == error.AppliedButCleanupFailed)
                "rho: credential change committed, but private staging cleanup failed; inspect the user directory\n"
            else
                "rho: credential change committed, but local verification failed; check the account before continuing\n");
        },
        .deferred, .rotation_unsaved => unreachable,
    };
    const text: Bytes = if (login)
        "Saved OpenAI API key locally.\n"
    else if (outcome == .committed)
        "Removed stored OpenAI API key. Environment variables are unchanged.\n"
    else
        "No stored OpenAI API key. Environment variables are unchanged.\n";
    listing.send(1, &.{text}, 5000) catch |err| {
        if (outcome == .committed) return warn("rho: credential change committed, but reporting failed; check local state before continuing\n");
        return err;
    };
    return 0;
}
