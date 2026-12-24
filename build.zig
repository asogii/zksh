const std = @import("std");

fn createAppModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: anytype,
    strip: bool,
) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols") orelse (optimize != .debug);

    const root_mod = createAppModule(b, target, optimize, strip);
    const exe = b.addExecutable(.{
        .name = "zksh",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run zksh");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = root_mod,
    });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    const kindle_target = b.resolveTargetQuery(
        std.Target.Query.parse(.{
            .arch_os_abi = "arm-linux-musleabi",
            .cpu_features = "generic+v7a",
        }) catch unreachable,
    );
    const kindle_exe = b.addExecutable(.{
        .name = "zksh",
        .root_module = createAppModule(b, kindle_target, .small, true),
    });
    const install_kindle = b.addInstallArtifact(kindle_exe, .{
        .dest_dir = .{ .override = .{ .custom = "kindle/bin" } },
    });
    const kindle_step = b.step("kindle", "Build static ARMv7 soft-float binary for Kindle");
    kindle_step.dependOn(&install_kindle.step);
}
