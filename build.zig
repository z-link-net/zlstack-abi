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
        // Metadata is the C provider's root, so its exported functions are
        // emitted even when no Zig caller references the lib.zig aliases.
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/metadata.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    b.installArtifact(lib);

    // 头文件安装：主契约头 + 清单生成的常量/断言头。
    b.installFile("include/zstack_abi.h", "include/zstack_abi.h");
    b.installFile("include/zstack_abi_contract.h", "include/zstack_abi_contract.h");

    // 测试
    const lib_tests = b.addTest(.{
        .root_module = lib_root,
    });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    const test_step = b.step("test", "Run library tests");

    const style_check = b.addSystemCommand(&.{
        "python3",
        b.pathFromRoot("tools/workspace/check_style.py"),
        "--project",
        "zlstack-abi",
        "--project-dir",
        b.pathFromRoot("."),
    });
    test_step.dependOn(&style_check.step);
    test_step.dependOn(&run_lib_tests.step);

    // Compile an actual C consumer and link the production ABI provider plus a
    // test-only oracle built directly from the Zig type definitions.
    const oracle = b.addLibrary(.{
        .name = "abi_layout_oracle",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_layout_oracle.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const c_probe_step = b.step("test-abi-c", "Compare C and Zig layouts and link ABI provider");
    for ([_]bool{ false, true }) |bad_layout| {
        const c_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
        c_module.addIncludePath(b.path("include"));
        c_module.addCSourceFile(.{
            .file = b.path("tests/abi_layout_probe.c"),
            .flags = if (bad_layout) &.{ "-std=c11", "-Werror", "-DEXPECT_BAD_LAYOUT" } else &.{ "-std=c11", "-Werror" },
        });
        c_module.linkLibrary(lib);
        c_module.linkLibrary(oracle);
        const probe = b.addExecutable(.{
            .name = if (bad_layout) "abi_layout_negative" else "abi_layout_probe",
            .root_module = c_module,
        });
        const run = b.addRunArtifact(probe);
        if (bad_layout) run.expectExitCode(1);
        c_probe_step.dependOn(&run.step);
    }

    // C 端元数据独立测试探针
    const meta_c_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    meta_c_module.addIncludePath(b.path("include"));
    meta_c_module.addCSourceFile(.{
        .file = b.path("tests/c_abi_metadata.c"),
        .flags = &.{ "-std=c11", "-Werror" },
    });
    meta_c_module.linkLibrary(lib);
    const meta_probe = b.addExecutable(.{
        .name = "c_abi_metadata_probe",
        .root_module = meta_c_module,
    });
    const run_meta = b.addRunArtifact(meta_probe);
    c_probe_step.dependOn(&run_meta.step);

    // C 端 drift check 编译期与运行时断言探针
    const drift_c_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    drift_c_module.addIncludePath(b.path("include"));
    drift_c_module.addCSourceFile(.{
        .file = b.path("tests/drift_check.c"),
        .flags = &.{ "-std=c11", "-Werror" },
    });
    const drift_probe = b.addExecutable(.{
        .name = "drift_check_probe",
        .root_module = drift_c_module,
    });
    const run_drift = b.addRunArtifact(drift_probe);
    c_probe_step.dependOn(&run_drift.step);

    // Zig 端 drift check 测试
    const drift_zig_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/drift_check.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    drift_zig_tests.root_module.addImport("zlstack_abi", lib_root);
    const run_drift_zig_tests = b.addRunArtifact(drift_zig_tests);
    test_step.dependOn(&run_drift_zig_tests.step);

    // This command runs a host compiler/linker fixture; do not pretend it
    // validates the selected foreign target.
    if (target.query.isNative()) {
        const missing = b.addSystemCommand(&.{ "python3", b.pathFromRoot("tests/check_missing_provider.py"), b.graph.zig_exe });
        missing.addFileArg(b.path("tests/abi_layout_probe.c"));
        missing.addDirectoryArg(b.path("include"));
        missing.addArtifactArg(lib);
        missing.addArtifactArg(oracle);
        c_probe_step.dependOn(&missing.step);
    }
    test_step.dependOn(c_probe_step);
}
