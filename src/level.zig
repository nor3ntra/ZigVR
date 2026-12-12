//! The test level: a big grid floor with stairs, a step-height ladder, slopes of 15/30/50 degrees,
//! a tall ledge and some pillars. It is the single source of truth for BOTH collision (player.zig)
//! and rendering (renderer.zig builds draw calls from `boxes` / `ramps`).
//!
//! All data is built at COMPTIME into fixed arrays: no allocation, no parsing, no load time.
//!
//! Collision model (deliberately simple, "no physics rig yet"):
//!   the world is a set of axis-aligned boxes and straight ramps. Each has a walkable TOP surface
//!   `topAt(x,z)`. The player is a vertical cylinder; see player.zig for how tops are used.
const std = @import("std");
const math = @import("math");
const Vec3 = math.Vec3;

pub const max_slope_deg: f32 = 40.0; // steeper ramps are walls
pub const max_step_height: f32 = 0.30; // ledges up to this high are stepped over

pub const Color = [3]f32;

pub const Box = struct {
    min: Vec3,
    max: Vec3,
    color: Color,
    grid: bool = false, // draw the procedural metre grid on this surface
};

/// A straight ramp. Footprint is a `width` x `run` rectangle centred on (x, z); the surface rises
/// from `y0` at the low edge to `y0 + rise` at the high edge, in direction (dx, dz) (unit, axis aligned).
pub const Ramp = struct {
    x: f32,
    z: f32,
    y0: f32,
    dx: f32,
    dz: f32,
    width: f32,
    run: f32,
    rise: f32,
    color: Color,

    pub fn slopeDeg(r: Ramp) f32 {
        return std.math.radiansToDegrees(std.math.atan2(r.rise, r.run));
    }
    pub fn walkable(r: Ramp) bool {
        return r.slopeDeg() <= max_slope_deg;
    }
    /// yaw (about +Y) that turns the unit wedge's +Z axis into (dx, dz).
    pub fn yaw(r: Ramp) f32 {
        return std.math.atan2(r.dx, r.dz);
    }

    /// Whether a point lies inside the ramp's rectangular footprint, independent of walkability.
    pub inline fn containsFootprint(r: Ramp, x: f32, z: f32) bool {
        const u = x - r.x;
        const w = z - r.z;
        const along = u * r.dx + w * r.dz;
        const across = -u * r.dz + w * r.dx;
        return @abs(across) <= r.width * 0.5 and @abs(along) <= r.run * 0.5;
    }
};

pub const Level = struct {
    boxes: [max_boxes]Box = undefined,
    box_count: usize = 0,
    ramps: [max_ramps]Ramp = undefined,
    ramp_count: usize = 0,
    spawn: Vec3 = .{ 0, 0, 0 },

    pub const max_boxes = 64;
    pub const max_ramps = 8;

    pub fn boxSlice(l: *const Level) []const Box {
        return l.boxes[0..l.box_count];
    }
    pub fn rampSlice(l: *const Level) []const Ramp {
        return l.ramps[0..l.ramp_count];
    }

    fn addBox(l: *Level, min: Vec3, max: Vec3, color: Color) void {
        l.boxes[l.box_count] = .{ .min = min, .max = max, .color = color };
        l.box_count += 1;
    }

    /// Highest walkable-or-blocking surface height under the point (x,z), considering only
    /// surfaces whose top is at or below `ceiling`... (see `supportHeight`). Returns -inf if none.
    pub inline fn topOfBox(b: Box, x: f32, z: f32) f32 {
        if (x >= b.min[0] and x <= b.max[0] and z >= b.min[2] and z <= b.max[2]) return b.max[1];
        return -std.math.inf(f32);
    }

    /// Ramp surface height at (x,z); -inf outside or when the ramp is too steep to walk on.
    /// Steep ramps are handled separately by overlapsUnwalkableRamp so they remain walls without
    /// contaminating the vertical floor-height query with +inf.
    pub inline fn topOfRamp(r: Ramp, x: f32, z: f32) f32 {
        const u = x - r.x;
        const w = z - r.z;
        const along = u * r.dx + w * r.dz;
        const across = -u * r.dz + w * r.dx;
        if (@abs(across) > r.width * 0.5 or @abs(along) > r.run * 0.5) return -std.math.inf(f32);
        if (!r.walkable()) return -std.math.inf(f32);
        return r.y0 + r.rise * (along / r.run + 0.5);
    }

    /// Highest surface under a circle of `radius` at (x,z): centre + 8 ring samples.
    /// Bounding-box rejection first, so most surfaces cost 4 compares.
    pub fn supportHeight(l: *const Level, x: f32, z: f32, radius: f32) f32 {
        const ring = comptime blk: {
            var r: [8][2]f32 = undefined;
            for (0..8) |i| {
                const a = @as(f32, @floatFromInt(i)) * (std.math.pi / 4.0);
                r[i] = .{ @cos(a), @sin(a) };
            }
            break :blk r;
        };
        var best: f32 = -std.math.inf(f32);
        for (l.boxSlice()) |b| {
            if (x + radius < b.min[0] or x - radius > b.max[0] or z + radius < b.min[2] or z - radius > b.max[2]) continue;
            best = @max(best, topOfBox(b, x, z));
            inline for (ring) |d| best = @max(best, topOfBox(b, x + d[0] * radius, z + d[1] * radius));
        }
        for (l.rampSlice()) |r| {
            const ext = (r.width + r.run) * 0.5 + radius; // conservative radius around the centre
            if (@abs(x - r.x) > ext or @abs(z - r.z) > ext) continue;
            best = @max(best, topOfRamp(r, x, z));
            inline for (ring) |d| best = @max(best, topOfRamp(r, x + d[0] * radius, z + d[1] * radius));
        }
        return best;
    }

    /// True when the player's sampled cylinder footprint touches any unwalkable ramp.
    /// This keeps steep ramps as horizontal blockers while supportHeight remains a floor query.
    pub fn overlapsUnwalkableRamp(l: *const Level, x: f32, z: f32, radius: f32) bool {
        const ring = comptime blk: {
            var r: [8][2]f32 = undefined;
            for (0..8) |i| {
                const a = @as(f32, @floatFromInt(i)) * (std.math.pi / 4.0);
                r[i] = .{ @cos(a), @sin(a) };
            }
            break :blk r;
        };
        for (l.rampSlice()) |r| {
            if (r.walkable()) continue;
            const ext = (r.width + r.run) * 0.5 + radius;
            if (@abs(x - r.x) > ext or @abs(z - r.z) > ext) continue;
            if (r.containsFootprint(x, z)) return true;
            inline for (ring) |d| {
                if (r.containsFootprint(x + d[0] * radius, z + d[1] * radius)) return true;
            }
        }
        return false;
    }
};

/// Builds the test level at compile time.
pub fn build() Level {
    @setEvalBranchQuota(100_000);
    var l: Level = .{};
    const ground: Color = .{ 0.16, 0.17, 0.19 };
    const stone: Color = .{ 0.55, 0.52, 0.48 };
    const warm: Color = .{ 0.75, 0.42, 0.25 };
    const cool: Color = .{ 0.25, 0.45, 0.75 };
    const danger: Color = .{ 0.80, 0.15, 0.15 };

    // Floor (100 x 100 m, top at y = 0) with the procedural grid.
    l.boxes[0] = .{ .min = .{ -50, -1, -50 }, .max = .{ 50, 0, 50 }, .color = ground, .grid = true };
    l.box_count = 1;

    // 1) Staircase: 8 steps x 0.15 m rise, 0.40 m tread, 2 m wide, climbing toward -Z (x = -4).
    //    Fully walkable. Ends on a 2x2 m platform.
    for (0..8) |i| {
        const f: f32 = @floatFromInt(i);
        const z0 = -4.0 - f * 0.4;
        l.addBox(.{ -5, 0, z0 - 0.4 }, .{ -3, 0.15 * (f + 1), z0 }, stone);
    }
    l.addBox(.{ -5, 0, -9.2 - 2 }, .{ -3, 0.15 * 8, -7.2 }, warm); // landing platform

    // 2) Step-height ladder (x = -8..-7): ledges 0.10 / 0.20 / 0.30 / 0.40 m, spaced along -Z.
    //    The first three can be walked onto, the 0.40 m one is a wall (max_step_height = 0.30).
    const hs = [_]f32{ 0.10, 0.20, 0.30, 0.40 };
    for (hs, 0..) |h, i| {
        const z = -4.0 - @as(f32, @floatFromInt(i)) * 2.5;
        l.addBox(.{ -9, 0, z - 1 }, .{ -7, h, z }, cool);
    }

    // 3) A tall ledge directly in front of the spawn (x = -1..1): 0.60 m, must block you.
    l.addBox(.{ -1, 0, -6 }, .{ 1, 0.6, -5 }, danger);

    // 4) Ramps climbing toward -Z: 15 deg (x=3), 30 deg (x=6), 50 deg = unwalkable wall (x=9).
    const r15 = 4.0;
    const r30 = 3.0;
    const r50 = 2.0;
    l.ramps[0] = .{ .x = 3, .z = -6, .y0 = 0, .dx = 0, .dz = -1, .width = 2, .run = r15, .rise = r15 * @tan(std.math.degreesToRadians(15.0)), .color = stone };
    l.ramps[1] = .{ .x = 6, .z = -5.5, .y0 = 0, .dx = 0, .dz = -1, .width = 2, .run = r30, .rise = r30 * @tan(std.math.degreesToRadians(30.0)), .color = warm };
    l.ramps[2] = .{ .x = 9, .z = -5, .y0 = 0, .dx = 0, .dz = -1, .width = 2, .run = r50, .rise = r50 * @tan(std.math.degreesToRadians(50.0)), .color = danger };
    l.ramp_count = 3;
    // A raised platform at the top of the 15 degree ramp so you can walk off and fall/step down.
    l.addBox(.{ 2, 0, -10 - 2 }, .{ 4, l.ramps[0].rise, -8 }, stone);

    // 5) Reference pillars so motion is easy to perceive.
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const f: f32 = @floatFromInt(i);
        const px = -12.0 + f * 5.0;
        l.addBox(.{ px, 0, 8 }, .{ px + 0.5, 2.5, 8.5 }, if (i % 2 == 0) cool else warm);
    }
    l.spawn = .{ 0, 0, 0 };
    return l;
}

pub const level: Level = build();

test "level builds and has sane contents" {
    try std.testing.expect(level.box_count > 20);
    try std.testing.expect(level.ramp_count == 3);
    try std.testing.expect(level.ramps[0].walkable());
    try std.testing.expect(level.ramps[1].walkable());
    try std.testing.expect(!level.ramps[2].walkable());
    try std.testing.expectApproxEqAbs(@as(f32, 0), level.supportHeight(0, 0, 0.2), 1e-6);
}

test "supportHeight on stairs and ramps" {
    // Third step of the staircase: top = 0.45 m
    const h = level.supportHeight(-4, -4.0 - 2 * 0.4 - 0.2, 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.45), h, 1e-5);
    // Middle of 15 degree ramp: half the rise.
    const r = level.ramps[0];
    const hm = level.supportHeight(r.x, r.z, 0.0);
    try std.testing.expectApproxEqAbs(r.rise * 0.5, hm, 1e-4);
    // Steep ramps are excluded from floor height and exposed as separate blockers.
    try std.testing.expectApproxEqAbs(@as(f32, 0), level.supportHeight(9, -5, 0.1), 1e-6);
    try std.testing.expect(level.overlapsUnwalkableRamp(9, -5, 0.1));
    try std.testing.expect(!level.overlapsUnwalkableRamp(20, -5, 0.1));
}
