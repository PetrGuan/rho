//! Test-only host. Stop after the input descriptor closes, before the first shard.
pub const main = @import("catalog_main.zig").main;

pub fn storeSynced() void {
    @import("replay_main.zig").barrier("RHO_TEST_STORE_SYNC_FD");
}

pub fn catalogLoaded() void {
    @import("replay_main.zig").barrier("RHO_TEST_CATALOG_FD");
}
