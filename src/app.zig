//! Glue between "tracked poses + sticks" (from OpenXR or the headless simulator), the player
//! controller and the renderer. Nothing in here knows about OpenXR or Vulkan objects.
const std = @import("std");
const math = @import("math");
const player_mod = @import("player.zig");
const renderer = @import("renderer.zig");
const level_mod = @import("level.zig");

pub const StagePose = struct { pos: math.Vec3, rot: math.Quat };

/// One frame of tracking data, all in STAGE (tracking-space) coordinates.
pub const Tracking = struct {
    eyes: [2]StagePose,
    fov: [2][4]f32, // per eye: left, right, up, down (radians)
    hands: [2]?StagePose, // grip poses; null while untracked
    move: [2]f32 = .{ 0, 0 }, // left stick (x right, y forward)
    turn: f32 = 0, // right stick x
};

pub const App = struct {
    player: player_mod.Player,

    pub fn init() App {
        return .{ .player = player_mod.Player.init(level_mod.level.spawn) };
    }

    /// Advance the simulation by `dt` seconds and produce the scene to draw.
    pub fn step(app: *App, dt: f32, t: *const Tracking) renderer.Scene {
        const head = (t.eyes[0].pos + t.eyes[1].pos) * math.splat3(0.5);
        const fwd = t.eyes[0].rot.rotate(.{ 0, 0, -1 });
        app.player.update(dt, .{
            .move = t.move,
            .turn = t.turn,
            .head_stage = head,
            .head_forward_stage = fwd,
        }, &level_mod.level);

        const q = app.player.rotation();
        var scene: renderer.Scene = undefined;
        for (0..2) |i| {
            scene.eyes[i] = .{
                .pos = app.player.toWorld(t.eyes[i].pos),
                .rot = q.mul(t.eyes[i].rot),
                .fov = t.fov[i],
            };
            scene.hands[i] = if (t.hands[i]) |h| .{
                .pos = app.player.toWorld(h.pos),
                .rot = q.mul(h.rot),
            } else null;
        }
        scene.sun_dir = math.normalize3(.{ 0.4, 0.8, 0.45 });
        return scene;
    }
};
