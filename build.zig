const std = @import("std");
const builtin = @import("builtin");

comptime {
    const required = std.mem.trim(u8, @embedFile(".zigversion"), " \r\n");
    if (!std.mem.eql(u8, builtin.zig_version_string, required))
        @compileError("Rho requires Zig " ++ required ++ "; found " ++ builtin.zig_version_string);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const options = b.addOptions();
    const headless = b.option(bool, "headless", "Exclude the interactive terminal and require a noninteractive mode on dual TTYs") orelse false;
    options.addOption(bool, "headless", headless);
    const header = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/system.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .small or optimize == .fast,
    });
    app.addImport("system", header);
    app.addOptions("features", options);
    app.linkSystemLibrary("curl", .{ .use_pkg_config = .no });
    const exe = b.addExecutable(.{ .name = "rho", .root_module = app });
    b.installArtifact(exe);

    const fixture = b.addExecutable(.{ .name = "rho", .root_module = b.createModule(.{
        .root_source_file = b.path("src/replay_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize == .small or optimize == .fast,
    }) });
    fixture.root_module.addImport("system", header);
    fixture.root_module.addOptions("features", options);
    const install_replay = b.addInstallArtifact(fixture, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    b.step("replay", "Build a separate, offline test CLI at test/rho").dependOn(&install_replay.step);

    const probe = b.addExecutable(.{ .name = "rho-http-test", .root_module = b.createModule(.{
        .root_source_file = b.path("src/http_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    probe.root_module.addImport("system", header);
    probe.root_module.addOptions("features", options);
    probe.root_module.linkSystemLibrary("curl", .{ .use_pkg_config = .no });
    const client = b.addModule("rho_rpc", .{ .root_source_file = b.path("src/rpc_client.zig"), .target = target, .optimize = optimize, .link_libc = true });
    const client_probe = b.addExecutable(.{ .name = "rho-client-test", .root_module = b.createModule(.{ .root_source_file = b.path("tests/client_probe.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    client_probe.root_module.addImport("rho_rpc", client);
    const install_client_probe = b.addInstallArtifact(client_probe, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    b.step("client-probe", "Build the standalone Zig RPC client test driver").dependOn(&install_client_probe.step);
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = app }));
    b.step("unit", "Run Zig unit and failure-injection tests").dependOn(&tests.step);
    const e2e = b.addSystemCommand(&.{ "python3", "-B" });
    e2e.addFileArg(b.path("tests/e2e.py"));
    e2e.addArtifactArg(exe);
    e2e.addArtifactArg(fixture);
    e2e.addArg("--tls-probe");
    e2e.addArtifactArg(probe);
    e2e.addArg("--client-probe");
    e2e.addArtifactArg(client_probe);
    if (headless) e2e.addArg("--headless");
    const test_step = b.step("test", "Run unit, offline replay and loopback process tests");
    test_step.dependOn(&tests.step);
    test_step.dependOn(&e2e.step);
}
