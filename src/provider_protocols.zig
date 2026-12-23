//! Transport-independent, opt-in codecs. Registering a codec does not enable an endpoint.
pub const message = @import("protocol/message.zig");
pub const responses = @import("providers/responses.zig");
pub const codex = @import("providers/codex.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const google = @import("providers/google.zig");
pub const bedrock = @import("providers/bedrock.zig");
pub const mistral = @import("providers/mistral.zig");
pub const copilot = @import("providers/copilot.zig");
pub const openrouter = @import("providers/openrouter.zig");
pub const chat = @import("providers/chat.zig");
pub const operations = @import("providers/operations.zig");
pub const proxy = @import("providers/proxy.zig");
pub const https = @import("providers/https.zig");
pub const cloudflare = @import("providers/cloudflare.zig");
pub const compatibility = @import("providers/compatibility.zig");
pub const Cancel = @import("platform.zig").Cancel;
pub const Clock = @import("runtime.zig").Clock;

test {
    _ = @import("providers/compatibility_test.zig");
    _ = cloudflare;
    _ = operations;
    _ = proxy;
    _ = @import("providers/mistral_test.zig");
    _ = copilot;
    _ = openrouter;
    _ = google;
    _ = @import("providers/multimodal_test.zig");
    _ = responses;
    _ = @import("providers/responses_test.zig");
    _ = @import("providers/anthropic_test.zig");
}
