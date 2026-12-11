//! G-buffer vertex shader. Compiled by build.zig to SPIR-V with Zig's own backend
//! (no GLSL / glslc anywhere in this project).
const std = @import("std");
const gpu = std.spirv;
const t = @import("gpu_types");
const V3 = @Vector(3, f32);
const V4 = @Vector(4, f32);

extern const pc: t.ObjPush addrspace(.push_constant);
const ubo = @extern(*addrspace(.uniform) const t.FrameUbo, .{ .name = "ubo", .decoration = .{ .descriptor = .{ .set = 0, .binding = 0 } } });
const in_pos = @extern(*addrspace(.input) const V3, .{ .name = "in_pos", .decoration = .{ .location = 0 } });
const in_nrm = @extern(*addrspace(.input) const V3, .{ .name = "in_nrm", .decoration = .{ .location = 1 } });
const out_wp = @extern(*addrspace(.output) V3, .{ .name = "out_wp", .decoration = .{ .location = 0 } });
const out_wn = @extern(*addrspace(.output) V3, .{ .name = "out_wn", .decoration = .{ .location = 1 } });

inline fn dot4(a: V4, b: V4) f32 {
    return @reduce(.Add, a * b);
}
inline fn dot3v4(a: V4, b: V3) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

export fn main() callconv(.spirv_vertex) void {
    const p = in_pos.*;
    const n = in_nrm.*;
    const p4: V4 = .{ p[0], p[1], p[2], 1.0 };
    const wp: V3 = .{ dot4(pc.m[0], p4), dot4(pc.m[1], p4), dot4(pc.m[2], p4) };
    const wn: V3 = .{ dot3v4(pc.n[0], n), dot3v4(pc.n[1], n), dot3v4(pc.n[2], n) };
    const base: u32 = @as(u32, @intFromFloat(pc.params[1])) * 4;
    const w4: V4 = .{ wp[0], wp[1], wp[2], 1.0 };
    gpu.position_out.* = ubo.vp[base] * @as(V4, @splat(w4[0])) +
        ubo.vp[base + 1] * @as(V4, @splat(w4[1])) +
        ubo.vp[base + 2] * @as(V4, @splat(w4[2])) +
        ubo.vp[base + 3];
    out_wp.* = wp;
    out_wn.* = wn;
}
