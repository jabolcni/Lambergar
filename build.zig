const std = @import("std");

// zig build --release=fast
// zig build -Dtarget=x86_64-windows -Dcpu=haswell --release=fast
// zig build -Dtarget=x86_64-windows -Dcpu=raptorlake --release=fast
// zig build -Dtarget=x86_64-windows --release=fast
// zig build -Dtarget=x86_64-linux --release=fast
// Release NNUE builds require x86-64 with AVX2.

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    //const optimize = b.standardOptimizeOption(.{});
    const optimize = std.builtin.OptimizeMode.ReleaseFast;
    //const optimize = .ReleaseSafe;
    const use_tb = true;

    const exe = b.addExecutable(.{
        .name = "lambergar",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = b.option(bool, "strip", "Strip debug information from the engine") orelse false,
        }),
    });
    addCImports(b, exe.root_module, target, optimize);
    const options = b.addOptions();
    options.addOption(bool, "use_tb", use_tb);
    options.addOption(bool, "tuning", b.option(bool, "tuning", "Expose search parameters as UCI options for tuning tools") orelse false);
    exe.root_module.addOptions("config", options);

    if (use_tb) {
        exe.root_module.addCSourceFile(.{
            .file = b.path("src/fathom/tbprobe.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        exe.root_module.addCSourceFile(.{
            .file = b.path("src/fathom/tbshim.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        exe.root_module.addIncludePath(b.path("src/fathom"));
    }

    b.installArtifact(exe);
    const engine_step = b.step("engine", "Build and install the chess engine");
    engine_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

    exe.linkLibC();

    const run_cmd = b.addRunArtifact(exe);

    run_cmd.step.dependOn(b.getInstallStep());

    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    addCImports(b, unit_tests.root_module, target, optimize);
    unit_tests.root_module.addOptions("config", options);
    if (use_tb) {
        unit_tests.root_module.addCSourceFile(.{
            .file = b.path("src/fathom/tbprobe.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        unit_tests.root_module.addCSourceFile(.{
            .file = b.path("src/fathom/tbshim.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        unit_tests.root_module.addIncludePath(b.path("src/fathom"));
    }
    unit_tests.linkLibC();

    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);

    // Bin to BinHCE converter tool
    const bin_converter = b.addExecutable(.{
        .name = "bin_to_binhce",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/bin_to_binhce.zig"),
            .target = target,
            .optimize = std.builtin.OptimizeMode.ReleaseFast,
        }),
    });
    addCImports(b, bin_converter.root_module, target, optimize);
    if (use_tb) {
        bin_converter.root_module.addCSourceFile(.{
            .file = b.path("src/fathom/tbprobe.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        bin_converter.root_module.addCSourceFile(.{
            .file = b.path("src/fathom/tbshim.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        bin_converter.root_module.addIncludePath(b.path("src/fathom"));
    }
    bin_converter.linkLibC();
    b.installArtifact(bin_converter);
    const converter_step = b.step("bin-converter", "Build bin40 to binhce converter");
    converter_step.dependOn(&b.addInstallArtifact(bin_converter, .{}).step);
}

// Zig 0.17 removed the `@cImport` builtin; C headers are now translated via a
// `TranslateC` build step and imported as ordinary modules. This works
// unchanged on 0.15.1/0.16.0 too (`addTranslateC` predates 0.17), so no
// version gating is needed here.
//
// A separate `TranslateC` step is created per consumer (rather than sharing
// one generated module across exe/tests/bin_converter) because sharing hit a
// Zig 0.15.1 cache bug ("failed to check cache: ... file_hash FileNotFound")
// when multiple root modules imported the same generated-file module in one
// `zig build` invocation with an explicit `-Dtarget`/`-Dcpu`. The headers are
// tiny, so re-translating per consumer is essentially free.
fn addCImports(
    b: *std.Build,
    module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    const fathom_c = b.addTranslateC(.{
        .root_source_file = b.path("src/fathom/shim.h"),
        .target = target,
        .optimize = optimize,
    });
    fathom_c.addIncludePath(b.path("src/fathom"));
    module.addImport("c_fathom", fathom_c.createModule());

    // Only translate windows.h when actually targeting Windows. uci.zig's
    // `@import("c_windows")` sits behind a `builtin.os.tag == .windows`
    // comptime branch that Zig skips analyzing entirely on other targets
    // (verified: an unresolved module name in a dead comptime branch is not
    // an error), so non-Windows builds never need this module registered.
    if (target.result.os.tag == .windows) {
        const windows_c = b.addTranslateC(.{
            .root_source_file = b.path("src/win_shim.h"),
            .target = target,
            .optimize = optimize,
        });
        module.addImport("c_windows", windows_c.createModule());
        module.addCSourceFile(.{
            .file = b.path("src/windows_large_pages.c"),
            .flags = &.{"-O3"},
            .language = .c,
        });
        module.linkSystemLibrary("advapi32", .{});
    }
}
