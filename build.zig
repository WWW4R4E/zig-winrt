const std = @import("std");

/// WinAppSDK version pinned together with the WinMD used by the generator.
/// Consumer packages keep their own identical pin. No generated artifact in
/// this package depends on it at build time — generators receive it as an
/// argument from the consumer's build.zig.
pub const winappsdk_version = "2.6.5.0";

/// Generator front-ends. Host-target executables only: there are deliberately
/// NO run steps here, because input manifests and output paths belong to the
/// consumer package (zigwinui-reactor), not to zigwinrt.
const generators = [_]struct { name: []const u8, src: []const u8 }{
    .{ .name = "zigwinrt-gen", .src = "gen/main.zig" },
    .{ .name = "zigwinrt-gen-graph", .src = "gen/graph_main.zig" },
    .{ .name = "zigwinrt-gen-whitelist-facts", .src = "gen/whitelist_facts.zig" },
    .{ .name = "zigwinrt-gen-check", .src = "gen/check_main.zig" },
    .{ .name = "zigwinrt-gen-guid-probe", .src = "gen/guid_probe.zig" },
    .{ .name = "zigwinrt-gen-method-probe", .src = "gen/method_probe.zig" },
};

/// Every gen/*.zig is registered as its own test module. A root.zig test
/// block cannot import them: ../gen/ is outside the src/-rooted module path
/// (Zig 0.17 rejects "import of file outside module path").
const gen_test_files = [_][]const u8{
    "gen/main.zig",
    "gen/emit.zig",
    "gen/whitelist_facts.zig",
    "gen/whitelist_entry.zig",
    "gen/compressed.zig",
    "gen/name_util.zig",
    "gen/graph_main.zig",
    "gen/winmd_graph.zig",
    "gen/winmd.zig",
    "gen/model.zig",
    "gen/sig.zig",
    "gen/graph_ir.zig",
    "gen/guid_probe.zig",
    "gen/method_probe.zig",
    "gen/check_main.zig",
    "gen/zigwinui_core.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const win32_dep = b.dependency("win32", .{});
    const win32_mod = win32_dep.module("win32");

    // ------------------------------------------------------------- library
    const lib_mod = b.addModule("zig_winrt", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "win32", .module = win32_mod },
        },
    });
    const lib = b.addLibrary(.{
        .name = "zig_winrt",
        .root_module = lib_mod,
    });
    b.installArtifact(lib);

    // ---------------------------------------------------------- generators
    for (generators) |g| {
        const exe = b.addExecutable(.{
            .name = g.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(g.src),
                .target = b.graph.host,
                .optimize = .Debug,
            }),
        });
        b.installArtifact(exe);
    }

    // --------------------------------------------------------------- tests
    const test_step = b.step("test", "Run all zigwinrt tests");
    const lib_tests = b.addTest(.{ .root_module = lib_mod });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    test_step.dependOn(&run_lib_tests.step);

    for (gen_test_files) |src| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = b.graph.host,
                .optimize = .Debug,
            }),
        });
        const run = b.addRunArtifact(t);
        test_step.dependOn(&run.step);
    }
}
