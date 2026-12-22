const std = @import("std");

/// Test-only handoff barrier: no wall-clock guess about when the worker finished syncing.
pub fn warmCheck() void {
    barrier("RHO_TEST_WARM_CHECK_FD");
}
pub fn exportPrepared() void {
    barrier("RHO_TEST_EXPORT_FD");
}
pub fn inventoryBoundary() void {
    barrier("RHO_TEST_INVENTORY_FD");
}
pub fn keyApplied() void {
    barrier("RHO_TEST_KEY_APPLIED_FD");
}
pub fn storeSynced() void {
    barrier("RHO_TEST_STORE_SYNC_FD");
}
pub fn storeContended() void {
    barrier("RHO_TEST_STORE_WAIT_FD");
}
pub fn completionReady(id: u64) void {
    if (id == 1) barrier("RHO_TEST_COMPLETION_1_FD");
    if (id == 2) barrier("RHO_TEST_COMPLETION_2_FD");
}
pub fn completionRetired(id: u64) void {
    if (id == 1) notify("RHO_TEST_COMPLETION_1_FD");
    if (id == 2) notify("RHO_TEST_COMPLETION_2_FD");
}
pub fn completionDrained() void {
    notify("RHO_TEST_COMPLETION_DRAIN_FD");
}
fn notify(name: [*:0]const u8) void {
    const raw = std.c.getenv(name) orelse return;
    const fd = std.fmt.parseInt(c_int, std.mem.span(raw), 10) catch return;
    _ = std.c.write(fd, ".", 1);
}
pub fn beforeSettlement() void {
    barrier("RHO_TEST_SETTLE_FD");
}
pub fn statsStarted() void {
    barrier("RHO_TEST_STATS_FD");
}
pub fn checkpointSynced() void {
    barrier("RHO_TEST_CHECKPOINT_FD");
}
pub fn settingsPinned() void {
    barrier("RHO_TEST_PIN_FD");
}
pub fn settingsLoaded() void {
    barrier("RHO_TEST_SETTINGS_FD");
}
pub fn resourceScanStarted() void {
    barrier("RHO_TEST_SCAN_FD");
}
pub fn userResourcesLoaded() void {
    barrier("RHO_TEST_RESOURCES_FD");
}
pub fn projectScanStarted() void {
    barrier("RHO_TEST_ANCESTORS_FD");
}
pub fn projectResourcesLoaded() void {
    barrier("RHO_TEST_PROJECT_FD");
}
pub fn barrier(name: [*:0]const u8) void {
    const raw = std.c.getenv(name) orelse return;
    const fd = std.fmt.parseInt(c_int, std.mem.span(raw), 10) catch return;
    if (std.c.write(fd, "!", 1) != 1) return;
    var fds = [_]std.c.pollfd{.{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 }};
    if (std.c.poll(&fds, 1, 5000) > 0) {
        var byte: [1]u8 = undefined;
        _ = std.c.read(fd, &byte, 1);
    }
}

var syncs: usize = 0;
/// A test peer can fail the third append's sync (input, refusal, omission).
pub fn sessionSync(fd: c_int) c_int {
    if (std.c.getenv("RHO_TEST_WARM_SYNC_FD") != null) {
        syncs += 1;
        if (syncs == 3) {
            barrier("RHO_TEST_WARM_SYNC_FD");
            if (std.c.getenv("RHO_TEST_FAIL_WARM_SYNC") != null) return -1;
        }
    }
    if (std.c.getenv("RHO_TEST_FAIL_CHECKPOINT_SYNC") != null) {
        checkpointSynced();
        return -1;
    }
    if (std.c.getenv("RHO_TEST_RETRY_SYNC") != null) {
        syncs += 1;
        if (syncs == 3) return -1;
    }
    return std.c.fsync(fd);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    return @import("main.zig").start(init, true);
}
