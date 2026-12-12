//! Deferred lighting pass. Reads the G-buffer + depth, rebuilds the world position from depth with
//! the per-eye inverse view-projection, and shades: 1 directional sun, hemisphere ambient, fog, sky.
//! Runs once per eye (viewport/scissor select the eye's half of the wide target).
const std = @import("std");
const gpu = std.spirv;
const t = @import("gpu_types");
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

fn Tex2D() type {
    return @SpirvType(.{ .sampled_image = @SpirvType(.{ .image = .{
        .dim = .@"2d",
        .usage = .{ .sampled = f32 },
        .format = .unknown,
        .arrayed = false,
        .depth = .not_depth,
        .multisampled = false,
        .access = .unknown,
    } }) });
}
const Tex = Tex2D();

extern const pc: t.LightPush addrspace(.push_constant);
const ubo = @extern(*addrspace(.uniform) const t.FrameUbo, .{ .name = "ubo", .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } } });
const g_albedo = @extern(*addrspace(.constant) const Tex, .{ .name = "g_albedo", .decoration = .{ .descriptor = .{ .set = 0, .binding = 1 } } });
const g_normal = @extern(*addrspace(.constant) const Tex, .{ .name = "g_normal", .decoration = .{ .descriptor = .{ .set = 0, .binding = 2 } } });
const g_depth = @extern(*addrspace(.constant) const Tex, .{ .name = "g_depth", .decoration = .{ .descriptor = .{ .set = 0, .binding = 3 } } });
const out_color = @extern(*addrspace(.output) V4, .{ .name = "out_color", .decoration = .{ .location = 0 } });
const out_motion = @extern(*addrspace(.output) V4, .{ .name = "out_motion", .decoration = .{ .location = 1 } });
const out_reactive = @extern(*addrspace(.output) V4, .{ .name = "out_reactive", .decoration = .{ .location = 2 } });

inline fn saturate(x: f32) f32 {
    return @min(@max(x, 0.0), 1.0);
}

// x^72 using repeated squaring; @pow is not available in Zig's SPIR-V backend.
inline fn pow72(x: f32) f32 {
    const x2 = x * x;
    const x4 = x2 * x2;
    const x8 = x4 * x4;
    const x16 = x8 * x8;
    const x32 = x16 * x16;
    const x64 = x32 * x32;
    return x64 * x8;
}
inline fn mix3(a: V3, b: V3, k: f32) V3 {
    return a + (b - a) * @as(V3, @splat(k));
}

/// Narkowicz ACES filmic approximation, per channel.
inline fn aces(x: f32) f32 {
    return saturate((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14));
}

export fn main() callconv(.{ .spirv_fragment = .{} }) void {
    const eye: u32 = @intFromFloat(pc.params[0]);
    const fc = gpu.frag_coord;
    const size = ubo.screen;
    const uv: V2 = .{ fc[0] * size[2], fc[1] * size[3] };
    const depth = gpu.imageSampleImplicitLod(g_depth, uv)[0];

    // NDC inside THIS eye's viewport (left eye = left half of the wide target).
    const eye_w = size[0] * 0.5;
    const ndc_x = (fc[0] - @as(f32, @floatFromInt(eye)) * eye_w) / eye_w * 2.0 - 1.0;
    const ndc_y = fc[1] * size[3] * 2.0 - 1.0;
    const base = eye * 4;
    const clip: V4 = .{ ndc_x, ndc_y, depth, 1.0 };
    const w4 = ubo.inv_vp[base] * @as(V4, @splat(clip[0])) +
        ubo.inv_vp[base + 1] * @as(V4, @splat(clip[1])) +
        ubo.inv_vp[base + 2] * @as(V4, @splat(clip[2])) +
        ubo.inv_vp[base + 3] * @as(V4, @splat(clip[3]));
    const wpos: V3 = .{ w4[0] / w4[3], w4[1] / w4[3], w4[2] / w4[3] };
        const prev_clip = ubo.prev_vp[base] * @as(V4, @splat(wpos[0])) +
            ubo.prev_vp[base + 1] * @as(V4, @splat(wpos[1])) +
            ubo.prev_vp[base + 2] * @as(V4, @splat(wpos[2])) + ubo.prev_vp[base + 3];
        const prev_ndc_x = prev_clip[0] / prev_clip[3];
        const prev_ndc_y = prev_clip[1] / prev_clip[3];
        // UV-space current-to-previous motion. X is halved because the two eyes share a wide image.
        out_motion.* = .{ (prev_ndc_x - ndc_x) * 0.25, (prev_ndc_y - ndc_y) * 0.5, 0, 0 };
    const eye_pos: V3 = .{ ubo.eye_pos[eye][0], ubo.eye_pos[eye][1], ubo.eye_pos[eye][2] };
    const to_p = wpos - eye_pos;
    const dist = @sqrt(to_p[0] * to_p[0] + to_p[1] * to_p[1] + to_p[2] * to_p[2]);
    const dir = to_p / @as(V3, @splat(dist));

    const horizon: V3 = .{ 0.62, 0.70, 0.82 };
    const zenith: V3 = .{ 0.16, 0.30, 0.58 };
    var color: V3 = undefined;
    if (depth >= 1.0) {
        color = mix3(horizon, zenith, saturate(dir[1] * 1.5));
        out_reactive.* = .{ 0, 0, 0, 1 };
    } else {
        const a = gpu.imageSampleImplicitLod(g_albedo, uv);
        const nraw = gpu.imageSampleImplicitLod(g_normal, uv);
        out_reactive.* = .{ nraw[3], 0, 0, 1 };
        const n: V3 = .{ nraw[0] * 2.0 - 1.0, nraw[1] * 2.0 - 1.0, nraw[2] * 2.0 - 1.0 };
        const sun: V3 = .{ ubo.sun_dir[0], ubo.sun_dir[1], ubo.sun_dir[2] };
        const ndl = saturate(n[0] * sun[0] + n[1] * sun[1] + n[2] * sun[2]);
        const hemi = mix3(V3{ 0.10, 0.09, 0.08 }, V3{ 0.30, 0.38, 0.52 }, n[1] * 0.5 + 0.5);
        const sun_c: V3 = .{ ubo.sun_color[0], ubo.sun_color[1], ubo.sun_color[2] };
        const lit = sun_c * @as(V3, @splat(ndl)) + hemi;
        const surf: V3 = .{ a[0] * lit[0], a[1] * lit[1], a[2] * lit[2] };
        // Material specular strength is stored in the albedo attachment's linear alpha.
        // Blinn-Phong is intentionally simple: this is a lighting/material test scene.
        const view_dir = (eye_pos - wpos) / @as(V3, @splat(dist));
        const half_sum = sun + view_dir;
        const half_len = @sqrt(half_sum[0] * half_sum[0] + half_sum[1] * half_sum[1] + half_sum[2] * half_sum[2]);
        const half_dir = half_sum / @as(V3, @splat(@max(half_len, 0.0001)));
        const spec = pow72(saturate(n[0] * half_dir[0] + n[1] * half_dir[1] + n[2] * half_dir[2])) * a[3] * ndl;
        color = surf + sun_c * @as(V3, @splat(spec));
    }
    out_color.* = .{ aces(color[0]), aces(color[1]), aces(color[2]), 1.0 };
}
