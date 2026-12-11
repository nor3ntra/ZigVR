//! Small, allocation-free linear algebra used by the whole project (CPU side only).
//!
//! CONVENTIONS (read before touching anything; every module relies on them):
//!   * Right-handed world. +X right, +Y up, -Z forward (same as OpenXR).
//!   * `Mat4` is COLUMN-major: `m.c[col][row]`. A vector is transformed as `M * v`.
//!   * Quaternions are Hamilton (x,y,z,w), same layout as `XrQuaternionf`.
//!   * Depth range is Vulkan's [0,1]; clip-space Y points DOWN (see `projectionFov`).
const std = @import("std");

pub const Vec3 = @Vector(3, f32);
pub const Vec4 = @Vector(4, f32);

pub inline fn v3(x: f32, y: f32, z: f32) Vec3 {
    return .{ x, y, z };
}
pub inline fn splat3(s: f32) Vec3 {
    return @splat(s);
}
pub inline fn dot3(a: Vec3, b: Vec3) f32 {
    return @reduce(.Add, a * b);
}
pub inline fn cross(a: Vec3, b: Vec3) Vec3 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
pub inline fn length3(a: Vec3) f32 {
    return @sqrt(dot3(a, a));
}
pub inline fn normalize3(a: Vec3) Vec3 {
    const l = length3(a);
    return if (l > 1e-8) a / splat3(l) else Vec3{ 0, 0, 0 };
}

pub const Quat = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 1,

    pub const identity: Quat = .{};

    pub fn fromAxisAngle(axis: Vec3, angle: f32) Quat {
        const a = normalize3(axis);
        const s = @sin(angle * 0.5);
        return .{ .x = a[0] * s, .y = a[1] * s, .z = a[2] * s, .w = @cos(angle * 0.5) };
    }
    pub fn fromYaw(yaw: f32) Quat {
        return fromAxisAngle(.{ 0, 1, 0 }, yaw);
    }
    /// Hamilton product: apply `b` first, then `a`  (a * b).
    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }
    pub fn rotate(q: Quat, v: Vec3) Vec3 {
        const u: Vec3 = .{ q.x, q.y, q.z };
        const t = splat3(2) * cross(u, v);
        return v + splat3(q.w) * t + cross(u, t);
    }
    pub fn normalized(q: Quat) Quat {
        const l = @sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
        if (l < 1e-8) return identity;
        return .{ .x = q.x / l, .y = q.y / l, .z = q.z / l, .w = q.w / l };
    }
};

pub const Mat4 = struct {
    c: [4]Vec4,

    pub const identity: Mat4 = .{ .c = .{
        .{ 1, 0, 0, 0 },
        .{ 0, 1, 0, 0 },
        .{ 0, 0, 1, 0 },
        .{ 0, 0, 0, 1 },
    } };

    pub inline fn mulVec4(m: Mat4, v: Vec4) Vec4 {
        return m.c[0] * @as(Vec4, @splat(v[0])) + m.c[1] * @as(Vec4, @splat(v[1])) +
            m.c[2] * @as(Vec4, @splat(v[2])) + m.c[3] * @as(Vec4, @splat(v[3]));
    }
    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        return .{ .c = .{ a.mulVec4(b.c[0]), a.mulVec4(b.c[1]), a.mulVec4(b.c[2]), a.mulVec4(b.c[3]) } };
    }
    pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
        const r = m.mulVec4(.{ p[0], p[1], p[2], 1 });
        return .{ r[0], r[1], r[2] };
    }

    /// Rigid transform (rotation + translation) from a pose.
    pub fn fromPose(pos: Vec3, q: Quat) Mat4 {
        const xx = q.x * q.x;
        const yy = q.y * q.y;
        const zz = q.z * q.z;
        const xy = q.x * q.y;
        const xz = q.x * q.z;
        const yz = q.y * q.z;
        const wx = q.w * q.x;
        const wy = q.w * q.y;
        const wz = q.w * q.z;
        return .{ .c = .{
            .{ 1 - 2 * (yy + zz), 2 * (xy + wz), 2 * (xz - wy), 0 },
            .{ 2 * (xy - wz), 1 - 2 * (xx + zz), 2 * (yz + wx), 0 },
            .{ 2 * (xz + wy), 2 * (yz - wx), 1 - 2 * (xx + yy), 0 },
            .{ pos[0], pos[1], pos[2], 1 },
        } };
    }

    /// Inverse of a rigid transform (cheap; no determinant). Used for view matrices.
    pub fn rigidInverse(m: Mat4) Mat4 {
        // Inverse rotation = transpose: its columns are the ROWS of the original rotation.
        const r0: Vec4 = .{ m.c[0][0], m.c[1][0], m.c[2][0], 0 };
        const r1: Vec4 = .{ m.c[0][1], m.c[1][1], m.c[2][1], 0 };
        const r2: Vec4 = .{ m.c[0][2], m.c[1][2], m.c[2][2], 0 };
        const t: Vec3 = .{ m.c[3][0], m.c[3][1], m.c[3][2] };
        // New translation = -R^T t  (component i = -dot(column i of R, t)).
        const nt: Vec4 = .{
            -(m.c[0][0] * t[0] + m.c[0][1] * t[1] + m.c[0][2] * t[2]),
            -(m.c[1][0] * t[0] + m.c[1][1] * t[1] + m.c[1][2] * t[2]),
            -(m.c[2][0] * t[0] + m.c[2][1] * t[1] + m.c[2][2] * t[2]),
            1,
        };
        return .{ .c = .{ r0, r1, r2, nt } };
    }

    /// General 4x4 inverse (cofactor expansion). Used for the inverse view-projection
    /// that the lighting pass needs to rebuild world positions from depth.
    pub fn inverse(mat: Mat4) Mat4 {
        var m: [16]f32 = undefined;
        inline for (0..4) |c| inline for (0..4) |r| {
            m[c * 4 + r] = mat.c[c][r];
        };
        var inv: [16]f32 = undefined;
        inv[0] = m[5] * m[10] * m[15] - m[5] * m[11] * m[14] - m[9] * m[6] * m[15] + m[9] * m[7] * m[14] + m[13] * m[6] * m[11] - m[13] * m[7] * m[10];
        inv[4] = -m[4] * m[10] * m[15] + m[4] * m[11] * m[14] + m[8] * m[6] * m[15] - m[8] * m[7] * m[14] - m[12] * m[6] * m[11] + m[12] * m[7] * m[10];
        inv[8] = m[4] * m[9] * m[15] - m[4] * m[11] * m[13] - m[8] * m[5] * m[15] + m[8] * m[7] * m[13] + m[12] * m[5] * m[11] - m[12] * m[7] * m[9];
        inv[12] = -m[4] * m[9] * m[14] + m[4] * m[10] * m[13] + m[8] * m[5] * m[14] - m[8] * m[6] * m[13] - m[12] * m[5] * m[10] + m[12] * m[6] * m[9];
        inv[1] = -m[1] * m[10] * m[15] + m[1] * m[11] * m[14] + m[9] * m[2] * m[15] - m[9] * m[3] * m[14] - m[13] * m[2] * m[11] + m[13] * m[3] * m[10];
        inv[5] = m[0] * m[10] * m[15] - m[0] * m[11] * m[14] - m[8] * m[2] * m[15] + m[8] * m[3] * m[14] + m[12] * m[2] * m[11] - m[12] * m[3] * m[10];
        inv[9] = -m[0] * m[9] * m[15] + m[0] * m[11] * m[13] + m[8] * m[1] * m[15] - m[8] * m[3] * m[13] - m[12] * m[1] * m[11] + m[12] * m[3] * m[9];
        inv[13] = m[0] * m[9] * m[14] - m[0] * m[10] * m[13] - m[8] * m[1] * m[14] + m[8] * m[2] * m[13] + m[12] * m[1] * m[10] - m[12] * m[2] * m[9];
        inv[2] = m[1] * m[6] * m[15] - m[1] * m[7] * m[14] - m[5] * m[2] * m[15] + m[5] * m[3] * m[14] + m[13] * m[2] * m[7] - m[13] * m[3] * m[6];
        inv[6] = -m[0] * m[6] * m[15] + m[0] * m[7] * m[14] + m[4] * m[2] * m[15] - m[4] * m[3] * m[14] - m[12] * m[2] * m[7] + m[12] * m[3] * m[6];
        inv[10] = m[0] * m[5] * m[15] - m[0] * m[7] * m[13] - m[4] * m[1] * m[15] + m[4] * m[3] * m[13] + m[12] * m[1] * m[7] - m[12] * m[3] * m[5];
        inv[14] = -m[0] * m[5] * m[14] + m[0] * m[6] * m[13] + m[4] * m[1] * m[14] - m[4] * m[2] * m[13] - m[12] * m[1] * m[6] + m[12] * m[2] * m[5];
        inv[3] = -m[1] * m[6] * m[11] + m[1] * m[7] * m[10] + m[5] * m[2] * m[11] - m[5] * m[3] * m[10] - m[9] * m[2] * m[7] + m[9] * m[3] * m[6];
        inv[7] = m[0] * m[6] * m[11] - m[0] * m[7] * m[10] - m[4] * m[2] * m[11] + m[4] * m[3] * m[10] + m[8] * m[2] * m[7] - m[8] * m[3] * m[6];
        inv[11] = -m[0] * m[5] * m[11] + m[0] * m[7] * m[9] + m[4] * m[1] * m[11] - m[4] * m[3] * m[9] - m[8] * m[1] * m[7] + m[8] * m[3] * m[5];
        inv[15] = m[0] * m[5] * m[10] - m[0] * m[6] * m[9] - m[4] * m[1] * m[10] + m[4] * m[2] * m[9] + m[8] * m[1] * m[6] - m[8] * m[2] * m[5];
        const det = m[0] * inv[0] + m[1] * inv[4] + m[2] * inv[8] + m[3] * inv[12];
        const id = if (@abs(det) > 1e-20) 1.0 / det else 0.0;
        var out: Mat4 = undefined;
        inline for (0..4) |c| inline for (0..4) |r| {
            out.c[c][r] = inv[c * 4 + r] * id;
        };
        return out;
    }

    /// Asymmetric-FOV projection for Vulkan (depth 0..1, clip-space Y down), taking the
    /// OpenXR half-angles in radians (left/down negative, right/up positive).
    /// Derived from the Khronos hello_xr `XrMatrix4x4f_CreateProjectionFov` Vulkan path.
    pub fn projectionFov(angle_left: f32, angle_right: f32, angle_up: f32, angle_down: f32, near: f32, far: f32) Mat4 {
        const tl = @tan(angle_left);
        const tr = @tan(angle_right);
        const tu = @tan(angle_up);
        const td = @tan(angle_down);
        const w = tr - tl;
        const h = td - tu; // negative: this is the Vulkan Y flip
        return .{ .c = .{
            .{ 2 / w, 0, 0, 0 },
            .{ 0, 2 / h, 0, 0 },
            .{ (tr + tl) / w, (tu + td) / h, -far / (far - near), -1 },
            .{ 0, 0, -(far * near) / (far - near), 0 },
        } };
    }
};

// ------------------------------------------------------------------------------------------------
test "quat rotate matches matrix" {
    const q = Quat.fromAxisAngle(.{ 0, 1, 0 }, std.math.pi / 2.0);
    const v = q.rotate(.{ 0, 0, -1 });
    // Rotating -Z by +90 deg about +Y (right-handed) gives -X.
    try std.testing.expectApproxEqAbs(@as(f32, -1), v[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), v[2], 1e-5);
    const m = Mat4.fromPose(.{ 1, 2, 3 }, q);
    const p = m.transformPoint(.{ 0, 0, -1 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), p[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2), p[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3 - 0), p[2], 1e-5);
}

test "inverse and rigidInverse" {
    const q = Quat.fromAxisAngle(.{ 1, 2, 3 }, 0.7).normalized();
    const m = Mat4.fromPose(.{ 4, -1, 2 }, q);
    const a = m.mul(m.rigidInverse());
    const b = m.mul(m.inverse());
    inline for (0..4) |c| inline for (0..4) |r| {
        const e: f32 = if (c == r) 1 else 0;
        try std.testing.expectApproxEqAbs(e, a.c[c][r], 1e-5);
        try std.testing.expectApproxEqAbs(e, b.c[c][r], 1e-5);
    };
    const p = Mat4.projectionFov(-0.9, 0.8, 0.85, -0.95, 0.05, 200);
    const pi = p.inverse();
    const id = p.mul(pi);
    inline for (0..4) |c| inline for (0..4) |r| {
        const e: f32 = if (c == r) 1 else 0;
        try std.testing.expectApproxEqAbs(e, id.c[c][r], 1e-4);
    };
}

test "projection: forward point lands inside clip volume, up is up" {
    const p = Mat4.projectionFov(-0.8, 0.8, 0.8, -0.8, 0.1, 100);
    const c = p.mulVec4(.{ 0, 0, -10, 1 });
    try std.testing.expect(c[3] > 0);
    const z = c[2] / c[3];
    try std.testing.expect(z > 0 and z < 1);
    // A point ABOVE the view axis must land at negative NDC y (Vulkan: framebuffer y is down).
    const up = p.mulVec4(.{ 0, 1, -10, 1 });
    try std.testing.expect(up[1] / up[3] < 0);
    const right = p.mulVec4(.{ 1, 0, -10, 1 });
    try std.testing.expect(right[0] / right[3] > 0);
}
