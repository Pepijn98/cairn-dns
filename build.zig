const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const dns_mod = b.addModule("dns", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .name = "dns",
        .linkage = .static,
        .root_module = dns_mod,
    });
    b.installArtifact(lib);

    const test_step = b.step("test", "Run all unit and loopback integration tests");

    const test_files = [_][]const u8{
        "tests/protocol_tests.zig",
        "tests/srv_tests.zig",
        "tests/server_client_tests.zig",
        "tests/multicast_tests.zig",
    };

    for (test_files) |path| {
        const test_mod = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "dns", .module = dns_mod },
            },
        });
        const unit_tests = b.addTest(.{ .root_module = test_mod });
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }
}
