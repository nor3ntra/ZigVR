// Root of the unit-test module. math.zig is tested separately (it is its own module, see build.zig).
comptime {
    _ = @import("level.zig");
    _ = @import("player.zig");
    _ = @import("meshes.zig");
}
