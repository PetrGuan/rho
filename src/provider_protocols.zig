//! Transport-independent, opt-in codecs. Registering a codec does not enable an endpoint.
pub const message = @import("protocol/message.zig");
pub const responses = @import("providers/responses.zig");
pub const codex = @import("providers/codex.zig");
pub const anthropic = @import("providers/anthropic.zig");
pub const google = @import("providers/google.zig");
pub const bedrock = @import("providers/bedrock.zig");
pub const Cancel = @import("platform.zig").Cancel;
pub const Clock = @import("runtime.zig").Clock;

test {
    _ = google;
    _ = @import("providers/multimodal_test.zig");
    _ = responses;
    _ = @import("providers/responses_test.zig");
    _ = @import("providers/anthropic_test.zig");
}
