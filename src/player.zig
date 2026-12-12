//! Player locomotion: head-relative joystick movement + snap turn + steps/slopes/gravity.
//!
//! THERE IS NO BODY AND NO PHYSICS RIG YET. The "player" is one vertical cylinder whose centre is
//! the HEADSET's XZ position and whose base is the floor height. The tracked head and hands are
//! NOT collision-checked (you can still lean your head through a wall in real life).
//!
//! The thing that moves is the "rig": the tracking-space origin. A pose P measured by OpenXR in
//! STAGE space maps to world space as   world = rig_pos + Ry(rig_yaw) * P.
//! Everything in this file is pure Zig (no GPU / OpenXR) and unit tested; see `zig build test`.
const std = @import("std");
const math = @import("math");
const level_mod = @import("level.zig");
const Vec3 = math.Vec3;
const Level = level_mod.Level;

pub const Config = struct {
    move_speed: f32 = 2.5, // m/s at full stick deflection
    deadzone: f32 = 0.15, // radial stick deadzone
    snap_turn_deg: f32 = 30.0,
    snap_threshold: f32 = 0.7, // stick X needed to trigger a snap turn (re-arms below 0.4)
    radius: f32 = 0.25, // collision cylinder radius
    step_height: f32 = level_mod.max_step_height,
    climb_speed: f32 = 3.0, // m/s the rig rises when stepping up (smooths stairs; avoids VR "pops")
    snap_down_speed: f32 = 6.0, // m/s when walking down stairs / ramps while grounded
    gravity: f32 = 9.81,
    max_substep: f32 = 0.08, // metres; prevents tunnelling at any frame rate
};

pub const Input = struct {
    /// Left stick: x = right, y = forward (both -1..1).
    move: [2]f32 = .{ 0, 0 },
    /// Right stick X (-1..1) for snap turning.
    turn: f32 = 0,
    /// Head position in STAGE space (metres); only XZ is used for collision.
    head_stage: Vec3 = .{ 0, 1.6, 0 },
    /// Direction the head is facing in STAGE space (unit, any Y). Movement is relative to it.
    head_forward_stage: Vec3 = .{ 0, 0, -1 },
};

pub const Player = struct {
    cfg: Config = .{},
    /// Rig origin in world space (floor level under the STAGE origin).
    pos: Vec3 = .{ 0, 0, 0 },
    yaw: f32 = 0,
    vy: f32 = 0,
    grounded: bool = true,
    turn_armed: bool = true,

    pub fn init(spawn: Vec3) Player {
        return .{ .pos = spawn };
    }

    pub inline fn rotation(p: *const Player) math.Quat {
        return math.Quat.fromYaw(p.yaw);
    }

    /// Stage-space point -> world space.
    pub fn toWorld(p: *const Player, stage_point: Vec3) Vec3 {
        return p.pos + p.rotation().rotate(stage_point);
    }

    /// World position of the "feet" (collision cylinder centre) for a given head.
    fn bodyXZ(p: *const Player, head_stage: Vec3) [2]f32 {
        const w = p.toWorld(.{ head_stage[0], 0, head_stage[2] });
        return .{ w[0], w[2] };
    }

    pub fn update(p: *Player, dt: f32, in: Input, lvl: *const Level) void {
        // ---- snap turn (about the head so the view does not swing around you) ----
        const tx = in.turn;
        if (p.turn_armed and @abs(tx) > p.cfg.snap_threshold) {
            const angle = -std.math.sign(tx) * std.math.degreesToRadians(p.cfg.snap_turn_deg);
            const head_before = p.toWorld(.{ in.head_stage[0], 0, in.head_stage[2] });
            p.yaw += angle;
            const head_after = p.toWorld(.{ in.head_stage[0], 0, in.head_stage[2] });
            p.pos += head_before - head_after; // keep the head fixed in world space
            p.turn_armed = false;
        } else if (@abs(tx) < 0.4) {
            p.turn_armed = true;
        }

        // ---- desired horizontal velocity (head-relative) ----
        var mx = in.move[0];
        var my = in.move[1];
        const mag = @sqrt(mx * mx + my * my);
        if (mag < p.cfg.deadzone) {
            mx = 0;
            my = 0;
        } else {
            // rescale so the output ramps from 0 at the deadzone edge to 1 at full deflection
            const s = @min((mag - p.cfg.deadzone) / (1.0 - p.cfg.deadzone), 1.0) / mag;
            mx *= s;
            my *= s;
        }
        // head forward in WORLD space, flattened to the ground plane
        const hf = p.rotation().rotate(in.head_forward_stage);
        var f: Vec3 = .{ hf[0], 0, hf[2] };
        if (math.length3(f) < 1e-3) f = .{ 0, 0, -1 } else f = math.normalize3(f);
        const r: Vec3 = .{ -f[2], 0, f[0] }; // right = forward x up  (for -Z forward -> +X)
        const vel = f * math.splat3(my * p.cfg.move_speed) + r * math.splat3(mx * p.cfg.move_speed);
        var dxz: [2]f32 = .{ vel[0] * dt, vel[2] * dt };

        // ---- horizontal move in sub-steps with axis-separated sliding ----
        const dist = @sqrt(dxz[0] * dxz[0] + dxz[1] * dxz[1]);
        const n: usize = @max(1, @as(usize, @intFromFloat(@ceil(dist / p.cfg.max_substep))));
        const fn_: f32 = @floatFromInt(n);
        dxz = .{ dxz[0] / fn_, dxz[1] / fn_ };
        var k: usize = 0;
        while (k < n) : (k += 1) {
            p.tryMove(dxz[0], dxz[1], in.head_stage, lvl);
        }

        // ---- vertical: step up (smoothed), snap down, or fall ----
        const body = p.bodyXZ(in.head_stage);
        const h = lvl.supportHeight(body[0], body[1], p.cfg.radius);
        const feet = p.pos[1];
        if (h > feet and h - feet <= p.cfg.step_height + 1e-4) {
            // stepping up: rise at climb_speed (never overshoot)
            p.pos[1] = @min(h, feet + p.cfg.climb_speed * dt);
            p.vy = 0;
            p.grounded = true;
        } else if (feet - h <= 1e-4) {
            p.pos[1] = h;
            p.vy = 0;
            p.grounded = true;
        } else if (p.grounded and feet - h <= p.cfg.step_height) {
            // walking down stairs / ramps: stick to the ground instead of free-falling
            p.pos[1] = @max(h, feet - p.cfg.snap_down_speed * dt);
            p.vy = 0;
        } else {
            // airborne
            p.grounded = false;
            p.vy -= p.cfg.gravity * dt;
            var ny = feet + p.vy * dt;
            if (ny <= h) {
                ny = h;
                p.vy = 0;
                p.grounded = true;
            }
            p.pos[1] = ny;
        }
    }

    /// Try to translate the rig by (dx, dz); slide along walls by testing each axis on its own.
    fn tryMove(p: *Player, dx: f32, dz: f32, head_stage: Vec3, lvl: *const Level) void {
        if (dx == 0 and dz == 0) return;
        const body = p.bodyXZ(head_stage);
        if (p.canStand(body[0] + dx, body[1] + dz, lvl)) {
            p.pos[0] += dx;
            p.pos[2] += dz;
            return;
        }
        if (dx != 0 and p.canStand(body[0] + dx, body[1], lvl)) p.pos[0] += dx;
        if (dz != 0 and p.canStand(body[0], body[1] + dz, lvl)) p.pos[2] += dz;
    }

    /// Can the cylinder stand at (x,z) given the current feet height? A surface that is more than
    /// `step_height` above the feet is a wall; anything lower is steppable / walk-off-able.
    fn canStand(p: *const Player, x: f32, z: f32, lvl: *const Level) bool {
        // A steep ramp is a wall, but must not be represented as +inf floor height: the vertical
        // update consumes supportHeight and would otherwise move the rig's Y coordinate to infinity.
        if (lvl.overlapsUnwalkableRamp(x, z, p.cfg.radius)) return false;
        const h = lvl.supportHeight(x, z, p.cfg.radius);
        return h - p.pos[1] <= p.cfg.step_height + 1e-4;
    }
};

// ------------------------------------------------------------------------------------------------
const test_level = &level_mod.level;

/// Test helper: run the controller for `secs`, with the head fixed at the stage origin facing -Z.
fn run(p: *Player, secs: f32, move: [2]f32) void {
    const dt: f32 = 1.0 / 72.0;
    var t: f32 = 0;
    while (t < secs) : (t += dt) p.update(dt, .{ .move = move }, test_level);
}

test "walks forward on flat ground at move_speed" {
    var p = Player.init(.{ 20, 0, 20 }); // empty part of the floor
    run(&p, 1.0, .{ 0, 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 20 - 2.5), p.pos[2], 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.pos[1], 1e-6);
}

test "deadzone ignores small stick input" {
    var p = Player.init(.{ 20, 0, 20 });
    run(&p, 1.0, .{ 0.1, 0.1 });
    try std.testing.expectApproxEqAbs(@as(f32, 20), p.pos[2], 1e-4);
}

/// Like `run`, but also returns the highest rig height reached.
fn runMax(p: *Player, secs: f32, move: [2]f32) f32 {
    const dt: f32 = 1.0 / 72.0;
    var t: f32 = 0;
    var m: f32 = p.pos[1];
    while (t < secs) : (t += dt) {
        p.update(dt, .{ .move = move }, test_level);
        m = @max(m, p.pos[1]);
    }
    return m;
}

test "climbs the 0.15 m staircase onto the landing platform" {
    var p = Player.init(.{ -4, 0, -2 });
    run(&p, 3.2, .{ 0, 1 }); // 8 m toward -Z: stairs span z -4..-7.2, platform -7.2..-11.2
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), p.pos[1], 1e-3);
    try std.testing.expect(p.grounded);
}

test "blocked by the 0.6 m ledge, slides along it" {
    var p = Player.init(.{ 0, 0, -2 });
    run(&p, 3.0, .{ 0, 1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.pos[1], 1e-6);
    try std.testing.expect(p.pos[2] > -5 + 0.2); // stopped in front of z = -5 (minus radius)
}

test "step height ladder: 0.2 m ledge is climbed, 0.4 m ledge is a wall" {
    // ledges: 0.2 m at z in [-7.5,-6.5]; 0.4 m at z in [-12.5,-11.5] (x = -8)
    var a = Player.init(.{ -8, 0, -6.0 });
    try std.testing.expect(runMax(&a, 0.6, .{ 0, 1 }) >= 0.19);
    var b = Player.init(.{ -8, 0, -10.6 });
    try std.testing.expect(runMax(&b, 1.5, .{ 0, 1 }) < 0.05);
    try std.testing.expect(b.pos[2] > -11.5); // never got past the wall
}

test "15 degree ramp is climbed, 50 degree ramp is a wall" {
    var p = Player.init(.{ 3, 0, -2 });
    try std.testing.expect(runMax(&p, 3.0, .{ 0, 1 }) > 1.0); // ramp rises 1.07 m, then platform
    var q = Player.init(.{ 9, 0, -2 });
    try std.testing.expect(runMax(&q, 3.0, .{ 0, 1 }) < 0.05);
    try std.testing.expect(q.pos[2] > -4.0); // stopped at the foot of the steep ramp (z = -4 + radius)
    try std.testing.expect(std.math.isFinite(q.pos[1]));
    try std.testing.expectApproxEqAbs(@as(f32, 0), q.pos[1], 1e-6);
    try std.testing.expect(q.grounded);
}

test "falls off the platform edge and lands" {
    var p = Player.init(.{ -4, 1.2, -8.5 }); // on the landing platform
    run(&p, 0.2, .{ 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), p.pos[1], 1e-4);
    // walk off the +x side of the platform (height 1.2 > step height -> free fall)
    var t: f32 = 0;
    while (t < 2.0) : (t += 1.0 / 72.0) p.update(1.0 / 72.0, .{ .move = .{ 1, 0 }, .head_forward_stage = .{ 0, 0, -1 } }, test_level);
    try std.testing.expect(p.pos[1] < 0.2);
}

test "snap turn rotates once per flick and keeps the head fixed" {
    var p = Player.init(.{ 20, 0, 20 });
    const head: Vec3 = .{ 0.3, 1.6, -0.2 };
    const before = p.toWorld(head);
    p.update(0.01, .{ .turn = 1.0, .head_stage = head }, test_level);
    p.update(0.01, .{ .turn = 1.0, .head_stage = head }, test_level); // still held: no second turn
    try std.testing.expectApproxEqAbs(-std.math.degreesToRadians(30.0), p.yaw, 1e-5);
    const after = p.toWorld(head);
    try std.testing.expectApproxEqAbs(before[0], after[0], 1e-5);
    try std.testing.expectApproxEqAbs(before[2], after[2], 1e-5);
    p.update(0.01, .{ .turn = 0 }, test_level);
    p.update(0.01, .{ .turn = -1.0, .head_stage = head }, test_level);
    try std.testing.expectApproxEqAbs(@as(f32, 0), p.yaw, 1e-5);
}

test "movement is relative to where the head faces" {
    var p = Player.init(.{ 20, 0, 20 });
    // head facing +X: pushing stick forward should move +X
    var t: f32 = 0;
    while (t < 1.0) : (t += 1.0 / 72.0) p.update(1.0 / 72.0, .{ .move = .{ 0, 1 }, .head_forward_stage = .{ 1, 0, 0 } }, test_level);
    try std.testing.expect(p.pos[0] > 22.0);
    try std.testing.expectApproxEqAbs(@as(f32, 20), p.pos[2], 0.05);
}
