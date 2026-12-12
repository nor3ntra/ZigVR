//! OpenXR (Khronos) integration, targeting the Virtual Desktop OpenXR runtime (VDXR).
//!
//! DESIGN
//!   * The OpenXR *loader* is NOT required. We do what the loader does ourselves:
//!       1. find the active runtime's manifest   (XR_RUNTIME_JSON env var, Windows registry
//!          HKLM\SOFTWARE\Khronos\OpenXR\1\ActiveRuntime, or the Linux standard locations),
//!       2. read `library_path` from that JSON, load the runtime DLL/.so,
//!       3. call `xrNegotiateLoaderRuntimeInterface` to get the runtime's xrGetInstanceProcAddr.
//!     `--xr-loader` switches to the system loader library instead (openxr_loader.dll /
//!     libopenxr_loader.so.1) in case a runtime ever needs loader features (API layers etc.).
//!   * Graphics: XR_KHR_vulkan_enable2. The runtime picks the physical device and injects the
//!     instance/device extensions it needs (xrCreateVulkanInstanceKHR / xrCreateVulkanDeviceKHR).
//!   * API version requested: 1.0.0. VDXR rejects an instance whose minor version is > 1.
//!   * One swapchain, both eyes side by side (R8G8B8A8_SRGB). The renderer draws into it directly.
//!   * Input: action set "gameplay": left thumbstick (move), right thumbstick (turn),
//!     grip pose for both hands. Suggested bindings: Oculus/Meta Touch, Valve Index, WMR.
//!   * Reference space: STAGE (floor level, origin at the play-area centre). Falls back to LOCAL
//!     with a fixed 1.6 m offset if STAGE is unsupported.
const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vk.zig");
const c = vk.c;
const math = @import("math");
const app_mod = @import("app.zig");
const renderer = @import("renderer.zig");

pub const Options = struct {
    validate: bool = false,
    use_loader: bool = false,
    /// Quit after this many rendered frames (0 = run until the runtime asks us to exit). For tests.
    max_frames: u32 = 0,
    /// Optional render-resolution multiplier on the runtime's recommended size.
    supersample: f32 = 1.0,
};

pub const XrError = error{ Xr, NoRuntime, RuntimeLoadFailed, Unsupported };

// ---- loader negotiation structs (openxr_loader_negotiation.h is not part of the public SDK headers)
const NegotiateLoaderInfo = extern struct {
    struct_type: u32 = 1, // XR_LOADER_INTERFACE_STRUCT_LOADER_INFO
    struct_version: u32 = 1, // XR_LOADER_INFO_STRUCT_VERSION
    struct_size: usize = @sizeOf(NegotiateLoaderInfo),
    min_interface_version: u32 = 1,
    max_interface_version: u32 = 1, // VDXR requires EXACTLY XR_CURRENT_LOADER_API_LAYER_VERSION (1)
    min_api_version: u64 = makeVersion(1, 0, 0),
    max_api_version: u64 = makeVersion(1, 0x3ff, 0xfff),
};
const NegotiateRuntimeRequest = extern struct {
    struct_type: u32 = 3, // XR_LOADER_INTERFACE_STRUCT_RUNTIME_REQUEST
    struct_version: u32 = 1, // XR_RUNTIME_INFO_STRUCT_VERSION
    struct_size: usize = @sizeOf(NegotiateRuntimeRequest),
    runtime_interface_version: u32 = 0,
    runtime_api_version: u64 = 0,
    get_instance_proc_addr: c.PFN_xrGetInstanceProcAddr = null,
};
const NegotiateFn = *const fn (*const NegotiateLoaderInfo, *NegotiateRuntimeRequest) callconv(.c) c.XrResult;

pub fn makeVersion(major: u64, minor: u64, patch: u64) u64 {
    return (major << 48) | (minor << 32) | patch;
}

fn xrCheck(r: c.XrResult, what: []const u8) XrError!void {
    if (r < 0) {
        std.log.err("OpenXR: {s} failed (XrResult {d})", .{ what, r });
        return error.Xr;
    }
}

const Fns = struct {
    GetInstanceProcAddr: c.PFN_xrGetInstanceProcAddr = null,
    EnumerateInstanceExtensionProperties: c.PFN_xrEnumerateInstanceExtensionProperties = null,
    CreateInstance: c.PFN_xrCreateInstance = null,
    DestroyInstance: c.PFN_xrDestroyInstance = null,
    GetInstanceProperties: c.PFN_xrGetInstanceProperties = null,
    GetSystem: c.PFN_xrGetSystem = null,
    GetSystemProperties: c.PFN_xrGetSystemProperties = null,
    EnumerateViewConfigurationViews: c.PFN_xrEnumerateViewConfigurationViews = null,
    GetVulkanGraphicsRequirements2KHR: c.PFN_xrGetVulkanGraphicsRequirements2KHR = null,
    CreateVulkanInstanceKHR: c.PFN_xrCreateVulkanInstanceKHR = null,
    GetVulkanGraphicsDevice2KHR: c.PFN_xrGetVulkanGraphicsDevice2KHR = null,
    CreateVulkanDeviceKHR: c.PFN_xrCreateVulkanDeviceKHR = null,
    CreateSession: c.PFN_xrCreateSession = null,
    DestroySession: c.PFN_xrDestroySession = null,
    BeginSession: c.PFN_xrBeginSession = null,
    EndSession: c.PFN_xrEndSession = null,
    RequestExitSession: c.PFN_xrRequestExitSession = null,
    CreateReferenceSpace: c.PFN_xrCreateReferenceSpace = null,
    CreateActionSpace: c.PFN_xrCreateActionSpace = null,
    DestroySpace: c.PFN_xrDestroySpace = null,
    LocateSpace: c.PFN_xrLocateSpace = null,
    EnumerateSwapchainFormats: c.PFN_xrEnumerateSwapchainFormats = null,
    CreateSwapchain: c.PFN_xrCreateSwapchain = null,
    DestroySwapchain: c.PFN_xrDestroySwapchain = null,
    EnumerateSwapchainImages: c.PFN_xrEnumerateSwapchainImages = null,
    AcquireSwapchainImage: c.PFN_xrAcquireSwapchainImage = null,
    WaitSwapchainImage: c.PFN_xrWaitSwapchainImage = null,
    ReleaseSwapchainImage: c.PFN_xrReleaseSwapchainImage = null,
    WaitFrame: c.PFN_xrWaitFrame = null,
    BeginFrame: c.PFN_xrBeginFrame = null,
    EndFrame: c.PFN_xrEndFrame = null,
    LocateViews: c.PFN_xrLocateViews = null,
    PollEvent: c.PFN_xrPollEvent = null,
    StringToPath: c.PFN_xrStringToPath = null,
    CreateActionSet: c.PFN_xrCreateActionSet = null,
    CreateAction: c.PFN_xrCreateAction = null,
    SuggestInteractionProfileBindings: c.PFN_xrSuggestInteractionProfileBindings = null,
    AttachSessionActionSets: c.PFN_xrAttachSessionActionSets = null,
    SyncActions: c.PFN_xrSyncActions = null,
    GetActionStateVector2f: c.PFN_xrGetActionStateVector2f = null,
};

// ---- platform helpers ---------------------------------------------------------------------------
const win = struct {
    extern "kernel32" fn LoadLibraryExA(name: [*:0]const u8, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "advapi32" fn RegGetValueA(hkey: usize, subkey: [*:0]const u8, value: [*:0]const u8, flags: u32, kind: ?*u32, data: ?*anyopaque, size: *u32) callconv(.winapi) i32;
};

fn sleepMs(ms: u32) void {
    if (vk.is_windows) win.Sleep(ms) else _ = c.usleep(ms * 1000);
}

fn readFile(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const f = c.fopen(path, "rb") orelse return null;
    defer _ = c.fclose(f);
    const n = c.fread(buf.ptr, 1, buf.len - 1, f);
    return buf[0..n];
}

/// Locates the active runtime manifest (.json). Returns a NUL-terminated path in `out`.
fn findRuntimeManifest(out: []u8) ?[:0]const u8 {
    if (c.getenv("XR_RUNTIME_JSON")) |env| {
        const s = std.mem.span(env);
        if (s.len < out.len) {
            @memcpy(out[0..s.len], s);
            out[s.len] = 0;
            return out[0..s.len :0];
        }
    }
    if (vk.is_windows) {
        var size: u32 = @intCast(out.len);
        // HKEY_LOCAL_MACHINE = 0x80000002, RRF_RT_REG_SZ = 2. Resizing is not needed: paths are short.
        const rc = win.RegGetValueA(0x80000002, "SOFTWARE\\Khronos\\OpenXR\\1", "ActiveRuntime", 2, null, out.ptr, &size);
        if (rc == 0 and size > 1) return out[0 .. size - 1 :0];
        return null;
    }
    const candidates = [_][*:0]const u8{
        "/etc/xdg/openxr/1/active_runtime.json",
        "/usr/local/share/openxr/1/active_runtime.json",
        "/usr/share/openxr/1/active_runtime.json",
        "/usr/share/openxr/1/openxr_monado.json",
    };
    for (candidates) |cand| {
        const f = c.fopen(cand, "rb");
        if (f != null) {
            _ = c.fclose(f);
            const s = std.mem.span(cand);
            @memcpy(out[0..s.len], s);
            out[s.len] = 0;
            return out[0..s.len :0];
        }
    }
    return null;
}

/// Extracts `"library_path": "..."` from a runtime manifest without a JSON parser: the manifests are
/// tiny and flat. JSON escapes `\\` and `\/` are undone. Relative paths are resolved against the
/// manifest's directory (this is how VDXR ships: "library_path": "virtualdesktop-openxr.dll").
fn runtimeLibraryPath(manifest: [:0]const u8, out: []u8) ?[:0]const u8 {
    var buf: [16384]u8 = undefined;
    const text = readFile(manifest.ptr, &buf) orelse return null;
    const key = "\"library_path\"";
    const k = std.mem.indexOf(u8, text, key) orelse return null;
    var i = k + key.len;
    while (i < text.len and text[i] != '"') : (i += 1) {}
    i += 1;
    var tmp: [1024]u8 = undefined;
    var n: usize = 0;
    while (i < text.len and text[i] != '"' and n < tmp.len - 1) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1; // \\ -> \   \/ -> /
        }
        tmp[n] = text[i];
        n += 1;
    }
    const lib = tmp[0..n];
    const absolute = (lib.len > 1 and lib[1] == ':') or (lib.len > 0 and (lib[0] == '/' or lib[0] == '\\'));
    var o: usize = 0;
    if (!absolute) {
        // directory of the manifest
        var d = manifest.len;
        while (d > 0 and manifest[d - 1] != '/' and manifest[d - 1] != '\\') : (d -= 1) {}
        if (d + lib.len + 1 > out.len) return null;
        @memcpy(out[0..d], manifest[0..d]);
        o = d;
    }
    if (o + lib.len + 1 > out.len) return null;
    @memcpy(out[o..][0..lib.len], lib);
    out[o + lib.len] = 0;
    return out[0 .. o + lib.len :0];
}

fn loadRuntimeLibrary(path: [*:0]const u8) ?*anyopaque {
    // LOAD_WITH_ALTERED_SEARCH_PATH (0x8): the runtime's own dependent DLLs are found next to it.
    if (vk.is_windows) return win.LoadLibraryExA(path, null, 0x8);
    return vk.openLib(path);
}

/// Returns the runtime's (or the loader's) xrGetInstanceProcAddr.
fn getEntryPoint(use_loader: bool) XrError!c.PFN_xrGetInstanceProcAddr {
    if (use_loader) {
        const names = if (vk.is_windows) [_][*:0]const u8{"openxr_loader.dll"} else [_][*:0]const u8{ "libopenxr_loader.so.1", "libopenxr_loader.so" };
        for (names) |n| {
            if (vk.openLib(n)) |lib| {
                if (vk.libSymbol(lib, "xrGetInstanceProcAddr")) |sym| return @ptrCast(sym);
            }
        }
        std.log.err("--xr-loader: could not load the OpenXR loader library", .{});
        return error.RuntimeLoadFailed;
    }
    var mbuf: [1024]u8 = undefined;
    const manifest0 = findRuntimeManifest(&mbuf) orelse {
        std.log.err("no active OpenXR runtime found (set XR_RUNTIME_JSON, or install/activate VDXR in Virtual Desktop)", .{});
        return error.NoRuntime;
    };
    // Resolve symlinks (Linux: /etc/xdg/openxr/1/active_runtime.json -> /usr/share/...) so a relative
    // library_path is resolved against the REAL manifest directory.
    var real: [4096]u8 = undefined;
    const manifest = if (!vk.is_windows and c.realpath(manifest0.ptr, &real) != null) std.mem.sliceTo(&real, 0) else manifest0;
    std.log.info("OpenXR runtime manifest: {s}", .{manifest});
    var lbuf: [2048]u8 = undefined;
    const libpath = runtimeLibraryPath(@ptrCast(manifest), &lbuf) orelse {
        std.log.err("could not read library_path from the runtime manifest", .{});
        return error.NoRuntime;
    };
    std.log.info("OpenXR runtime library: {s}", .{libpath});
    const lib = loadRuntimeLibrary(libpath.ptr) orelse {
        std.log.err("failed to load the runtime library", .{});
        return error.RuntimeLoadFailed;
    };
    const sym = vk.libSymbol(lib, "xrNegotiateLoaderRuntimeInterface") orelse {
        std.log.err("runtime does not export xrNegotiateLoaderRuntimeInterface", .{});
        return error.RuntimeLoadFailed;
    };
    const negotiate: NegotiateFn = @ptrCast(sym);
    const info: NegotiateLoaderInfo = .{};
    var req: NegotiateRuntimeRequest = .{};
    try xrCheck(negotiate(&info, &req), "xrNegotiateLoaderRuntimeInterface");
    return req.get_instance_proc_addr;
}

fn loadFns(f: *Fns, gipa: c.PFN_xrGetInstanceProcAddr, instance: c.XrInstance) void {
    inline for (@typeInfo(Fns).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "GetInstanceProcAddr")) {
            f.GetInstanceProcAddr = gipa;
        } else {
            var p: c.PFN_xrVoidFunction = null;
            _ = gipa.?(instance, "xr" ++ name, &p);
            @field(f, name) = @ptrCast(p);
        }
    }
}

fn copyStr(dst: []u8, src: []const u8) void {
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
}

fn identityPose() c.XrPosef {
    return .{ .orientation = .{ .x = 0, .y = 0, .z = 0, .w = 1 }, .position = .{ .x = 0, .y = 0, .z = 0 } };
}

fn toStage(p: c.XrPosef, y_offset: f32) app_mod.StagePose {
    return .{
        .pos = .{ p.position.x, p.position.y + y_offset, p.position.z },
        .rot = .{ .x = p.orientation.x, .y = p.orientation.y, .z = p.orientation.z, .w = p.orientation.w },
    };
}

// ---------------------------------------------------------------------------------------------
pub const Xr = struct {
    f: Fns = .{},
    instance: c.XrInstance = null,
    system: c.XrSystemId = 0,
    session: c.XrSession = null,
    stage: c.XrSpace = null,
    stage_y_offset: f32 = 0, // 1.6 when we had to fall back to a LOCAL space
    swapchain: c.XrSwapchain = null,
    eye_w: u32 = 0,
    eye_h: u32 = 0,
    ctx: vk.Context = .{},
    images: [renderer.max_targets]c.VkImage = undefined,
    image_count: u32 = 0,

    action_set: c.XrActionSet = null,
    move_action: c.XrAction = null,
    turn_action: c.XrAction = null,
    pose_action: c.XrAction = null,
    hand_path: [2]c.XrPath = .{ 0, 0 },
    hand_space: [2]c.XrSpace = .{ null, null },

    state: c.XrSessionState = c.XR_SESSION_STATE_UNKNOWN,
    running: bool = false,
    exit_requested: bool = false,

    // last known good tracking (used if a frame's locate fails)
    tracking: app_mod.Tracking = undefined,

    // ---- init -----------------------------------------------------------------------------------
    pub fn init(o: Options) !Xr {
        var x: Xr = .{};
        const gipa = try getEntryPoint(o.use_loader);
        x.f.GetInstanceProcAddr = gipa;
        // Pre-instance functions
        inline for (.{ "EnumerateInstanceExtensionProperties", "CreateInstance" }) |name| {
            var p: c.PFN_xrVoidFunction = null;
            _ = gipa.?(null, "xr" ++ name, &p);
            @field(x.f, name) = @ptrCast(p);
        }
        try x.createInstance();
        try x.getSystem();
        try x.createVulkan(o.validate);
        try x.createSession();
        try x.createActions();
        try x.createSpaces();
        try x.pickResolution(o.supersample);
        return x;
    }

    fn createInstance(x: *Xr) !void {
        // Check the extension we need is offered.
        var n: u32 = 0;
        try xrCheck(x.f.EnumerateInstanceExtensionProperties.?(null, 0, &n, null), "EnumerateInstanceExtensionProperties");
        var props: [128]c.XrExtensionProperties = undefined;
        if (n > props.len) n = props.len;
        for (props[0..n]) |*p| p.* = std.mem.zeroInit(c.XrExtensionProperties, .{ .@"type" = c.XR_TYPE_EXTENSION_PROPERTIES });
        try xrCheck(x.f.EnumerateInstanceExtensionProperties.?(null, n, &n, &props), "EnumerateInstanceExtensionProperties");
        var have = false;
        for (props[0..n]) |p| {
            if (std.mem.eql(u8, std.mem.sliceTo(&p.extensionName, 0), "XR_KHR_vulkan_enable2")) have = true;
        }
        if (!have) {
            std.log.err("runtime does not offer XR_KHR_vulkan_enable2", .{});
            return error.Unsupported;
        }
        const exts = [_][*:0]const u8{"XR_KHR_vulkan_enable2"};
        var ici = std.mem.zeroInit(c.XrInstanceCreateInfo, .{
            .@"type" = c.XR_TYPE_INSTANCE_CREATE_INFO,
            .enabledExtensionCount = 1,
            .enabledExtensionNames = @as([*c]const [*c]const u8, @ptrCast(&exts)),
        });
        copyStr(&ici.applicationInfo.applicationName, "ZigVR");
        copyStr(&ici.applicationInfo.engineName, "none");
        ici.applicationInfo.applicationVersion = 1;
        ici.applicationInfo.apiVersion = makeVersion(1, 0, 0); // VDXR: minor must be <= 1
        try xrCheck(x.f.CreateInstance.?(&ici, &x.instance), "xrCreateInstance");
        loadFns(&x.f, x.f.GetInstanceProcAddr, x.instance);

        var ip = std.mem.zeroInit(c.XrInstanceProperties, .{ .@"type" = c.XR_TYPE_INSTANCE_PROPERTIES });
        if (x.f.GetInstanceProperties.?(x.instance, &ip) >= 0) {
            std.log.info("OpenXR runtime: {s} {d}.{d}.{d}", .{
                std.mem.sliceTo(&ip.runtimeName, 0),
                ip.runtimeVersion >> 48,
                (ip.runtimeVersion >> 32) & 0xffff,
                ip.runtimeVersion & 0xffffffff,
            });
        }
    }

    fn getSystem(x: *Xr) !void {
        var gi = std.mem.zeroInit(c.XrSystemGetInfo, .{ .@"type" = c.XR_TYPE_SYSTEM_GET_INFO, .formFactor = c.XR_FORM_FACTOR_HEAD_MOUNTED_DISPLAY });
        try xrCheck(x.f.GetSystem.?(x.instance, &gi, &x.system), "xrGetSystem (is the headset connected / Virtual Desktop streaming?)");
        var sp = std.mem.zeroInit(c.XrSystemProperties, .{ .@"type" = c.XR_TYPE_SYSTEM_PROPERTIES });
        try xrCheck(x.f.GetSystemProperties.?(x.instance, x.system, &sp), "xrGetSystemProperties");
        std.log.info("OpenXR system: {s}", .{std.mem.sliceTo(&sp.systemName, 0)});
    }

    /// Vulkan instance + device are created BY THE RUNTIME (XR_KHR_vulkan_enable2) so it can add the
    /// extensions and pick the GPU it needs (VDXR: the GPU that encodes the video stream).
    fn createVulkan(x: *Xr, validate: bool) !void {
        var req = std.mem.zeroInit(c.XrGraphicsRequirementsVulkan2KHR, .{ .@"type" = c.XR_TYPE_GRAPHICS_REQUIREMENTS_VULKAN2_KHR });
        try xrCheck(x.f.GetVulkanGraphicsRequirements2KHR.?(x.instance, x.system, &req), "xrGetVulkanGraphicsRequirements2KHR");
        const want = makeVersion(1, 2, 0);
        if (want < req.minApiVersionSupported or (want >> 32) > (req.maxApiVersionSupported >> 32)) {
            std.log.err("runtime Vulkan version range does not include 1.2", .{});
            return error.Unsupported;
        }

        const gipa = try vk.loadVulkanLibrary();
        x.ctx.ifns.GetInstanceProcAddr = gipa;
        x.ctx.ifns.EnumerateInstanceLayerProperties = @ptrCast(gipa.?(null, "vkEnumerateInstanceLayerProperties"));

        var use_validation = false;
        if (validate) {
            var n: u32 = 0;
            _ = x.ctx.ifns.EnumerateInstanceLayerProperties.?(&n, null);
            var lp: [64]c.VkLayerProperties = undefined;
            if (n > lp.len) n = lp.len;
            _ = x.ctx.ifns.EnumerateInstanceLayerProperties.?(&n, &lp);
            for (lp[0..n]) |p| {
                if (std.mem.eql(u8, std.mem.sliceTo(&p.layerName, 0), "VK_LAYER_KHRONOS_validation")) use_validation = true;
            }
        }
        var layers = [_][*:0]const u8{vk.validation_layer};
        var exts = [_][*:0]const u8{vk.debug_utils_ext};
        var app = std.mem.zeroInit(c.VkApplicationInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .pApplicationName = "ZigVR",
            .apiVersion = c.VK_API_VERSION_1_2,
        });
        var dbg = vk.debugMessengerInfo();
        var vici = std.mem.zeroInit(c.VkInstanceCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
            .pNext = if (use_validation) @as(?*const anyopaque, &dbg) else null,
            .pApplicationInfo = &app,
            .enabledLayerCount = if (use_validation) @as(u32, 1) else 0,
            .ppEnabledLayerNames = if (use_validation) @as([*c]const [*c]const u8, @ptrCast(&layers)) else null,
            .enabledExtensionCount = if (use_validation) @as(u32, 1) else 0,
            .ppEnabledExtensionNames = if (use_validation) @as([*c]const [*c]const u8, @ptrCast(&exts)) else null,
        });
        var xici = std.mem.zeroInit(c.XrVulkanInstanceCreateInfoKHR, .{
            .@"type" = c.XR_TYPE_VULKAN_INSTANCE_CREATE_INFO_KHR,
            .systemId = x.system,
            .pfnGetInstanceProcAddr = gipa,
            .vulkanCreateInfo = &vici,
        });
        var vr: c.VkResult = 0;
        try xrCheck(x.f.CreateVulkanInstanceKHR.?(x.instance, &xici, &x.ctx.instance, &vr), "xrCreateVulkanInstanceKHR");
        try vk.check(vr);
        vk.loadInstanceFns(&x.ctx.ifns, gipa, x.ctx.instance);
        if (use_validation) try vk.check(x.ctx.ifns.CreateDebugUtilsMessengerEXT.?(x.ctx.instance, &dbg, null, &x.ctx.messenger));

        var gdi = std.mem.zeroInit(c.XrVulkanGraphicsDeviceGetInfoKHR, .{
            .@"type" = c.XR_TYPE_VULKAN_GRAPHICS_DEVICE_GET_INFO_KHR,
            .systemId = x.system,
            .vulkanInstance = x.ctx.instance,
        });
        try xrCheck(x.f.GetVulkanGraphicsDevice2KHR.?(x.instance, &gdi, &x.ctx.phys), "xrGetVulkanGraphicsDevice2KHR");
        x.ctx.queue_family = vk.Context.findGraphicsQueueFamily(&x.ctx.ifns, x.ctx.phys) orelse return error.Unsupported;

        const prio: f32 = 1.0;
        var qci = std.mem.zeroInit(c.VkDeviceQueueCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = x.ctx.queue_family,
            .queueCount = 1,
            .pQueuePriorities = &prio,
        });
        var vdci = std.mem.zeroInit(c.VkDeviceCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &qci,
        });
        var xdci = std.mem.zeroInit(c.XrVulkanDeviceCreateInfoKHR, .{
            .@"type" = c.XR_TYPE_VULKAN_DEVICE_CREATE_INFO_KHR,
            .systemId = x.system,
            .pfnGetInstanceProcAddr = gipa,
            .vulkanPhysicalDevice = x.ctx.phys,
            .vulkanCreateInfo = &vdci,
        });
        try xrCheck(x.f.CreateVulkanDeviceKHR.?(x.instance, &xdci, &x.ctx.device, &vr), "xrCreateVulkanDeviceKHR");
        try vk.check(vr);
        x.ctx.finishDevice();
    }

    fn createSession(x: *Xr) !void {
        var gb = std.mem.zeroInit(c.XrGraphicsBindingVulkan2KHR, .{
            .@"type" = c.XR_TYPE_GRAPHICS_BINDING_VULKAN2_KHR,
            .instance = x.ctx.instance,
            .physicalDevice = x.ctx.phys,
            .device = x.ctx.device,
            .queueFamilyIndex = x.ctx.queue_family,
            .queueIndex = 0,
        });
        var sci = std.mem.zeroInit(c.XrSessionCreateInfo, .{
            .@"type" = c.XR_TYPE_SESSION_CREATE_INFO,
            .next = &gb,
            .systemId = x.system,
        });
        try xrCheck(x.f.CreateSession.?(x.instance, &sci, &x.session), "xrCreateSession");
    }

    fn path(x: *Xr, s: [*:0]const u8) !c.XrPath {
        var p: c.XrPath = 0;
        try xrCheck(x.f.StringToPath.?(x.instance, s, &p), "xrStringToPath");
        return p;
    }

    fn createActions(x: *Xr) !void {
        x.hand_path[0] = try x.path("/user/hand/left");
        x.hand_path[1] = try x.path("/user/hand/right");

        var asci = std.mem.zeroInit(c.XrActionSetCreateInfo, .{ .@"type" = c.XR_TYPE_ACTION_SET_CREATE_INFO, .priority = 0 });
        copyStr(&asci.actionSetName, "gameplay");
        copyStr(&asci.localizedActionSetName, "Gameplay");
        try xrCheck(x.f.CreateActionSet.?(x.instance, &asci, &x.action_set), "xrCreateActionSet");

        const both = x.hand_path;
        // Both hands are declared as subaction paths on every action so either hand can be queried.
        x.move_action = try x.makeAction("move", "Move", c.XR_ACTION_TYPE_VECTOR2F_INPUT, 2, &both);
        x.turn_action = try x.makeAction("turn", "Turn", c.XR_ACTION_TYPE_VECTOR2F_INPUT, 2, &both);
        x.pose_action = try x.makeAction("hand_pose", "Hand pose", c.XR_ACTION_TYPE_POSE_INPUT, 2, &both);

        // Bindings: LEFT thumbstick = move, RIGHT thumbstick = snap turn, grip pose on both hands.
        // Several profiles are suggested; a runtime only uses the one matching the real controller.
        // (HP Reverb G2 needs XR_EXT_hp_mixed_reality_controller; add it + the profile if wanted.)
        const profiles = [_][*:0]const u8{
            "/interaction_profiles/oculus/touch_controller", // Meta Quest (also what VDXR reports)
            "/interaction_profiles/valve/index_controller",
            "/interaction_profiles/microsoft/motion_controller",
        };
        for (profiles) |prof| {
            var b: [4]c.XrActionSuggestedBinding = .{
                .{ .action = x.move_action, .binding = try x.path("/user/hand/left/input/thumbstick") },
                .{ .action = x.turn_action, .binding = try x.path("/user/hand/right/input/thumbstick") },
                .{ .action = x.pose_action, .binding = try x.path("/user/hand/left/input/grip/pose") },
                .{ .action = x.pose_action, .binding = try x.path("/user/hand/right/input/grip/pose") },
            };
            var sb = std.mem.zeroInit(c.XrInteractionProfileSuggestedBinding, .{
                .@"type" = c.XR_TYPE_INTERACTION_PROFILE_SUGGESTED_BINDING,
                .interactionProfile = try x.path(prof),
                .countSuggestedBindings = 4,
                .suggestedBindings = &b,
            });
            const r = x.f.SuggestInteractionProfileBindings.?(x.instance, &sb);
            if (r < 0) std.log.warn("runtime rejected bindings for {s} (XrResult {d}); ignoring", .{ prof, r });
        }
        var ai = std.mem.zeroInit(c.XrSessionActionSetsAttachInfo, .{
            .@"type" = c.XR_TYPE_SESSION_ACTION_SETS_ATTACH_INFO,
            .countActionSets = 1,
            .actionSets = &x.action_set,
        });
        try xrCheck(x.f.AttachSessionActionSets.?(x.session, &ai), "xrAttachSessionActionSets");
    }

    fn makeAction(x: *Xr, name: [*:0]const u8, loc: [*:0]const u8, kind: c.XrActionType, n_sub: u32, subs: [*]const c.XrPath) !c.XrAction {
        var ci = std.mem.zeroInit(c.XrActionCreateInfo, .{
            .@"type" = c.XR_TYPE_ACTION_CREATE_INFO,
            .actionType = kind,
            .countSubactionPaths = n_sub,
            .subactionPaths = subs,
        });
        copyStr(&ci.actionName, std.mem.span(name));
        copyStr(&ci.localizedActionName, std.mem.span(loc));
        var a: c.XrAction = null;
        try xrCheck(x.f.CreateAction.?(x.action_set, &ci, &a), "xrCreateAction");
        return a;
    }

    fn createSpaces(x: *Xr) !void {
        var rci = std.mem.zeroInit(c.XrReferenceSpaceCreateInfo, .{
            .@"type" = c.XR_TYPE_REFERENCE_SPACE_CREATE_INFO,
            .referenceSpaceType = c.XR_REFERENCE_SPACE_TYPE_STAGE,
            .poseInReferenceSpace = identityPose(),
        });
        if (x.f.CreateReferenceSpace.?(x.session, &rci, &x.stage) < 0) {
            std.log.warn("STAGE space unavailable, falling back to LOCAL + 1.6 m", .{});
            rci.referenceSpaceType = c.XR_REFERENCE_SPACE_TYPE_LOCAL;
            try xrCheck(x.f.CreateReferenceSpace.?(x.session, &rci, &x.stage), "xrCreateReferenceSpace");
            x.stage_y_offset = 1.6;
        }
        for (0..2) |i| {
            var asci = std.mem.zeroInit(c.XrActionSpaceCreateInfo, .{
                .@"type" = c.XR_TYPE_ACTION_SPACE_CREATE_INFO,
                .action = x.pose_action,
                .subactionPath = x.hand_path[i],
                .poseInActionSpace = identityPose(),
            });
            try xrCheck(x.f.CreateActionSpace.?(x.session, &asci, &x.hand_space[i]), "xrCreateActionSpace");
        }
    }

    fn pickResolution(x: *Xr, supersample: f32) !void {
        var n: u32 = 0;
        try xrCheck(x.f.EnumerateViewConfigurationViews.?(x.instance, x.system, c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, 0, &n, null), "EnumerateViewConfigurationViews");
        if (n != 2) return error.Unsupported;
        var v: [2]c.XrViewConfigurationView = undefined;
        for (&v) |*e| e.* = std.mem.zeroInit(c.XrViewConfigurationView, .{ .@"type" = c.XR_TYPE_VIEW_CONFIGURATION_VIEW });
        try xrCheck(x.f.EnumerateViewConfigurationViews.?(x.instance, x.system, c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO, 2, &n, &v), "EnumerateViewConfigurationViews");
        const ss = std.math.clamp(supersample, 0.25, 2.0);
        const recommended_w = v[0].recommendedImageRectWidth;
        const recommended_h = v[0].recommendedImageRectHeight;
        x.eye_w = @intFromFloat(@as(f32, @floatFromInt(recommended_w)) * ss);
        x.eye_h = @intFromFloat(@as(f32, @floatFromInt(recommended_h)) * ss);
        x.eye_w &= ~@as(u32, 1);
        x.eye_h &= ~@as(u32, 1);
        std.log.info("render size per eye: {d}x{d} (recommended {d}x{d}, multiplier {d:.2}x)", .{ x.eye_w, x.eye_h, recommended_w, recommended_h, ss });
    }

    /// Creates the (wide, side-by-side) swapchain and registers its images with the renderer.
    pub fn createSwapchain(x: *Xr, r: *renderer.Renderer) !void {
        var nf: u32 = 0;
        try xrCheck(x.f.EnumerateSwapchainFormats.?(x.session, 0, &nf, null), "xrEnumerateSwapchainFormats");
        var formats: [64]i64 = undefined;
        if (nf > formats.len) nf = formats.len;
        try xrCheck(x.f.EnumerateSwapchainFormats.?(x.session, nf, &nf, &formats), "xrEnumerateSwapchainFormats");
        var ok = false;
        for (formats[0..nf]) |f| {
            if (f == renderer.target_format) ok = true;
        }
        if (!ok) {
            std.log.err("runtime does not offer VK_FORMAT_R8G8B8A8_SRGB for swapchains", .{});
            return error.Unsupported;
        }
        var sci = std.mem.zeroInit(c.XrSwapchainCreateInfo, .{
            .@"type" = c.XR_TYPE_SWAPCHAIN_CREATE_INFO,
            .usageFlags = c.XR_SWAPCHAIN_USAGE_COLOR_ATTACHMENT_BIT | c.XR_SWAPCHAIN_USAGE_SAMPLED_BIT,
            .format = renderer.target_format,
            .sampleCount = 1,
            .width = x.eye_w * 2,
            .height = x.eye_h,
            .faceCount = 1,
            .arraySize = 1,
            .mipCount = 1,
        });
        try xrCheck(x.f.CreateSwapchain.?(x.session, &sci, &x.swapchain), "xrCreateSwapchain");

        var n: u32 = 0;
        try xrCheck(x.f.EnumerateSwapchainImages.?(x.swapchain, 0, &n, null), "xrEnumerateSwapchainImages");
        if (n > renderer.max_targets) return error.Unsupported;
        var imgs: [renderer.max_targets]c.XrSwapchainImageVulkan2KHR = undefined;
        for (&imgs) |*i| i.* = std.mem.zeroInit(c.XrSwapchainImageVulkan2KHR, .{ .@"type" = c.XR_TYPE_SWAPCHAIN_IMAGE_VULKAN2_KHR });
        try xrCheck(x.f.EnumerateSwapchainImages.?(x.swapchain, n, &n, @ptrCast(&imgs)), "xrEnumerateSwapchainImages");
        x.image_count = n;
        for (imgs[0..n], 0..) |im, i| {
            x.images[i] = im.image;
            const idx = try r.addTarget(im.image);
            std.debug.assert(idx == i);
        }
    }

    // ---- per-frame ------------------------------------------------------------------------------
    fn pollEvents(x: *Xr) !void {
        while (true) {
            var ev = std.mem.zeroInit(c.XrEventDataBuffer, .{ .@"type" = c.XR_TYPE_EVENT_DATA_BUFFER });
            const r = x.f.PollEvent.?(x.instance, &ev);
            if (r != c.XR_SUCCESS) break;
            switch (ev.@"type") {
                c.XR_TYPE_EVENT_DATA_SESSION_STATE_CHANGED => {
                    const e: *const c.XrEventDataSessionStateChanged = @ptrCast(&ev);
                    x.state = e.state;
                    std.log.info("session state -> {d}", .{e.state});
                    switch (e.state) {
                        c.XR_SESSION_STATE_READY => {
                            var bi = std.mem.zeroInit(c.XrSessionBeginInfo, .{
                                .@"type" = c.XR_TYPE_SESSION_BEGIN_INFO,
                                .primaryViewConfigurationType = c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                            });
                            try xrCheck(x.f.BeginSession.?(x.session, &bi), "xrBeginSession");
                            x.running = true;
                        },
                        c.XR_SESSION_STATE_STOPPING => {
                            try xrCheck(x.f.EndSession.?(x.session), "xrEndSession");
                            x.running = false;
                        },
                        c.XR_SESSION_STATE_EXITING, c.XR_SESSION_STATE_LOSS_PENDING => x.exit_requested = true,
                        else => {},
                    }
                },
                c.XR_TYPE_EVENT_DATA_INSTANCE_LOSS_PENDING => x.exit_requested = true,
                else => {},
            }
        }
    }

    fn readStick(x: *Xr, action: c.XrAction, hand: usize) [2]f32 {
        var gi = std.mem.zeroInit(c.XrActionStateGetInfo, .{
            .@"type" = c.XR_TYPE_ACTION_STATE_GET_INFO,
            .action = action,
            .subactionPath = x.hand_path[hand],
        });
        var st = std.mem.zeroInit(c.XrActionStateVector2f, .{ .@"type" = c.XR_TYPE_ACTION_STATE_VECTOR2F });
        if (x.f.GetActionStateVector2f.?(x.session, &gi, &st) < 0 or st.isActive == 0) return .{ 0, 0 };
        return .{ st.currentState.x, st.currentState.y };
    }

    /// Runs until the runtime asks us to quit (or `max_frames` frames were rendered).
    pub fn run(x: *Xr, r: *renderer.Renderer, o: Options) !void {
        var app = app_mod.App.init();
        x.tracking = .{
            .eyes = .{ .{ .pos = .{ -0.032, 1.6, 0 }, .rot = math.Quat.identity }, .{ .pos = .{ 0.032, 1.6, 0 }, .rot = math.Quat.identity } },
            .fov = .{ .{ -0.8, 0.8, 0.8, -0.8 }, .{ -0.8, 0.8, 0.8, -0.8 } },
            .hands = .{ null, null },
        };
        var last_time: i64 = 0;
        var rendered: u32 = 0;
        var exit_sent = false;

        while (!x.exit_requested) {
            try x.pollEvents();
            if (!x.running) {
                sleepMs(10);
                continue;
            }

            var fw = std.mem.zeroInit(c.XrFrameWaitInfo, .{ .@"type" = c.XR_TYPE_FRAME_WAIT_INFO });
            var fs = std.mem.zeroInit(c.XrFrameState, .{ .@"type" = c.XR_TYPE_FRAME_STATE });
            try xrCheck(x.f.WaitFrame.?(x.session, &fw, &fs), "xrWaitFrame");
            var fb = std.mem.zeroInit(c.XrFrameBeginInfo, .{ .@"type" = c.XR_TYPE_FRAME_BEGIN_INFO });
            try xrCheck(x.f.BeginFrame.?(x.session, &fb), "xrBeginFrame");

            // ---- input ----
            var move: [2]f32 = .{ 0, 0 };
            var turn: f32 = 0;
            var active = std.mem.zeroInit(c.XrActiveActionSet, .{ .actionSet = x.action_set, .subactionPath = 0 });
            var si = std.mem.zeroInit(c.XrActionsSyncInfo, .{
                .@"type" = c.XR_TYPE_ACTIONS_SYNC_INFO,
                .countActiveActionSets = 1,
                .activeActionSets = &active,
            });
            if (x.f.SyncActions.?(x.session, &si) >= 0) {
                move = x.readStick(x.move_action, 0);
                turn = x.readStick(x.turn_action, 1)[0];
            }

            // ---- head / eyes ----
            var views: [2]c.XrView = undefined;
            for (&views) |*v| v.* = std.mem.zeroInit(c.XrView, .{ .@"type" = c.XR_TYPE_VIEW });
            var vs = std.mem.zeroInit(c.XrViewState, .{ .@"type" = c.XR_TYPE_VIEW_STATE });
            var li = std.mem.zeroInit(c.XrViewLocateInfo, .{
                .@"type" = c.XR_TYPE_VIEW_LOCATE_INFO,
                .viewConfigurationType = c.XR_VIEW_CONFIGURATION_TYPE_PRIMARY_STEREO,
                .displayTime = fs.predictedDisplayTime,
                .space = x.stage,
            });
            var nv: u32 = 0;
            const pose_ok = c.XR_VIEW_STATE_POSITION_VALID_BIT | c.XR_VIEW_STATE_ORIENTATION_VALID_BIT;
            if (x.f.LocateViews.?(x.session, &li, &vs, 2, &nv, &views) >= 0 and (vs.viewStateFlags & pose_ok) == pose_ok and nv == 2) {
                for (0..2) |i| {
                    x.tracking.eyes[i] = toStage(views[i].pose, x.stage_y_offset);
                    x.tracking.fov[i] = .{ views[i].fov.angleLeft, views[i].fov.angleRight, views[i].fov.angleUp, views[i].fov.angleDown };
                }
            }
            // ---- hands ----
            for (0..2) |i| {
                var loc = std.mem.zeroInit(c.XrSpaceLocation, .{ .@"type" = c.XR_TYPE_SPACE_LOCATION });
                const ok = x.f.LocateSpace.?(x.hand_space[i], x.stage, fs.predictedDisplayTime, &loc) >= 0 and
                    (loc.locationFlags & c.XR_SPACE_LOCATION_POSITION_VALID_BIT) != 0 and
                    (loc.locationFlags & c.XR_SPACE_LOCATION_ORIENTATION_VALID_BIT) != 0;
                x.tracking.hands[i] = if (ok) toStage(loc.pose, x.stage_y_offset) else null;
            }
            x.tracking.move = move;
            x.tracking.turn = turn;

            // ---- simulate ----
            var dt: f32 = 1.0 / 72.0;
            if (last_time != 0) dt = std.math.clamp(@as(f32, @floatFromInt(fs.predictedDisplayTime - last_time)) * 1e-9, 0.001, 0.1);
            last_time = fs.predictedDisplayTime;
            var scene = app.step(dt, &x.tracking);
            scene.frame_time_ms = dt * 1000.0;

            // ---- render ----
            var layer = std.mem.zeroInit(c.XrCompositionLayerProjection, .{
                .@"type" = c.XR_TYPE_COMPOSITION_LAYER_PROJECTION,
                .space = x.stage,
                .viewCount = 2,
            });
            var lviews: [2]c.XrCompositionLayerProjectionView = undefined;
            var layers = [1][*c]const c.XrCompositionLayerBaseHeader{@ptrCast(&layer)};
            var layer_count: u32 = 0;
            if (fs.shouldRender != 0) {
                var idx: u32 = 0;
                var ai = std.mem.zeroInit(c.XrSwapchainImageAcquireInfo, .{ .@"type" = c.XR_TYPE_SWAPCHAIN_IMAGE_ACQUIRE_INFO });
                try xrCheck(x.f.AcquireSwapchainImage.?(x.swapchain, &ai, &idx), "xrAcquireSwapchainImage");
                var wi = std.mem.zeroInit(c.XrSwapchainImageWaitInfo, .{ .@"type" = c.XR_TYPE_SWAPCHAIN_IMAGE_WAIT_INFO, .timeout = c.XR_INFINITE_DURATION });
                try xrCheck(x.f.WaitSwapchainImage.?(x.swapchain, &wi), "xrWaitSwapchainImage");

                try r.drawFrame(idx, &scene, null);
                try r.waitFrameComplete();

                var ri = std.mem.zeroInit(c.XrSwapchainImageReleaseInfo, .{ .@"type" = c.XR_TYPE_SWAPCHAIN_IMAGE_RELEASE_INFO });
                try xrCheck(x.f.ReleaseSwapchainImage.?(x.swapchain, &ri), "xrReleaseSwapchainImage");

                for (0..2) |i| {
                    const off_x: i32 = @intCast(i * x.eye_w);
                    const rect_w: i32 = @intCast(x.eye_w);
                    const rect_h: i32 = @intCast(x.eye_h);
                    lviews[i] = std.mem.zeroInit(c.XrCompositionLayerProjectionView, .{
                        .@"type" = c.XR_TYPE_COMPOSITION_LAYER_PROJECTION_VIEW,
                        .pose = views[i].pose, // pose + fov the frame was RENDERED with
                        .fov = views[i].fov,
                        .subImage = .{
                            .swapchain = x.swapchain,
                            .imageRect = .{ .offset = .{ .x = off_x, .y = 0 }, .extent = .{ .width = rect_w, .height = rect_h } },
                            .imageArrayIndex = 0,
                        },
                    });
                }
                layer.views = &lviews;
                layer_count = 1;
                rendered += 1;
            }
            var ei = std.mem.zeroInit(c.XrFrameEndInfo, .{
                .@"type" = c.XR_TYPE_FRAME_END_INFO,
                .displayTime = fs.predictedDisplayTime,
                .environmentBlendMode = c.XR_ENVIRONMENT_BLEND_MODE_OPAQUE,
                .layerCount = layer_count,
                .layers = if (layer_count > 0) @as([*c]const [*c]const c.XrCompositionLayerBaseHeader, &layers) else null,
            });
            try xrCheck(x.f.EndFrame.?(x.session, &ei), "xrEndFrame");

            if (rendered > 0 and rendered % 300 == 0) {
                std.log.info("rig ({d:.2}, {d:.2}, {d:.2})  stick ({d:.2}, {d:.2})", .{ app.player.pos[0], app.player.pos[1], app.player.pos[2], move[0], move[1] });
            }
            if (o.max_frames != 0 and rendered >= o.max_frames and !exit_sent) {
                _ = x.f.RequestExitSession.?(x.session);
                exit_sent = true;
            }
        }
        std.log.info("rendered {d} frames; final rig position ({d:.2}, {d:.2}, {d:.2})", .{ rendered, app.player.pos[0], app.player.pos[1], app.player.pos[2] });
    }

    pub fn deinit(x: *Xr) void {
        if (x.ctx.device != null) _ = x.ctx.dfns.DeviceWaitIdle.?(x.ctx.device);
        if (x.swapchain != null) _ = x.f.DestroySwapchain.?(x.swapchain);
        for (x.hand_space) |s| if (s != null) {
            _ = x.f.DestroySpace.?(s);
        };
        if (x.stage != null) _ = x.f.DestroySpace.?(x.stage);
        if (x.session != null) _ = x.f.DestroySession.?(x.session);
        if (x.instance != null) _ = x.f.DestroyInstance.?(x.instance);
        // The Vulkan device/instance were created via the runtime; destroy them last.
        if (x.ctx.device != null) x.ctx.dfns.DestroyDevice.?(x.ctx.device, null);
        if (x.ctx.messenger != null) x.ctx.ifns.DestroyDebugUtilsMessengerEXT.?(x.ctx.instance, x.ctx.messenger, null);
        if (x.ctx.instance != null) x.ctx.ifns.DestroyInstance.?(x.ctx.instance, null);
    }
};

/// Entry point for VR mode.
pub fn runVr(o: Options) !u8 {
    var x = try Xr.init(o);
    defer x.deinit();
    var r = try renderer.Renderer.init(&x.ctx, x.eye_w, x.eye_h);
    defer r.deinit();
    try x.createSwapchain(&r);
    try x.run(&r, o);
    return if (vk.validation_errors != 0) 2 else 0;
}
