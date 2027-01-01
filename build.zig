const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zui = b.dependency("z_ui", .{
        .target = target,
        .optimize = optimize,
    }).module("zui");

    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });

    const exe = b.addExecutable(.{ .name = "melocal", .root_module = root });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    b.step("run", "Run melocal").dependOn(&run.step);

    // The tests live in tests/, mirroring src/. They reach the code
    // through the same imports it uses, so a test sees what the rest of
    // the program sees.
    const melocal = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zui", .module = zui }},
    });

    const test_root = b.createModule(.{
        .root_source_file = b.path("tests/all.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zui", .module = zui },
            .{ .name = "melocal", .module = melocal },
        },
    });

    const tests = b.addTest(.{ .root_module = test_root });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
