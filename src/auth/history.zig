//! Per-provider observations survive runtime replacements but not process exit.
const std = @import("std");
const Digest = [32]u8;

pub const Operation = [16]u8;

pub const Stamp = struct {
    operation: ?Operation = null,
    token: Digest,
    predecessor: Digest,
    state: union(enum) {
        unknown,
        damaged,
        issued: struct { successor: Digest, changed_token: bool, confirmed: bool = false },
    },
};

fn same(a: *const Digest, b: *const Digest) bool {
    return std.mem.eql(u8, a, b);
}

pub const History = struct {
    pub const limit = 1024;
    stamps: std.ArrayList(Stamp) = .empty,
    sealed: bool = false,
    needs_marker: bool = false,
    unidentified: bool = false,

    pub fn reserve(self: *History, a: std.mem.Allocator) !void {
        if (self.sealed or self.stamps.items.len == limit) return error.CredentialHistoryFull;
        if (self.stamps.items.len == self.stamps.capacity) {
            try self.stamps.ensureTotalCapacityPrecise(a, @min(limit, @max(4, self.stamps.capacity * 2)));
        }
    }

    // An unknown exchange and a known transition are independent facts. Neither cancels the other.
    pub fn record(self: *History, a: std.mem.Allocator, entry: Stamp) void {
        // Check the complete set before upgrading a damaged observation in place.
        for (self.stamps.items) |*old| {
            const input = same(&entry.predecessor, &old.predecessor);
            if (entry.operation != null and std.meta.eql(entry.operation, old.operation) and (!input or !same(&old.token, &entry.token))) {
                self.sealed = true;
                return;
            }
            if (entry.state != .issued or old.state != .issued) continue;
            const output = same(&entry.state.issued.successor, &old.state.issued.successor);
            if (input != output or (input and (!same(&old.token, &entry.token) or old.state.issued.changed_token != entry.state.issued.changed_token))) {
                self.sealed = true;
                return;
            }
        }
        var damaged: ?*Stamp = null;
        for (self.stamps.items) |*old| {
            if (!same(&entry.predecessor, &old.predecessor)) continue;
            if (entry.state == .damaged) return;
            if (old.state == .damaged) damaged = old;
            if (!std.meta.eql(entry.operation, old.operation)) continue;
            if (std.meta.activeTag(entry.state) == std.meta.activeTag(old.state)) return;
            if (entry.operation == null) continue;
            // Only a receipt for this exact exchange explains an intent. A restored
            // predecessor can have been submitted again by a different process.
            if (entry.state == .issued) old.* = entry;
            return;
        }
        if (damaged) |old| {
            old.* = entry;
            return;
        }
        // Never evict a suspect token to make room for another one.
        self.reserve(a) catch {
            self.sealed = true;
            return;
        };
        self.stamps.appendAssumeCapacity(entry);
    }
    fn consumed(self: *const History, grant: *const Digest) bool {
        for (self.stamps.items) |*item| if (same(grant, &item.predecessor)) return true;
        return false;
    }
    pub fn rejects(self: *History, token: *const Digest, grant: *const Digest, confirmed: bool) bool {
        if (self.sealed or self.consumed(grant)) return true;
        for (self.stamps.items) |*item| {
            if (!same(&item.token, token)) continue;
            if (item.state != .issued or item.state.issued.changed_token) return true;
            const issued = &item.state.issued;
            // A later B → C proves B was installed even if A → B was observed afterwards.
            if (issued.confirmed or self.consumed(&issued.successor)) continue;
            if (!same(grant, &issued.successor)) return true;
        }
        if (confirmed) for (self.stamps.items) |*item| {
            if (item.state == .issued and same(grant, &item.state.issued.successor)) item.state.issued.confirmed = true;
        };
        return false;
    }
};
