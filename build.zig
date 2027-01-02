const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .ReleaseFast });
    const zstd_lib = b.option([]const u8, "zstd-lib", "path to libzstd for cross builds") orelse "";
    const icu_include = b.option([]const u8, "icu-include", "path to ICU headers for cross builds") orelse "/usr/include";
    const icu_lib = b.option([]const u8, "icu-lib", "path to libicu for cross builds") orelse "";

    const support = b.dependency("zhdb_support", .{ .target = target, .optimize = optimize });
    const sql = b.addModule("zhdb-sql", .{
        .root_source_file = b.path("lib/sql/sql.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    sql.addImport("value", support.module("value"));

    const columnar = b.addModule("zhdb-columnar", .{
        .root_source_file = b.path("lib/columnar/columnar.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    columnar.addImport("zhdb-sql", sql);
    inline for (.{ "btree", "jit", "lz4", "value", "workers" }) |name|
        columnar.addImport(name, support.module(name));
    if (zstd_lib.len > 0) columnar.addLibraryPath(.{ .cwd_relative = zstd_lib });
    columnar.linkSystemLibrary("zstd", .{});

    const app = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    app.addImport("zhdb-sql", sql);
    app.addImport("zhdb-columnar", columnar);
    inline for (.{ "btree", "csv", "datetime", "decimal", "geometry", "hex", "jit", "json", "lockmgr", "lz4", "mmap_alloc", "mutex_alloc", "net", "regex", "regex_compiled", "text", "tls", "uuid", "value", "wal", "workers" }) |name|
        app.addImport(name, support.module(name));
    linkPlatformLibs(b, app, target.result.os.tag, icu_include, icu_lib);

    const exe = b.addExecutable(.{ .name = "zhdb", .root_module = app });
    exe.linker_allow_shlib_undefined = true;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run zhdb");
    run_step.dependOn(&run_cmd.step);

    const tests = b.step("test", "Run all unit tests");
    inline for (.{ sql, columnar, app }, .{ "test-sql", "test-columnar", "test-engine" }) |mod, name| {
        const unit = b.addTest(.{ .root_module = mod });
        unit.linker_allow_shlib_undefined = true;
        const step = b.step(name, "Run " ++ name[5..] ++ " unit tests");
        step.dependOn(&b.addRunArtifact(unit).step);
        tests.dependOn(step);
    }
}

/// iconv lives in glibc on Linux and in libiconv/libicucore on macOS. Linking
/// them unconditionally breaks Linux builds (and CI), so only request the
/// platform libraries that actually exist.
fn linkPlatformLibs(b: *std.Build, mod: *std.Build.Module, os: std.Target.Os.Tag, icu_include: []const u8, icu_lib: []const u8) void {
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
