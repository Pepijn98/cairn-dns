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

    const stats_demo = b.addExecutable(.{
        .name = "dns-stats",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/stats.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "dns", .module = dns_mod }},
        }),
    });
    const run_stats = b.addRunArtifact(stats_demo);
    if (b.args) |args| run_stats.addArgs(args);
    b.step("stats", "Show DNS client metrics using a loopback resolver").dependOn(&run_stats.step);

    const test_step = b.step("test", "Run all unit and loopback integration tests");

    if (target.result.os.tag == .windows) {
        const windows_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/windows_connect.zig"),
            .target = target,
            .optimize = optimize,
        }) });
        test_step.dependOn(&b.addRunArtifact(windows_tests).step);
    }

    const test_files = [_][]const u8{
        "src/client.zig", // Internal tests can exercise private transport helpers.
        "tests/protocol_tests.zig",
        "tests/srv_tests.zig",
        "tests/client_tests.zig",
        "tests/server_tests.zig",
        "tests/fallback_tests.zig",
        "tests/stats_tests.zig",
        "tests/pool_tests.zig",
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

    const fuzz_step = b.step("fuzz", "Run reproducible DNS parser property tests");
    const options = b.addOptions();
    options.addOption(u64, "seed", b.option(u64, "fuzz-seed", "First DNS case seed") orelse 0);
    options.addOption(usize, "cases", b.option(usize, "fuzz-cases", "Number of generated DNS messages") orelse 256);
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/parser_fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "dns", .module = dns_mod }},
    });
    fuzz_mod.addOptions("fuzz_options", options);
    const parser_tests = b.addRunArtifact(b.addTest(.{ .root_module = fuzz_mod }));
    test_step.dependOn(&parser_tests.step);
    fuzz_step.dependOn(&parser_tests.step);
}
