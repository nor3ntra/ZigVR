//! `--headless`: renders with the exact same renderer + player code but with no OpenXR and no
//! headset: a simulated head and hands, optional scripted stick input, and a PPM screenshot.
//! This is how the project is verified in CI / on machines without VR (e.g. llvmpipe + validation).
const std = @import("std");
const vk = @import("vk.zig");
const c = vk.c;
const math = @import("math");
const app_mod = @import("app.zig");
const renderer = @import("renderer.zig");

pub const Options = struct {
    out_path: [:0]const u8 = "zigvr_headless.ppm",
    frames: u32 = 1,
    eye_w: u32 = 640,
    eye_h: u32 = 640,
    validate: bool = false,
    start: [3]f32 = .{ 0, 0, 0 }, // rig world position
    yaw_deg: f32 = 0,
    move: [2]f32 = .{ 0, 0 }, // held left-stick input while simulating
    sim_secs: f32 = 0, // simulate this long (at 72 Hz) before the screenshot
    head_height: f32 = 1.7,
};

fn simTracking(o: Options) app_mod.Tracking {
    const ipd: f32 = 0.064;
    const head: math.Vec3 = .{ 0, o.head_height, 0 };
    const half: f32 = 0.9; // ~51.5 degrees each side
    return .{
        .eyes = .{
            .{ .pos = head + math.Vec3{ -ipd * 0.5, 0, 0 }, .rot = math.Quat.identity },
            .{ .pos = head + math.Vec3{ ipd * 0.5, 0, 0 }, .rot = math.Quat.identity },
        },
        .fov = .{ .{ -half, half, half, -half }, .{ -half, half, half, -half } },
        .hands = .{
            .{ .pos = .{ -0.25, o.head_height - 0.45, -0.30 }, .rot = math.Quat.fromAxisAngle(.{ 1, 0, 0 }, -0.5) },
            .{ .pos = .{ 0.25, o.head_height - 0.45, -0.30 }, .rot = math.Quat.fromAxisAngle(.{ 1, 0, 0 }, -0.5) },
        },
        .move = o.move,
    };
}

pub fn run(o: Options) !u8 {
    var ctx = try vk.Context.initHeadless(o.validate);
    defer ctx.deinitHeadless();

    var r = try renderer.Renderer.init(&ctx, o.eye_w, o.eye_h);
    defer r.deinit();

    // Offscreen "swapchain" image + a host buffer for the readback.
    const wide = o.eye_w * 2;
    var target = try vk.createImage(&ctx, wide, o.eye_h, renderer.target_format, c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_TRANSFER_SRC_BIT, c.VK_IMAGE_ASPECT_COLOR_BIT);
    defer vk.destroyImage(&ctx, &target);
    const bytes: u64 = @as(u64, wide) * o.eye_h * 4;
    var rb = try vk.createBuffer(&ctx, bytes, c.VK_BUFFER_USAGE_TRANSFER_DST_BIT, c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, true);
    defer vk.destroyBuffer(&ctx, &rb);
    const ti = try r.addTarget(target.img);

    var app = app_mod.App.init();
    app.player.pos = .{ o.start[0], o.start[1], o.start[2] };
    app.player.yaw = std.math.degreesToRadians(o.yaw_deg);
    const trk = simTracking(o);

    const dt: f32 = 1.0 / 72.0;
    // Simulation warm-up (no rendering) so the screenshot shows where scripted input leads.
    var t: f32 = 0;
    while (t < o.sim_secs) : (t += dt) _ = app.step(dt, &trk);

    var scene = app.step(dt, &trk);
    var i: u32 = 0;
    while (i < @max(o.frames, 1)) : (i += 1) {
        scene = app.step(dt, &trk);
        try r.drawFrame(ti, &scene, if (i + 1 == @max(o.frames, 1)) rb.buf else null);
    }
    r.waitIdle();

    std.debug.print("player pos = ({d:.3}, {d:.3}, {d:.3}) yaw = {d:.1} deg grounded = {}\n", .{
        app.player.pos[0],                                  app.player.pos[1], app.player.pos[2],
        std.math.radiansToDegrees(app.player.yaw), app.player.grounded,
    });

    try writePpm(o.out_path, rb.ptr.?[0..bytes], wide, o.eye_h);
    std.debug.print("wrote {s} ({d}x{d})\n", .{ o.out_path, wide, o.eye_h });
    if (vk.validation_errors != 0) {
        std.debug.print("VALIDATION ERRORS: {d}\n", .{vk.validation_errors});
        return 2;
    }
    return 0;
}

fn writePpm(path: [:0]const u8, rgba: []const u8, w: u32, h: u32) !void {
    const f = c.fopen(path.ptr, "wb") orelse return error.CannotOpenOutput;
    defer _ = c.fclose(f);
    _ = c.fprintf(f, "P6\n%u %u\n255\n", w, h);
    var row: [4096 * 3]u8 = undefined;
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const s = (@as(usize, y) * w + x) * 4;
            row[x * 3 + 0] = rgba[s];
            row[x * 3 + 1] = rgba[s + 1];
            row[x * 3 + 2] = rgba[s + 2];
        }
        _ = c.fwrite(&row, 1, w * 3, f);
    }
}
