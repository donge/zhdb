const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const zstd_lib = b.option([]const u8, "zstd-lib", "path to libzstd for cross builds") orelse "";
    const icu_include = b.option([]const u8, "icu-include", "path to ICU headers for cross builds") orelse "/usr/include";
    const icu_lib = b.option([]const u8, "icu-lib", "path to libicu for cross builds") orelse "";

    const exe = b.addExecutable(.{
        .name = "zhdb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.link_libc = true;
    exe.linker_allow_shlib_undefined = true;
    linkPlatformLibs(b, exe.root_module, target.result.os.tag, zstd_lib, icu_include, icu_lib);
    const support = b.dependency("zhdb_support", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("btree", support.module("btree"));
    exe.root_module.addImport("lz4", support.module("lz4"));
    exe.root_module.addImport("regex", support.module("regex"));
    exe.root_module.addImport("tls", support.module("tls"));
    exe.root_module.addImport("mutex_alloc", support.module("mutex_alloc"));
    exe.root_module.addImport("geometry", support.module("geometry"));
    exe.root_module.addImport("json", support.module("json"));
    exe.root_module.addImport("net", support.module("net"));
    exe.root_module.addImport("hex", support.module("hex"));
    exe.root_module.addImport("uuid", support.module("uuid"));
    exe.root_module.addImport("csv", support.module("csv"));
    exe.root_module.addImport("datetime", support.module("datetime"));
    exe.root_module.addImport("text", support.module("text"));
    exe.root_module.addImport("decimal", support.module("decimal"));
    exe.root_module.addImport("jit", support.module("jit"));
    exe.root_module.addImport("lockmgr", support.module("lockmgr"));
    exe.root_module.addImport("value", support.module("value"));
    exe.root_module.addImport("mmap_alloc", support.module("mmap_alloc"));

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run zhdb");
    run_step.dependOn(&run_cmd.step);

    const unit = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    unit.root_module.link_libc = true;
    unit.linker_allow_shlib_undefined = true;
    linkPlatformLibs(b, unit.root_module, target.result.os.tag, zstd_lib, icu_include, icu_lib);
    unit.root_module.addImport("btree", support.module("btree"));
    unit.root_module.addImport("lz4", support.module("lz4"));
    unit.root_module.addImport("regex", support.module("regex"));
    unit.root_module.addImport("tls", support.module("tls"));
    unit.root_module.addImport("mutex_alloc", support.module("mutex_alloc"));
    unit.root_module.addImport("geometry", support.module("geometry"));
    unit.root_module.addImport("json", support.module("json"));
    unit.root_module.addImport("net", support.module("net"));
    unit.root_module.addImport("hex", support.module("hex"));
    unit.root_module.addImport("uuid", support.module("uuid"));
    unit.root_module.addImport("csv", support.module("csv"));
    unit.root_module.addImport("datetime", support.module("datetime"));
    unit.root_module.addImport("text", support.module("text"));
    unit.root_module.addImport("decimal", support.module("decimal"));
    unit.root_module.addImport("jit", support.module("jit"));
    unit.root_module.addImport("lockmgr", support.module("lockmgr"));
    unit.root_module.addImport("value", support.module("value"));
    unit.root_module.addImport("mmap_alloc", support.module("mmap_alloc"));

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(unit).step);
}

/// iconv lives in glibc on Linux and in libiconv/libicucore on macOS. Linking
/// them unconditionally breaks Linux builds (and CI), so only request the
/// platform libraries that actually exist.
fn linkPlatformLibs(b: *std.Build, mod: *std.Build.Module, os: std.Target.Os.Tag, zstd_lib: []const u8, icu_include: []const u8, icu_lib: []const u8) void {
    if (os == .macos or os == .linux) {
        if (zstd_lib.len > 0) mod.addLibraryPath(.{ .cwd_relative = zstd_lib });
        mod.linkSystemLibrary("zstd", .{});
    }
    switch (os) {
        .macos, .ios, .tvos, .watchos, .visionos => {
            mod.linkSystemLibrary("iconv", .{});
            mod.linkSystemLibrary("icucore", .{});
        },
        .linux => {
            if (icu_lib.len > 0) mod.addLibraryPath(.{ .cwd_relative = icu_lib });
            mod.linkSystemLibrary("icuuc", .{});
            mod.addCSourceFile(.{
                .file = b.path("src/icu_shim.c"),
                .flags = &.{b.fmt("-I{s}", .{icu_include})},
            });
        },
        else => {},
    }
}
