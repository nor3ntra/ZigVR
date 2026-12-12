//! Fast Approximate Anti-Aliasing post-process. Runs once per eye after deferred lighting.
//! Samples stay clamped to the current eye rectangle so stereo images never bleed across the seam.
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
const final_color = @extern(*addrspace(.constant) const Tex, .{ .name = "final_color", .decoration = .{ .descriptor = .{ .set = 0, .binding = 4 } } });
const out_color = @extern(*addrspace(.output) V4, .{ .name = "out_color", .decoration = .{ .location = 0 } });

inline fn clampUv(uv: V2, lo: V2, hi: V2) V2 {
    return .{
        @min(@max(uv[0], lo[0]), hi[0]),
        @min(@max(uv[1], lo[1]), hi[1]),
    };
}

inline fn sampleRgb(uv: V2, lo: V2, hi: V2) V3 {
    const c = gpu.imageSampleImplicitLod(final_color, clampUv(uv, lo, hi));
    return .{ c[0], c[1], c[2] };
}

inline fn luma(c: V3) f32 {
    return c[0] * 0.299 + c[1] * 0.587 + c[2] * 0.114;
}

export fn main() callconv(.{ .spirv_fragment = .{} }) void {
    const eye: f32 = pc.params[0];
    const size = ubo.screen;
    const px: V2 = .{ size[2], size[3] };
    const eye_w = size[0] * 0.5;
    const eye_left = eye * eye_w;
    // Pixel-centre bounds for this eye, preventing samples from crossing the stereo seam.
    const lo: V2 = .{ (eye_left + 0.5) * size[2], 0.5 * size[3] };
    const hi: V2 = .{ (eye_left + eye_w - 0.5) * size[2], (size[1] - 0.5) * size[3] };
    const fc = gpu.frag_coord;
    const uv: V2 = .{ fc[0] * size[2], fc[1] * size[3] };

    const rgb_m = sampleRgb(uv, lo, hi);
    // FSR has already performed temporal reconstruction; only copy its result to the XR target.
    if (pc.params[1] > 0.5) {
        out_color.* = .{ rgb_m[0], rgb_m[1], rgb_m[2], 1.0 };
        return;
    }
    const rgb_nw = sampleRgb(uv + V2{ -px[0], -px[1] }, lo, hi);
    const rgb_ne = sampleRgb(uv + V2{ px[0], -px[1] }, lo, hi);
    const rgb_sw = sampleRgb(uv + V2{ -px[0], px[1] }, lo, hi);
    const rgb_se = sampleRgb(uv + V2{ px[0], px[1] }, lo, hi);

    const luma_m = luma(rgb_m);
    const luma_nw = luma(rgb_nw);
    const luma_ne = luma(rgb_ne);
    const luma_sw = luma(rgb_sw);
    const luma_se = luma(rgb_se);
    const luma_min = @min(luma_m, @min(@min(luma_nw, luma_ne), @min(luma_sw, luma_se)));
    const luma_max = @max(luma_m, @max(@max(luma_nw, luma_ne), @max(luma_sw, luma_se)));
    const luma_range = luma_max - luma_min;

    // Avoid blurring flat regions; the relative threshold scales with local brightness.
    if (luma_range < @max(0.0312, luma_max * 0.125)) {
        out_color.* = .{ rgb_m[0], rgb_m[1], rgb_m[2], 1.0 };
        return;
    }

    var dir: V2 = .{
        -((luma_nw + luma_ne) - (luma_sw + luma_se)),
        (luma_nw + luma_sw) - (luma_ne + luma_se),
    };
    const dir_reduce = @max((luma_nw + luma_ne + luma_sw + luma_se) * 0.03125, 0.0078125);
    const rcp_dir_min = 1.0 / (@min(@abs(dir[0]), @abs(dir[1])) + dir_reduce);
    dir = .{
        @min(@max(dir[0] * rcp_dir_min, -8.0), 8.0) * px[0],
        @min(@max(dir[1] * rcp_dir_min, -8.0), 8.0) * px[1],
    };

    const rgb_a = (sampleRgb(uv + dir * @as(V2, @splat(1.0 / 3.0 - 0.5)), lo, hi) +
        sampleRgb(uv + dir * @as(V2, @splat(2.0 / 3.0 - 0.5)), lo, hi)) * @as(V3, @splat(0.5));
    const rgb_b = rgb_a * @as(V3, @splat(0.5)) +
        (sampleRgb(uv + dir * @as(V2, @splat(-0.5)), lo, hi) +
        sampleRgb(uv + dir * @as(V2, @splat(0.5)), lo, hi)) * @as(V3, @splat(0.25));
    const luma_b = luma(rgb_b);
    const result = if (luma_b < luma_min or luma_b > luma_max) rgb_a else rgb_b;
    out_color.* = .{ result[0], result[1], result[2], 1.0 };
}
