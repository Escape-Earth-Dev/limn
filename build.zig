const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The library: HTML/CSS logic only (no rendering, no C dependencies).
    const mod = b.addModule("limn", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // The portable font engine (stb_truetype; fonts from bytes).
    const stb_dep = b.dependency("stb", .{});
    const text_mod = textModule(b, target, optimize, mod, stb_dep);

    // Applications depending on Limn (for any target) only need the two
    // modules above: `.harness = false` leaves out the rest.
    const with_harness = b.option(bool, "harness", "Configure the test harness, reference tests and C interface (default: true)") orelse true;
    if (!with_harness) return;

    // The lint gates (docs/linting.md): zig fmt, zlinter and tools/house_rules/.
    const rules_tests = houseRulesTests(b);
    addLintStep(b, rules_tests);

    // --- Test harness: Windows fonts, images (stb_image), PNG output and an
    // interactive GLFW viewer. Not part of the library.
    const stb = b.addTranslateC(.{
        .root_source_file = b.path("harness/stb.h"),
        .target = target,
        .optimize = optimize,
    });
    stb.addIncludePath(stb_dep.path(""));

    const glfw_dep = b.lazyDependency("glfw", .{}) orelse return;
    const glfw = buildGlfw(b, target, optimize, glfw_dep);
    const glfw_c = b.addTranslateC(.{
        .root_source_file = b.path("harness/glfw.h"),
        .target = target,
        .optimize = optimize,
    });
    glfw_c.addIncludePath(glfw_dep.path("include"));

    const harness = b.addExecutable(.{
        .name = "limn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("harness/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "limn", .module = mod },
                .{ .name = "limn_text", .module = text_mod },
                .{ .name = "stb", .module = stb.createModule() },
                .{ .name = "glfw", .module = glfw_c.createModule() },
            },
        }),
    });
    harness.root_module.addCSourceFile(.{ .file = b.path("harness/stb_impl.c"), .flags = &.{"-O2"} });
    harness.root_module.addIncludePath(stb_dep.path(""));
    harness.root_module.linkLibrary(glfw);
    b.installArtifact(harness);

    const run_step = b.step("run", "Run the harness (e.g. zig build run -- view tests/pages/destiny2-inventory.html)");
    const run_cmd = b.addRunArtifact(harness);
    run_cmd.setCwd(b.path("."));
    run_step.dependOn(&run_cmd.step);
    if (b.args) |args| run_cmd.addArgs(args);

    // html5lib-tests tree-construction conformance runner.
    const html5lib = b.addExecutable(.{
        .name = "html5lib-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/html5lib_runner.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "limn", .module = mod },
            },
        }),
    });
    const run_html5lib = b.addRunArtifact(html5lib);
    run_html5lib.setCwd(b.path("."));
    if (b.args) |args| run_html5lib.addArgs(args);
    b.step("html5lib", "Run the html5lib tree-construction tests").dependOn(&run_html5lib.step);

    // Reference tests: DOM, styles, layout and painting of every test page
    // against data recorded from a real browser. Built optimized (it
    // rasterizes every page) unless an optimize mode is given explicitly.
    const rt_optimize: std.builtin.OptimizeMode = if (optimize == .Debug) .ReleaseSafe else optimize;
    const rt_mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = rt_optimize,
    });
    const text_rt = textModule(b, target, rt_optimize, rt_mod, stb_dep);
    const stb_rt = b.addTranslateC(.{
        .root_source_file = b.path("harness/stb.h"),
        .target = target,
        .optimize = rt_optimize,
    });
    stb_rt.addIncludePath(stb_dep.path(""));
    const harness_mod = b.createModule(.{
        .root_source_file = b.path("harness/harness.zig"),
        .target = target,
        .optimize = rt_optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limn", .module = rt_mod },
            .{ .name = "limn_text", .module = text_rt },
            .{ .name = "stb", .module = stb_rt.createModule() },
        },
    });
    harness_mod.addCSourceFile(.{ .file = b.path("harness/stb_impl.c"), .flags = &.{"-O2"} });
    harness_mod.addIncludePath(stb_dep.path(""));
    const reftest = b.addExecutable(.{
        .name = "reftest",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/reftest.zig"),
            .target = target,
            .optimize = rt_optimize,
            .imports = &.{
                .{ .name = "limn", .module = rt_mod },
                .{ .name = "harness", .module = harness_mod },
            },
        }),
    });
    const run_reftest = b.addRunArtifact(reftest);
    run_reftest.setCwd(b.path("."));
    // Inputs live outside the build graph; always re-run.
    run_reftest.has_side_effects = true;
    if (b.args) |args| run_reftest.addArgs(args);
    b.step("reftest", "Compare DOM/styles/layout against browser references (zig build reftest -- [-v] [filter])").dependOn(&run_reftest.step);

    // The C interface (include/limn.h): Limn as a shared library, for
    // applications in other languages. Installed to zig-out/capi (away from
    // the harness's limn.exe and its debug info).
    const clib = b.addLibrary(.{
        .name = "limn",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("capi/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "limn", .module = mod },
                .{ .name = "limn_text", .module = text_mod },
            },
        }),
    });
    const capi_dir: std.Build.InstallDir = .{ .custom = "capi" };
    const lib_step = b.step("lib", "Build the C interface: zig-out/capi (limn.dll / liblimn.so, limn.h)");
    lib_step.dependOn(&b.addInstallArtifact(clib, .{ .dest_dir = .{ .override = capi_dir }, .implib_dir = .{ .override = capi_dir }, .pdb_dir = .{ .override = capi_dir } }).step);
    lib_step.dependOn(&b.addInstallFileWithDir(b.path("include/limn.h"), capi_dir, "limn.h").step);

    // A C program driving a page through the C interface.
    const csmoke = b.addExecutable(.{
        .name = "capi-smoke",
        .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true }),
    });
    csmoke.root_module.addCSourceFile(.{ .file = b.path("tests/capi/smoke.c"), .flags = &.{"-std=c99"} });
    csmoke.root_module.addIncludePath(b.path("include"));
    csmoke.root_module.linkLibrary(clib);
    const run_smoke = b.addRunArtifact(csmoke);
    run_smoke.setCwd(b.path("."));
    b.step("capi-test", "Run the C interface smoke test").dependOn(&run_smoke.step);

    // Unit tests live in tests/ and use only the modules' public API.
    const harness_unit = b.createModule(.{
        .root_source_file = b.path("harness/harness.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limn", .module = mod },
            .{ .name = "limn_text", .module = text_mod },
            .{ .name = "stb", .module = stb.createModule() },
        },
    });
    harness_unit.addCSourceFile(.{ .file = b.path("harness/stb_impl.c"), .flags = &.{"-O2"} });
    harness_unit.addIncludePath(stb_dep.path(""));
    const unit_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "limn", .module = mod },
            .{ .name = "limn_text", .module = text_mod },
            .{ .name = "harness", .module = harness_unit },
        },
    }) });
    const unit_step = b.step("unit", "Run the unit tests alone");
    unit_step.dependOn(&b.addRunArtifact(unit_tests).step);
    unit_step.dependOn(rules_tests);
    const test_step = b.step("test", "Run unit tests and reference tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(rules_tests);
    test_step.dependOn(&run_reftest.step);
}

/// The folders the lint gates check. tools/ holds Node scripts besides tools/house_rules/.
const lint_roots = [_][]const u8{ "src", "text", "capi", "harness", "tools", "tests" };

fn houseRules(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("tools/house_rules/rules.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
}

fn houseRulesTests(b: *std.Build) *std.Build.Step {
    const mod = b.createModule(.{
        .root_source_file = b.path("tests/tools/house_rules_test.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "house_rules", .module = houseRules(b) }},
    });
    return &b.addRunArtifact(b.addTest(.{ .root_module = mod })).step;
}

/// docs/linting.md gives the reasoning behind every rule. The rules are Bionic's.
fn addLintStep(b: *std.Build, rules_tests: *std.Build.Step) void {
    const lint = b.step("lint", "Run every lint gate (fmt, zlinter, house_rules)");

    const fmt = b.addFmt(.{ .paths = &([_][]const u8{"build.zig"} ++ lint_roots), .check = true });
    lint.dependOn(&fmt.step);

    const rules_exe = b.addExecutable(.{
        .name = "house_rules",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/house_rules/main.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "house_rules", .module = houseRules(b) }},
        }),
    });
    lint.dependOn(rules_tests);
    const rules_run = b.addRunArtifact(rules_exe);
    rules_run.addArgs(&lint_roots);
    rules_run.setCwd(b.path("."));
    rules_run.has_side_effects = true;
    lint.dependOn(&rules_run.step);

    // zlinter is lazy: applications depending on Limn never fetch it.
    var builder = (b.lazyImport(@This(), "zlinter") orelse return).builder(b, .{});
    builder.addPaths(.{ .include = &.{ b.path("src/"), b.path("text/"), b.path("capi/"), b.path("harness/"), b.path("tools/"), b.path("tests/"), b.path("build.zig") } });

    builder.addRule(.{ .builtin = .no_swallow_error }, .{
        .detect_catch_unreachable = .@"error",
        .detect_empty_catch = .@"error",
        .detect_empty_else = .@"error",
        .detect_else_unreachable = .@"error",
    });
    builder.addRule(.{ .builtin = .no_orelse_unreachable }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_panic }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_empty_block }, .{
        .if_block = .@"error",
        .for_block = .@"error",
        .while_block = .@"error",
        .catch_block = .@"error",
        .defer_block = .@"error",
        .errdefer_block = .@"error",
        .fn_decl_block = .@"error",
    });
    builder.addRule(.{ .builtin = .no_literal_only_bool_expression }, .{ .severity = .@"error" });

    builder.addRule(.{ .builtin = .no_comment_out_code }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_unused }, .{ .container_declaration = .@"error" });
    builder.addRule(.{ .builtin = .no_deprecated }, .{ .severity = .@"error" });

    builder.addRule(.{ .builtin = .no_undefined }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_hidden_allocations }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .no_global_vars }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .require_errdefer_dealloc }, .{ .severity = .@"error" });

    builder.addRule(.{ .builtin = .max_positional_args }, .{ .severity = .@"error", .max = 6 });
    builder.addRule(.{ .builtin = .require_exhaustive_enum_switch }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .require_labeled_continue }, .{ .severity = .@"error" });
    builder.addRule(.{ .builtin = .switch_case_ordering }, .{ .else_is_last = .@"error" });
    // Minimum name lengths are off: `w`, `fs`, `i`, `x` are idiomatic Zig.
    builder.addRule(.{ .builtin = .function_naming }, .{});
    builder.addRule(.{ .builtin = .field_naming }, .{
        .error_field_min_len = .{ .len = 0, .severity = .off },
        .enum_field_min_len = .{ .len = 0, .severity = .off },
        .struct_field_min_len = .{ .len = 0, .severity = .off },
        .union_field_min_len = .{ .len = 0, .severity = .off },
    });
    builder.addRule(.{ .builtin = .declaration_naming }, .{ .decl_name_min_len = .{ .len = 0, .severity = .off } });
    builder.addRule(.{ .builtin = .file_naming }, .{});

    lint.dependOn(builder.build());
}

/// The limn_text module: the font engine, with stb_truetype compiled in
/// (exported as "limn_text" for the default target and mode).
fn textModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, core: *std.Build.Module, stb_dep: *std.Build.Dependency) *std.Build.Module {
    const tt = b.addTranslateC(.{
        .root_source_file = b.path("text/stbtt.h"),
        .target = target,
        .optimize = optimize,
    });
    tt.addIncludePath(stb_dep.path(""));
    const opts: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("text/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "limn", .module = core },
            .{ .name = "stbtt", .module = tt.createModule() },
        },
    };
    // (The module of the default target and mode is the exported one.)
    const m = if (core == b.modules.get("limn")) b.addModule("limn_text", opts) else b.createModule(opts);
    m.addCSourceFile(.{ .file = b.path("text/stbtt_impl.c"), .flags = &.{"-O2"} });
    m.addIncludePath(stb_dep.path(""));
    return m;
}

/// Builds GLFW from the upstream C sources as a static library.
fn buildGlfw(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    upstream: *std.Build.Dependency,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = "glfw",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const m = lib.root_module;
    m.addIncludePath(upstream.path("include"));

    m.addCSourceFiles(.{
        .root = upstream.path("src"),
        .files = &.{
            "context.c",       "init.c",         "input.c",
            "monitor.c",       "platform.c",     "vulkan.c",
            "window.c",        "egl_context.c",  "osmesa_context.c",
            "null_init.c",     "null_monitor.c", "null_window.c",
            "null_joystick.c",
        },
    });

    if (target.result.os.tag != .windows) {
        std.process.fatal("the harness's GLFW build is only configured for Windows (target: {t})", .{target.result.os.tag});
    }
    m.addCMacro("_GLFW_WIN32", "1");
    m.addCSourceFiles(.{
        .root = upstream.path("src"),
        .files = &.{
            "win32_module.c", "win32_time.c",     "win32_thread.c",
            "win32_init.c",   "win32_joystick.c", "win32_monitor.c",
            "win32_window.c", "wgl_context.c",
        },
    });
    m.linkSystemLibrary("gdi32", .{});
    m.linkSystemLibrary("user32", .{});
    m.linkSystemLibrary("shell32", .{});
    // opengl32.dll is loaded at run time (by GLFW and the viewer).

    return lib;
}
