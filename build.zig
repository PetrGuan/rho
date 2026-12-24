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
    const mcp = b.addModule("rho_mcp", .{
        .root_source_file = b.path("src/mcp.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mcp.addImport("system", header);
    const sandbox = b.addModule("rho_sandbox", .{
        .root_source_file = b.path("src/sandbox.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sandbox.addImport("system", header);
    const local_models = b.addModule("rho_local_models", .{
        .root_source_file = b.path("src/local_models.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    local_models.addImport("system", header);
    const protocols = b.addModule("rho_protocols", .{
        .root_source_file = b.path("src/provider_protocols.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    protocols.addImport("system", header);
    const accounts = b.addModule("rho_accounts", .{
        .root_source_file = b.path("src/accounts.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    accounts.addImport("system", header);
    const packages = b.addModule("rho_packages", .{
        .root_source_file = b.path("src/packages.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    packages.addImport("system", header);
    // Standalone host module: the macOS CLI and its distribution never link Win32.
    const windows = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const win32 = b.addTranslateC(.{
        .root_source_file = b.path("src/platform/windows_job.h"),
        .target = windows,
        .optimize = optimize,
    }).createModule();
    const windows_shell = b.addModule("rho_windows_shell", .{
        .root_source_file = b.path("src/windows_shell.zig"),
        .target = windows,
        .optimize = optimize,
    });
    windows_shell.addImport("win32", win32);
    const job_unit = b.addTest(.{ .name = "rho-windows-shell", .root_module = windows_shell });
    const install_job = b.addInstallArtifact(job_unit, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    b.step("build-windows-shell", "Cross-compile the Windows x64 PowerShell unit binary without running it").dependOn(&install_job.step);
    const clipboard = b.addModule("rho_clipboard", .{
        .root_source_file = b.path("src/clipboard.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    if (target.result.os.tag == .macos) {
        clipboard.addCSourceFile(.{ .file = b.path("src/platform/clipboard.m"), .flags = &.{"-fobjc-arc"} });
        clipboard.linkFramework("AppKit", .{});
    }
    app.addOptions("features", options);
    app.linkSystemLibrary("curl", .{ .use_pkg_config = .no });
    const exe = b.addExecutable(.{ .name = "rho", .root_module = app });
    b.installArtifact(exe);
    b.installFile("LICENSE", "share/doc/rho/LICENSE");
    b.installFile("THIRD_PARTY_NOTICES", "share/doc/rho/THIRD_PARTY_NOTICES");

    const dist = b.step("dist", "Package the native macOS arm64 ReleaseSmall CLI and its notices");
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64 or !target.query.isNative() or optimize != .small) {
        dist.dependOn(&b.addFail("dist requires native macOS arm64 and -Doptimize=ReleaseSmall").step);
    } else {
        const name = "rho-" ++ @import("src/identity.zig").release ++ "-macos-arm64";
        const root = if (headless) name ++ "-headless" else name;
        const file = b.fmt("{s}.tar.gz", .{root});
        const pack = b.addSystemCommand(&.{ "python3", "-I", "-S", "-B" });
        pack.addFileArg(b.path("scripts/package.py"));
        pack.addArg(root);
        pack.addFileArg(exe.getEmittedBin());
        pack.addFileArg(b.path("LICENSE"));
        pack.addFileArg(b.path("THIRD_PARTY_NOTICES"));
        const archive = pack.addOutputFileArg2(file, .{});
        dist.dependOn(&b.addInstallFile(archive, b.fmt("dist/{s}", .{file})).step);
    }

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
    const catalog_tests = b.addSystemCommand(&.{ "python3", "-B" });
    catalog_tests.addFileArg(b.path("tests/check_catalog.py"));
    for ([_]bool{ false, true }) |testing| {
        const tool = b.addExecutable(.{ .name = if (testing) "rho-catalog-probe" else "rho-catalog", .root_module = b.createModule(.{
            .root_source_file = b.path(if (testing) "src/catalog_probe.zig" else "src/catalog_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .strip = optimize == .small or optimize == .fast,
        }) });
        tool.root_module.addImport("system", header);
        catalog_tests.addArtifactArg(tool);
        if (!testing) {
            const install_catalog = b.addInstallArtifact(tool, .{ .dest_dir = .{ .override = .{ .custom = "tools" } } });
            b.step("catalog", "Build the standalone offline model catalog generator").dependOn(&install_catalog.step);
        }
    }
    const store_probe = b.addExecutable(.{ .name = "rho-store-test", .root_module = b.createModule(.{
        .root_source_file = b.path("src/models_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    store_probe.root_module.addImport("system", header);
    const install_store = b.addInstallArtifact(store_probe, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    b.step("store-probe", "Build the model cache test host").dependOn(&install_store.step);
    const login_probe = b.addExecutable(.{ .name = "rho-login-test", .root_module = b.createModule(.{
        .root_source_file = b.path("src/login_probe.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    login_probe.root_module.addImport("system", header);
    const install_login = b.addInstallArtifact(login_probe, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    b.step("login-probe", "Build the isolated login lifecycle test host").dependOn(&install_login.step);
    const unit = b.addTest(.{ .root_module = app });
    const shell_unit = b.addTest(.{
        .name = "rho-macos-shell",
        .root_module = app,
        .filters = &.{ "platform.child.test.", "platform.process_lifetime.test.", "tools.command_output.test.", "tools.shell.test." },
    });
    const install_shell_unit = b.addInstallArtifact(shell_unit, .{ .dest_dir = .{ .override = .{ .custom = "test" } } });
    const shell_units = b.step("build-shell-units", "Build the separate macOS and Windows shell unit binaries without executing them");
    shell_units.dependOn(&install_shell_unit.step);
    shell_units.dependOn(&install_job.step);
    const clipboard_unit = b.addTest(.{ .root_module = clipboard });
    const build_unit = b.step("build-unit", "Compile the Zig unit binaries without executing them");
    build_unit.dependOn(&unit.step);
    build_unit.dependOn(&clipboard_unit.step);
    const clipboard_tests = b.addRunArtifact(clipboard_unit);
    clipboard_tests.clearEnvironment();
    const tests = b.addRunArtifact(unit);
    // Unit stores have their own temporary paths; never resolve the host's Pi aliases.
    tests.clearEnvironment();
    tests.setEnvironmentVariable("HOME", "/var/empty");
    tests.setEnvironmentVariable("PATH", "/usr/bin:/bin");
    const unit_step = b.step("unit", "Run Zig unit and failure-injection tests");
    unit_step.dependOn(&tests.step);
    unit_step.dependOn(&clipboard_tests.step);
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
    test_step.dependOn(unit_step);
    test_step.dependOn(&e2e.step);
    test_step.dependOn(&catalog_tests.step);
    const store_tests = b.addSystemCommand(&.{ "python3", "-B" });
    store_tests.addFileArg(b.path("tests/check_model_store.py"));
    store_tests.addArtifactArg(store_probe);
    test_step.dependOn(&store_tests.step);
    const login_tests = b.addSystemCommand(&.{ "python3", "-B" });
    login_tests.addFileArg(b.path("tests/check_login.py"));
    login_tests.addArtifactArg(login_probe);
    login_tests.addArtifactArg(exe);
    test_step.dependOn(&login_tests.step);
}
