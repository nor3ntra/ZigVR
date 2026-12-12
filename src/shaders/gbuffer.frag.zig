//! G-buffer fragment shader: writes albedo (sRGB target) and an encoded world normal.
//! The floor's procedural grid is evaluated here with a distance-based filter width so the
//! lines stay stable in VR (no texture, no mip chain).
const std = @import("std");
const gpu = std.spirv;
const t = @import("gpu_types");
const V2 = @Vector(2, f32);
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

extern const pc: t.ObjPush addrspace(.push_constant);
const in_wp = @extern(*addrspace(.input) const V3, .{ .name = "in_wp", .decoration = .{ .location = 0 } });
const in_wn = @extern(*addrspace(.input) const V3, .{ .name = "in_wn", .decoration = .{ .location = 1 } });
const out_albedo = @extern(*addrspace(.output) V4, .{ .name = "out_albedo", .decoration = .{ .location = 0 } });
const out_normal = @extern(*addrspace(.output) V4, .{ .name = "out_normal", .decoration = .{ .location = 1 } });

inline fn fract(x: f32) f32 {
    return x - @floor(x);
}
inline fn saturate(x: f32) f32 {
    return @min(@max(x, 0.0), 1.0);
}
inline fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    const t01 = saturate((x - e0) / (e1 - e0));
    return t01 * t01 * (3.0 - 2.0 * t01);
}
/// Anti-aliased line coverage for a line every `period` metres, `width` metres wide.
/// `fw` is the approximate size of one pixel in metres at this fragment.
inline fn line(coord: f32, period: f32, width: f32, fw: f32) f32 {
    const c = coord / period;
    const d = @abs(fract(c + 0.5) - 0.5) * period; // metres to nearest line
    const cov = 1.0 - smoothstep(width * 0.5 - fw, width * 0.5 + fw, d);
    // Fade lines out when thinner than a pixel so they do not shimmer.
    return cov * saturate(width / (fw * 2.0));
}

export fn main() callconv(.{ .spirv_fragment = .{} }) void {
    var albedo: V3 = .{ pc.color[0], pc.color[1], pc.color[2] };
    if (pc.params[0] > 0.5) {
        const p = in_wp.*;
        const view_depth = 1.0 / gpu.frag_coord[3];
        const fw = view_depth * 0.0012;
        // lines fade out with distance (kills far-field shimmer)
        const fade = 1.0 - smoothstep(10.0, 38.0, view_depth);
        const minor = @max(line(p[0], 1.0, 0.02, fw), line(p[2], 1.0, 0.02, fw)) * fade;
        const major = @max(line(p[0], 5.0, 0.04, fw), line(p[2], 5.0, 0.04, fw)) * @min(fade * 1.5, 1.0);
        const minor_col: V3 = .{ 0.30, 0.34, 0.40 };
        const major_col: V3 = .{ 0.80, 0.85, 0.95 };
        const mi: V3 = @splat(minor);
        const ma: V3 = @splat(major);
        albedo = albedo + (minor_col - albedo) * mi;
        albedo = albedo + (major_col - albedo) * ma;
    }
    const n = in_wn.*;
    const l = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
    const nn: V3 = n / @as(V3, @splat(l));
    out_albedo.* = .{ albedo[0], albedo[1], albedo[2], pc.params[2] };
    out_normal.* = .{ nn[0] * 0.5 + 0.5, nn[1] * 0.5 + 0.5, nn[2] * 0.5 + 0.5, pc.params[3] };
}
