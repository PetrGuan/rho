//! Loopback-only TLS contract test. This root is never installed.
pub const rho_tls_fixture = true;
pub const main = @import("main.zig").main;
