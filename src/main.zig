//! ZigVR entry point.
//!
//!   zigvr                    run in VR through the active OpenXR runtime (VDXR on Windows)
//!   zigvr --headless [opts]  render a screenshot with no headset (see README.md)
const std = @import("std");
const headless = @import("headless.zig");
const xr = @import("xr.zig");

const c = @import("c");

/// Log to stderr AND to `zigvr.log` (next to wherever the exe was started), so that a double-clicked
/// exe on Windows leaves a record even though its console window closes.
pub const std_options: std.Options = .{ .logFn = logFn };

fn logFn(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    _ = scope;
    var buf: [2048]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, @tagName(level) ++ ": " ++ format ++ "\n", args) catch return;
    std.debug.print("{s}", .{line});
    if (c.fopen("zigvr.log", "ab")) |f| {
        _ = c.fwrite(line.ptr, 1, line.len, f);
        _ = c.fclose(f);
    }
}

/// Wraps the real main: on failure prints a plain-English hint and waits for Enter so the window
/// stays readable when the exe was started by double-click.
pub fn main(init: std.process.Init) !u8 {
    std.log.info("ZigVR starting (log also written to zigvr.log)", .{});
    const code = realMain(init) catch |e| {
        std.log.err("ZigVR stopped: {s}", .{@errorName(e)});
        std.log.err("Checklist: 1) Virtual Desktop Streamer running and the headset connected to it", .{});
        std.log.err("           2) Virtual Desktop settings -> General -> 'OpenXR Runtime' set to Virtual Desktop", .{});
        std.log.err("           3) the GPU driver supports Vulkan 1.2", .{});
        pause();
        return 1;
    };
    if (code != 0) pause();
    return code;
}

fn pause() void {
    if (@import("builtin").os.tag != .windows) return;
    std.debug.print("\nPress Enter to close...\n", .{});
    _ = c.getchar();
}

fn realMain(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var ho: headless.Options = .{};
    var is_headless = false;
    var xo: xr.Options = .{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a: []const u8 = args[i];
        if (std.mem.eql(u8, a, "--headless")) {
            is_headless = true;
        } else if (std.mem.eql(u8, a, "--validate")) {
            ho.validate = true;
            xo.validate = true;
        } else if (std.mem.eql(u8, a, "--xr-loader")) {
            xo.use_loader = true;
        } else if (std.mem.eql(u8, a, "--max-frames") and i + 1 < args.len) {
            i += 1;
            xo.max_frames = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--supersample") and i + 1 < args.len) {
            i += 1;
            xo.supersample = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            ho.out_path = args[i];
        } else if (std.mem.eql(u8, a, "--frames") and i + 1 < args.len) {
            i += 1;
            ho.frames = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--size") and i + 1 < args.len) {
            i += 1;
            ho.eye_w = try std.fmt.parseInt(u32, args[i], 10);
            ho.eye_h = ho.eye_w;
        } else if (std.mem.eql(u8, a, "--at") and i + 1 < args.len) {
            i += 1;
            ho.start = try parse3(args[i]);
        } else if (std.mem.eql(u8, a, "--yaw") and i + 1 < args.len) {
            i += 1;
            ho.yaw_deg = try std.fmt.parseFloat(f32, args[i]);
        } else if (std.mem.eql(u8, a, "--move") and i + 1 < args.len) {
            i += 1;
            const v = try parse3(args[i]);
            ho.move = .{ v[0], v[1] };
        } else if (std.mem.eql(u8, a, "--sim") and i + 1 < args.len) {
            i += 1;
            ho.sim_secs = try std.fmt.parseFloat(f32, args[i]);
        } else {
            std.debug.print("unknown argument: {s}\n", .{a});
            return 1;
        }
    }
    if (is_headless) return headless.run(ho);
    return xr.runVr(xo);
}

/// "x,y,z" (y optional-ish: "x,y" is accepted and z = 0).
fn parse3(s: []const u8) ![3]f32 {
    var out: [3]f32 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, s, ',');
    var k: usize = 0;
    while (it.next()) |part| : (k += 1) {
        if (k >= 3) return error.BadVector;
        out[k] = try std.fmt.parseFloat(f32, part);
    }
    return out;
}
