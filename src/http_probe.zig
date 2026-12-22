//! Loopback-only TLS contract test. This root is never installed.
pub const rho_tls_fixture = true;
pub const stored_fixture_key = "synthetic-stored-openai-key";
pub fn markerObserved() void {
    @import("replay_main.zig").barrier("RHO_TEST_MARKER_FD");
}
pub fn storeContended() void {
    @import("replay_main.zig").barrier("RHO_TEST_STORE_WAIT_FD");
}
pub const main = @import("main.zig").main;
