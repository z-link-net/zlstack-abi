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
        .link_libc = true,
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

    // TODO: C 端 ABI Metadata smoke test 需要适配 Zig 0.16 的 library linking API
    // 当前 Zig 0.16 的 Step.Compile 没有 linkLibrary/addLibraryPath/addSystemLibrary 方法
    // 后续可通过 b.installArtifact 后，使用系统 linker 单独编译 C 测试
}
