//! Full-screen triangle for the lighting pass (no vertex buffer).
const std = @import("std");
const gpu = std.spirv;
const V4 = @Vector(4, f32);

export fn main() callconv(.spirv_vertex) void {
    const i = gpu.vertex_index;
    const x: f32 = @floatFromInt((i << 1) & 2);
    const y: f32 = @floatFromInt(i & 2);
    gpu.position_out.* = V4{ x * 2.0 - 1.0, y * 2.0 - 1.0, 0.0, 1.0 };
}
