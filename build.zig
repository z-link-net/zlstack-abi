// zlstack-abi/build.zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 公开模块，供其他 Zig 项目通过 dependency 导入
    _ = b.addModule("zlstack_abi", .{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });

    // 静态库（用于 C/C++ 项目 link；Zig 端用户用 addModule）
    const lib_root = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    const lib = b.addLibrary(.{
        .name = "zlstack_abi",
        .linkage = .static,
        .root_module = lib_root,
    });
    b.installArtifact(lib);

    // 头文件安装
    b.installFile("include/zstack_abi.h", "include/zstack_abi.h");

    // 测试
    const lib_tests = b.addTest(.{
        .root_module = lib_root,
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_lib_tests.step);

    // drift check 集成到 test 中（同一个 module，不走 exe 路径）
    // 这样 zig build test 既跑单元测试也跑 drift check

    // C 端 ABI Metadata smoke test
    const c_metadata_mod = b.createModule(.{
        .root_source_file = b.path("tests/c_abi_metadata.c"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // 链接 zlstack-abi 静态库（获取 zl_abi_version / zl_capabilities 符号）
    c_metadata_mod.linkLibrary(lib);
    const c_metadata_test = b.addTest(.{
        .root_module = c_metadata_mod,
    });
    const run_c_metadata = b.addRunArtifact(c_metadata_test);
    const c_metadata_step = b.step("test-c", "Run C ABI Metadata smoke test");
    c_metadata_step.dependOn(&run_c_metadata.step);
    test_step.dependOn(&run_c_metadata.step);
}
