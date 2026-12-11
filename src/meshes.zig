//! Unit meshes generated at comptime. Flat-shaded (each face has its own 4 or 3 vertices).
//!   cube : centred at the origin, edge length 1.
//!   wedge: footprint x in [-.5,.5], z in [-.5,.5]; height 0 at z=-.5 rising to 1 at z=+.5; base at y=0.
//! Triangles are counter-clockwise when seen from outside (right-handed world); the pipeline uses
//! VK_FRONT_FACE_COUNTER_CLOCKWISE together with the Y-flipped Vulkan projection (see math.zig).
const std = @import("std");
const gpu = @import("gpu_types");

pub const Vertex = gpu.Vertex;

pub const Mesh = struct { first_index: u32, index_count: u32, vertex_offset: i32 };

pub const Data = struct {
    vertices: [64]Vertex = undefined,
    vertex_count: u32 = 0,
    indices: [128]u16 = undefined,
    index_count: u32 = 0,

    fn quad(d: *Data, a: [3]f32, b: [3]f32, c: [3]f32, e: [3]f32, n: [3]f32) void {
        const base: u16 = @intCast(d.vertex_count);
        for ([_][3]f32{ a, b, c, e }) |p| {
            d.vertices[d.vertex_count] = .{ .pos = p, .nrm = n };
            d.vertex_count += 1;
        }
        for ([_]u16{ 0, 1, 2, 0, 2, 3 }) |i| {
            d.indices[d.index_count] = base + i;
            d.index_count += 1;
        }
    }
    fn tri(d: *Data, a: [3]f32, b: [3]f32, c: [3]f32, n: [3]f32) void {
        const base: u16 = @intCast(d.vertex_count);
        for ([_][3]f32{ a, b, c }) |p| {
            d.vertices[d.vertex_count] = .{ .pos = p, .nrm = n };
            d.vertex_count += 1;
        }
        for ([_]u16{ 0, 1, 2 }) |i| {
            d.indices[d.index_count] = base + i;
            d.index_count += 1;
        }
    }
};

pub const Built = struct { data: Data, cube: Mesh, wedge: Mesh };

pub fn build() Built {
    var d: Data = .{};
    const h = 0.5;
    // ---- cube ----
    d.quad(.{ h, -h, h }, .{ h, -h, -h }, .{ h, h, -h }, .{ h, h, h }, .{ 1, 0, 0 }); // +X
    d.quad(.{ -h, -h, -h }, .{ -h, -h, h }, .{ -h, h, h }, .{ -h, h, -h }, .{ -1, 0, 0 }); // -X
    d.quad(.{ -h, h, h }, .{ h, h, h }, .{ h, h, -h }, .{ -h, h, -h }, .{ 0, 1, 0 }); // +Y
    d.quad(.{ -h, -h, -h }, .{ h, -h, -h }, .{ h, -h, h }, .{ -h, -h, h }, .{ 0, -1, 0 }); // -Y
    d.quad(.{ -h, -h, h }, .{ h, -h, h }, .{ h, h, h }, .{ -h, h, h }, .{ 0, 0, 1 }); // +Z
    d.quad(.{ h, -h, -h }, .{ -h, -h, -h }, .{ -h, h, -h }, .{ h, h, -h }, .{ 0, 0, -1 }); // -Z
    const cube: Mesh = .{ .first_index = 0, .index_count = d.index_count, .vertex_offset = 0 };

    // ---- wedge (indices are relative to its own vertex_offset) ----
    const v0 = d.vertex_count;
    const first_idx = d.index_count;
    // To keep u16 indices local to the mesh we generate then rebase below.
    d.quad(.{ -h, 0, -h }, .{ h, 0, -h }, .{ h, 0, h }, .{ -h, 0, h }, .{ 0, -1, 0 }); // bottom
    d.quad(.{ -h, 0, h }, .{ h, 0, h }, .{ h, 1, h }, .{ -h, 1, h }, .{ 0, 0, 1 }); // back (high end)
    const s = 1.0 / @sqrt(2.0);
    d.quad(.{ -h, 0, -h }, .{ -h, 1, h }, .{ h, 1, h }, .{ h, 0, -h }, .{ 0, s, -s }); // slope
    d.tri(.{ -h, 0, -h }, .{ -h, 0, h }, .{ -h, 1, h }, .{ -1, 0, 0 }); // left side
    d.tri(.{ h, 0, h }, .{ h, 0, -h }, .{ h, 1, h }, .{ 1, 0, 0 }); // right side
    for (first_idx..d.index_count) |k| d.indices[k] -= @intCast(v0);
    const wedge: Mesh = .{ .first_index = first_idx, .index_count = d.index_count - first_idx, .vertex_offset = @intCast(v0) };
    return .{ .data = d, .cube = cube, .wedge = wedge };
}

pub const built: Built = build();

test "mesh sizes and winding (outward-facing)" {
    const b = built;
    try std.testing.expectEqual(@as(u32, 36), b.cube.index_count);
    try std.testing.expectEqual(@as(u32, 24), b.wedge.index_count);
    // Every triangle's geometric normal must agree with its stored vertex normal.
    var i: u32 = 0;
    while (i < b.data.index_count) : (i += 3) {
        const is_wedge = i >= b.wedge.first_index;
        const off: u32 = if (is_wedge) @intCast(b.wedge.vertex_offset) else 0;
        const a = b.data.vertices[off + b.data.indices[i]];
        const bb = b.data.vertices[off + b.data.indices[i + 1]];
        const c = b.data.vertices[off + b.data.indices[i + 2]];
        const e1 = [3]f32{ bb.pos[0] - a.pos[0], bb.pos[1] - a.pos[1], bb.pos[2] - a.pos[2] };
        const e2 = [3]f32{ c.pos[0] - a.pos[0], c.pos[1] - a.pos[1], c.pos[2] - a.pos[2] };
        const n = [3]f32{ e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0] };
        const dotp = n[0] * a.nrm[0] + n[1] * a.nrm[1] + n[2] * a.nrm[2];
        if (dotp <= 0) std.debug.print("bad tri at index {d} (wedge={}) dot={d}\n", .{ i, is_wedge, dotp });
        try std.testing.expect(dotp > 0);
    }
}
