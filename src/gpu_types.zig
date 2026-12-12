//! Data layouts shared byte-for-byte between the CPU (renderer.zig) and the GPU shaders
//! (src/shaders/*.zig). Everything is built from 16-byte `@Vector(4, f32)` members, so the std140
//! (uniform) and push-constant layouts are identical on both sides: every member is 16-byte aligned,
//! arrays have a 16-byte stride, and members follow each other with NO padding.
//!
//! Zig only allows vectors inside `extern struct` on the SPIR-V target (shaders need that so the
//! backend emits Block/Offset decorations), while on the host vectors are only allowed in plain
//! structs. So each struct exists twice, side by side, and the host build asserts every offset.
//! If you change one definition, change its twin, and re-check offsets:
//!     spirv-dis zig-out/shaders/light.frag.spv | grep -E "Offset|ArrayStride"
const builtin = @import("builtin");
pub const Vec4 = @Vector(4, f32);

const is_gpu = builtin.cpu.arch.isSpirV();

const FrameUboHost = struct { vp: [8]Vec4, inv_vp: [8]Vec4, prev_vp: [8]Vec4, eye_pos: [2]Vec4, sun_dir: Vec4, sun_color: Vec4, screen: Vec4 };
const FrameUboGpu = extern struct { vp: [8]Vec4, inv_vp: [8]Vec4, prev_vp: [8]Vec4, eye_pos: [2]Vec4, sun_dir: Vec4, sun_color: Vec4, screen: Vec4 };
const ObjPushHost = struct { m: [3]Vec4, n: [3]Vec4, color: Vec4, params: Vec4 };
const ObjPushGpu = extern struct { m: [3]Vec4, n: [3]Vec4, color: Vec4, params: Vec4 };
const LightPushHost = struct { params: Vec4 };
const LightPushGpu = extern struct { params: Vec4 };

/// Per-frame uniform buffer (set 0, binding 0). Eye `e` uses columns `[4*e .. 4*e+4)`.
pub const FrameUbo = if (is_gpu) FrameUboGpu else FrameUboHost;
//   vp:        view-projection, column-major, 2 eyes
//   inv_vp:    inverse view-projection, 2 eyes
//   prev_vp:   previous frame view-projection (including its temporal jitter), 2 eyes
//   eye_pos:   world-space eye positions (xyz)
//   sun_dir:   xyz = unit vector pointing TOWARDS the sun
//   sun_color: rgb linear radiance
//   screen:    x,y = full (both eyes) target size in px; z,w = reciprocal

/// Push constants for the G-buffer pass: exactly 128 bytes (the Vulkan guaranteed minimum).
pub const ObjPush = if (is_gpu) ObjPushGpu else ObjPushHost;
//   m:      rows of the 3x4 model matrix (world = M * (p,1))
//   n:      rows of the 3x3 normal matrix, w unused (= R * S^-1)
//   color:  linear albedo rgb, a unused
//   params: x = grid pattern flag (>0.5), y = eye index, zw unused

/// Push constants for the lighting pass (first 16 bytes of the same push range).
pub const LightPush = if (is_gpu) LightPushGpu else LightPushHost;
//   params: x = eye index

pub const Vertex = extern struct { pos: [3]f32, nrm: [3]f32 };

comptime {
    if (!is_gpu) {
        if (@sizeOf(ObjPush) != 128 or @offsetOf(ObjPush, "n") != 48 or @offsetOf(ObjPush, "color") != 96 or @offsetOf(ObjPush, "params") != 112)
            @compileError("ObjPush layout changed");
        if (@offsetOf(FrameUbo, "inv_vp") != 128 or @offsetOf(FrameUbo, "prev_vp") != 256 or @offsetOf(FrameUbo, "eye_pos") != 384 or
            @offsetOf(FrameUbo, "sun_dir") != 416 or @offsetOf(FrameUbo, "sun_color") != 432 or
            @offsetOf(FrameUbo, "screen") != 448 or @sizeOf(FrameUbo) != 464)
            @compileError("FrameUbo layout changed");
        if (@sizeOf(LightPush) != 16) @compileError("LightPush layout changed");
    }
}
