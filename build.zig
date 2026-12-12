//! ZigVR build script (Zig 0.17.x).
//!
//!   zig build                       -> native ReleaseFast build   (zig-out/bin/zigvr)
//!   zig build -Dtarget=x86_64-windows-gnu   -> the VDXR / Windows build (zig-out/bin/zigvr.exe)
//!   zig build test                  -> unit tests of the pure core (math, level, player)
//!   zig build run -- --headless ... -> run (see README for flags)
//!
//! Shaders are written in Zig and compiled to SPIR-V by the self-hosted SPIR-V backend
//! (`-fno-llvm`); the .spv blobs are embedded into the executable with @embedFile.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Optimised by default (-Doptimize=debug|safe|fast|small to override).
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Optimization mode (default: fast)") orelse .fast;

    // ---- shared plain-Zig modules -------------------------------------------------------------
    const math_mod = b.createModule(.{ .root_source_file = b.path("src/math.zig"), .target = target, .optimize = optimize });
    const gpu_types_native = b.createModule(.{ .root_source_file = b.path("src/gpu_types.zig"), .target = target, .optimize = optimize });

    // ---- shaders (Zig -> SPIR-V 1.5, Vulkan 1.2 environment) ----------------------------------
    const spv_target = b.resolveTargetQuery(.{
        .cpu_arch = .spirv32,
        .os_tag = .vulkan,
        .cpu_model = .{ .explicit = &std.Target.spirv.cpu.vulkan_v1_2 },
        .ofmt = .spirv,
    });
    const gpu_types_spv = b.createModule(.{ .root_source_file = b.path("src/gpu_types.zig"), .target = spv_target, .optimize = .fast });

    const shader_names = [_][]const u8{ "gbuffer.vert", "gbuffer.frag", "light.vert", "light.frag", "fxaa.frag" };
    var shader_paths: [shader_names.len]std.Build.LazyPath = undefined;
    for (shader_names, 0..) |name, i| {
        const m = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/shaders/{s}.zig", .{name})),
            .target = spv_target,
            .optimize = .fast,
            .imports = &.{.{ .name = "gpu_types", .module = gpu_types_spv }},
        });
        const obj = b.addObject(.{ .name = name, .root_module = m, .use_llvm = false });
        shader_paths[i] = obj.getEmittedBin();
    }

    // ---- C headers (Vulkan + OpenXR, vendored in third_party/) --------------------------------
    const tc = b.addTranslateC(.{ .root_source_file = b.path("src/c.h"), .target = target, .optimize = optimize, .link_libc = true });
    tc.addIncludePath(b.path("third_party/include"));
    const c_mod = tc.createModule();

    // ---- executable ---------------------------------------------------------------------------
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = optimize != .debug,
        .imports = &.{
            .{ .name = "c", .module = c_mod },
            .{ .name = "math", .module = math_mod },
            .{ .name = "gpu_types", .module = gpu_types_native },
        },
    });
    for (shader_names, 0..) |name, i| {
        exe_mod.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = shader_paths[i] });
    }
    const exe = b.addExecutable(.{ .name = "zigvr", .root_module = exe_mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run ZigVR (pass args after --)").dependOn(&run.step);

    // ---- unit tests (pure core only: no GPU, no OpenXR needed) --------------------------------
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{ .{ .name = "math", .module = math_mod }, .{ .name = "gpu_types", .module = gpu_types_native } },
    });
    const tests = b.addTest(.{ .root_module = test_mod });
    const math_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/math.zig"), .target = target, .optimize = .safe }) });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    test_step.dependOn(&b.addRunArtifact(math_tests).step);

    // Download AMD's signed Vulkan FSR runtime DLLs (Windows only; explicit because it requires network access).
    const fsr_runtime_step = b.step("fsr-runtime", "Install AMD FSR SDK 2.4.0 Vulkan runtime DLLs into zig-out/bin/amd-fsr-sdk");
    const fsr_runtime_cmd = b.addSystemCommand(&.{
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
    });
    fsr_runtime_cmd.addFileArg(b.path("tools/install_amd_fsr_runtime.ps1"));
    fsr_runtime_step.dependOn(&fsr_runtime_cmd.step);

    // `zig build shaders` compiles only the shaders (fast feedback loop for shader work).
    const shaders_step = b.step("shaders", "Compile shaders to SPIR-V only");
    for (shader_paths, shader_names) |p, n| shaders_step.dependOn(&b.addInstallFileWithDir(p, .prefix, b.fmt("shaders/{s}.spv", .{n})).step);
}
