//! Minimal Vulkan plumbing: dynamic library loading, function tables, headless bootstrap and a
//! few allocation helpers. No Vulkan SDK / import library needed at build time: the headers are
//! vendored in third_party/include and `vulkan-1.dll` / `libvulkan.so.1` is opened at run time.
//!
//! Naming: function-table fields drop the "vk" prefix (`d.CreateImage` is `vkCreateImage`).
//! They are optional pointers, so call as `d.CreateImage.?(...)`.
const std = @import("std");
const builtin = @import("builtin");
pub const c = @import("c");

pub const is_windows = builtin.os.tag == .windows;

// ---------------------------------------------------------------------------------------------
// Dynamic library loading (kernel32 on Windows, dlopen elsewhere).
const win = struct {
    extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(h: ?*anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
};

pub fn openLib(path: [*:0]const u8) ?*anyopaque {
    if (is_windows) return win.LoadLibraryA(path);
    return c.dlopen(path, c.RTLD_NOW | c.RTLD_LOCAL);
}
pub fn libSymbol(lib: ?*anyopaque, name: [*:0]const u8) ?*anyopaque {
    if (is_windows) return win.GetProcAddress(lib, name);
    return c.dlsym(lib, name);
}

// ---------------------------------------------------------------------------------------------
pub const VkError = error{ Vulkan, NoVulkanLoader, NoSuitableDevice, NoMemoryType };

pub fn check(r: c.VkResult) VkError!void {
    if (r != c.VK_SUCCESS) {
        std.log.err("Vulkan call failed: VkResult {d}", .{r});
        return error.Vulkan;
    }
}

/// Global + instance level entry points.
pub const InstanceFns = struct {
    GetInstanceProcAddr: c.PFN_vkGetInstanceProcAddr = null,
    CreateInstance: c.PFN_vkCreateInstance = null,
    EnumerateInstanceLayerProperties: c.PFN_vkEnumerateInstanceLayerProperties = null,
    DestroyInstance: c.PFN_vkDestroyInstance = null,
    EnumeratePhysicalDevices: c.PFN_vkEnumeratePhysicalDevices = null,
    GetPhysicalDeviceProperties: c.PFN_vkGetPhysicalDeviceProperties = null,
    GetPhysicalDeviceQueueFamilyProperties: c.PFN_vkGetPhysicalDeviceQueueFamilyProperties = null,
    GetPhysicalDeviceMemoryProperties: c.PFN_vkGetPhysicalDeviceMemoryProperties = null,
    GetPhysicalDeviceFormatProperties: c.PFN_vkGetPhysicalDeviceFormatProperties = null,
    CreateDevice: c.PFN_vkCreateDevice = null,
    GetDeviceProcAddr: c.PFN_vkGetDeviceProcAddr = null,
    CreateDebugUtilsMessengerEXT: c.PFN_vkCreateDebugUtilsMessengerEXT = null,
    DestroyDebugUtilsMessengerEXT: c.PFN_vkDestroyDebugUtilsMessengerEXT = null,
};

/// Device level entry points (loaded through vkGetDeviceProcAddr: skips the loader trampoline).
pub const DeviceFns = struct {
    DestroyDevice: c.PFN_vkDestroyDevice = null,
    GetDeviceQueue: c.PFN_vkGetDeviceQueue = null,
    QueueSubmit: c.PFN_vkQueueSubmit = null,
    QueueWaitIdle: c.PFN_vkQueueWaitIdle = null,
    DeviceWaitIdle: c.PFN_vkDeviceWaitIdle = null,
    AllocateMemory: c.PFN_vkAllocateMemory = null,
    FreeMemory: c.PFN_vkFreeMemory = null,
    MapMemory: c.PFN_vkMapMemory = null,
    UnmapMemory: c.PFN_vkUnmapMemory = null,
    CreateBuffer: c.PFN_vkCreateBuffer = null,
    DestroyBuffer: c.PFN_vkDestroyBuffer = null,
    GetBufferMemoryRequirements: c.PFN_vkGetBufferMemoryRequirements = null,
    BindBufferMemory: c.PFN_vkBindBufferMemory = null,
    CreateImage: c.PFN_vkCreateImage = null,
    DestroyImage: c.PFN_vkDestroyImage = null,
    GetImageMemoryRequirements: c.PFN_vkGetImageMemoryRequirements = null,
    BindImageMemory: c.PFN_vkBindImageMemory = null,
    CreateImageView: c.PFN_vkCreateImageView = null,
    DestroyImageView: c.PFN_vkDestroyImageView = null,
    CreateSampler: c.PFN_vkCreateSampler = null,
    DestroySampler: c.PFN_vkDestroySampler = null,
    CreateShaderModule: c.PFN_vkCreateShaderModule = null,
    DestroyShaderModule: c.PFN_vkDestroyShaderModule = null,
    CreateRenderPass: c.PFN_vkCreateRenderPass = null,
    DestroyRenderPass: c.PFN_vkDestroyRenderPass = null,
    CreateFramebuffer: c.PFN_vkCreateFramebuffer = null,
    DestroyFramebuffer: c.PFN_vkDestroyFramebuffer = null,
    CreateDescriptorSetLayout: c.PFN_vkCreateDescriptorSetLayout = null,
    DestroyDescriptorSetLayout: c.PFN_vkDestroyDescriptorSetLayout = null,
    CreatePipelineLayout: c.PFN_vkCreatePipelineLayout = null,
    DestroyPipelineLayout: c.PFN_vkDestroyPipelineLayout = null,
    CreateDescriptorPool: c.PFN_vkCreateDescriptorPool = null,
    DestroyDescriptorPool: c.PFN_vkDestroyDescriptorPool = null,
    AllocateDescriptorSets: c.PFN_vkAllocateDescriptorSets = null,
    UpdateDescriptorSets: c.PFN_vkUpdateDescriptorSets = null,
    CreateGraphicsPipelines: c.PFN_vkCreateGraphicsPipelines = null,
    DestroyPipeline: c.PFN_vkDestroyPipeline = null,
    CreateCommandPool: c.PFN_vkCreateCommandPool = null,
    DestroyCommandPool: c.PFN_vkDestroyCommandPool = null,
    AllocateCommandBuffers: c.PFN_vkAllocateCommandBuffers = null,
    BeginCommandBuffer: c.PFN_vkBeginCommandBuffer = null,
    EndCommandBuffer: c.PFN_vkEndCommandBuffer = null,
    ResetCommandBuffer: c.PFN_vkResetCommandBuffer = null,
    CreateFence: c.PFN_vkCreateFence = null,
    DestroyFence: c.PFN_vkDestroyFence = null,
    WaitForFences: c.PFN_vkWaitForFences = null,
    ResetFences: c.PFN_vkResetFences = null,
    CmdBeginRenderPass: c.PFN_vkCmdBeginRenderPass = null,
    CmdEndRenderPass: c.PFN_vkCmdEndRenderPass = null,
    CmdBindPipeline: c.PFN_vkCmdBindPipeline = null,
    CmdBindDescriptorSets: c.PFN_vkCmdBindDescriptorSets = null,
    CmdBindVertexBuffers: c.PFN_vkCmdBindVertexBuffers = null,
    CmdBindIndexBuffer: c.PFN_vkCmdBindIndexBuffer = null,
    CmdPushConstants: c.PFN_vkCmdPushConstants = null,
    CmdSetViewport: c.PFN_vkCmdSetViewport = null,
    CmdSetScissor: c.PFN_vkCmdSetScissor = null,
    CmdDrawIndexed: c.PFN_vkCmdDrawIndexed = null,
    CmdDraw: c.PFN_vkCmdDraw = null,
    CmdPipelineBarrier: c.PFN_vkCmdPipelineBarrier = null,
    CmdCopyImageToBuffer: c.PFN_vkCmdCopyImageToBuffer = null,
};

pub fn loadInstanceFns(f: *InstanceFns, gipa: c.PFN_vkGetInstanceProcAddr, instance: c.VkInstance) void {
    inline for (@typeInfo(InstanceFns).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "GetInstanceProcAddr")) {
            f.GetInstanceProcAddr = gipa;
        } else {
            @field(f, name) = @ptrCast(gipa.?(instance, "vk" ++ name));
        }
    }
}

pub fn loadDeviceFns(f: *DeviceFns, ifns: *const InstanceFns, device: c.VkDevice) void {
    inline for (@typeInfo(DeviceFns).@"struct".field_names) |name| {
        @field(f, name) = @ptrCast(ifns.GetDeviceProcAddr.?(device, "vk" ++ name));
    }
}

/// Opens the system Vulkan loader and returns its vkGetInstanceProcAddr.
pub fn loadVulkanLibrary() VkError!c.PFN_vkGetInstanceProcAddr {
    const names = if (is_windows) [_][*:0]const u8{"vulkan-1.dll"} else [_][*:0]const u8{ "libvulkan.so.1", "libvulkan.so" };
    for (names) |n| {
        if (openLib(n)) |lib| {
            if (libSymbol(lib, "vkGetInstanceProcAddr")) |sym| return @ptrCast(sym);
        }
    }
    return error.NoVulkanLoader;
}

// ---------------------------------------------------------------------------------------------
// Validation layer plumbing (enable with --validate). Errors are counted so headless runs can
// fail their exit code and be used as an automated check.
pub var validation_errors: u32 = 0;
pub var validation_warnings: u32 = 0;

fn debugCallback(
    severity: c.VkDebugUtilsMessageSeverityFlagBitsEXT,
    _: c.VkDebugUtilsMessageTypeFlagsEXT,
    data: [*c]const c.VkDebugUtilsMessengerCallbackDataEXT,
    _: ?*anyopaque,
) callconv(.c) c.VkBool32 {
    const msg: [*:0]const u8 = if (data != null and data.*.pMessage != null) data.*.pMessage else "(null)";
    if (severity & c.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT != 0) {
        validation_errors += 1;
        std.debug.print("[vulkan ERROR] {s}\n", .{msg});
    } else if (severity & c.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT != 0) {
        validation_warnings += 1;
        std.debug.print("[vulkan warn ] {s}\n", .{msg});
    }
    return c.VK_FALSE;
}

pub fn debugMessengerInfo() c.VkDebugUtilsMessengerCreateInfoEXT {
    return std.mem.zeroInit(c.VkDebugUtilsMessengerCreateInfoEXT, .{
        .sType = c.VK_STRUCTURE_TYPE_DEBUG_UTILS_MESSENGER_CREATE_INFO_EXT,
        .messageSeverity = c.VK_DEBUG_UTILS_MESSAGE_SEVERITY_WARNING_BIT_EXT | c.VK_DEBUG_UTILS_MESSAGE_SEVERITY_ERROR_BIT_EXT,
        .messageType = c.VK_DEBUG_UTILS_MESSAGE_TYPE_GENERAL_BIT_EXT | c.VK_DEBUG_UTILS_MESSAGE_TYPE_VALIDATION_BIT_EXT | c.VK_DEBUG_UTILS_MESSAGE_TYPE_PERFORMANCE_BIT_EXT,
        .pfnUserCallback = debugCallback,
    });
}

pub const validation_layer: [*:0]const u8 = "VK_LAYER_KHRONOS_validation";
pub const debug_utils_ext: [*:0]const u8 = "VK_EXT_debug_utils";

// ---------------------------------------------------------------------------------------------
/// Everything the renderer needs from "a Vulkan device", however it was created
/// (headless bootstrap below, or the OpenXR-mandated path in xr.zig).
pub const Context = struct {
    ifns: InstanceFns = .{},
    dfns: DeviceFns = .{},
    instance: c.VkInstance = null,
    phys: c.VkPhysicalDevice = null,
    device: c.VkDevice = null,
    queue: c.VkQueue = null,
    queue_family: u32 = 0,
    messenger: c.VkDebugUtilsMessengerEXT = null,

    pub fn findGraphicsQueueFamily(ifns: *const InstanceFns, phys: c.VkPhysicalDevice) ?u32 {
        var n: u32 = 0;
        ifns.GetPhysicalDeviceQueueFamilyProperties.?(phys, &n, null);
        var props: [16]c.VkQueueFamilyProperties = undefined;
        if (n > props.len) n = props.len;
        ifns.GetPhysicalDeviceQueueFamilyProperties.?(phys, &n, &props);
        for (props[0..n], 0..) |p, i| {
            if (p.queueFlags & c.VK_QUEUE_GRAPHICS_BIT != 0) return @intCast(i);
        }
        return null;
    }

    /// Plain Vulkan 1.2 instance + device with no OpenXR involved (used by --headless).
    pub fn initHeadless(validate: bool) VkError!Context {
        var ctx: Context = .{};
        const gipa = try loadVulkanLibrary();
        ctx.ifns.GetInstanceProcAddr = gipa;
        ctx.ifns.CreateInstance = @ptrCast(gipa.?(null, "vkCreateInstance"));
        ctx.ifns.EnumerateInstanceLayerProperties = @ptrCast(gipa.?(null, "vkEnumerateInstanceLayerProperties"));

        var layers = [_][*:0]const u8{validation_layer};
        var exts = [_][*:0]const u8{debug_utils_ext};
        var use_validation = validate;
        if (validate) {
            var n: u32 = 0;
            _ = ctx.ifns.EnumerateInstanceLayerProperties.?(&n, null);
            var props: [64]c.VkLayerProperties = undefined;
            if (n > props.len) n = props.len;
            _ = ctx.ifns.EnumerateInstanceLayerProperties.?(&n, &props);
            use_validation = false;
            for (props[0..n]) |p| {
                if (std.mem.eql(u8, std.mem.sliceTo(&p.layerName, 0), "VK_LAYER_KHRONOS_validation")) use_validation = true;
            }
            if (!use_validation) std.log.warn("validation layer not installed; continuing without it", .{});
        }

        var app = std.mem.zeroInit(c.VkApplicationInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_APPLICATION_INFO,
            .pApplicationName = "ZigVR",
            .apiVersion = c.VK_API_VERSION_1_2,
        });
        var dbg = debugMessengerInfo();
        var ici = std.mem.zeroInit(c.VkInstanceCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
            .pNext = if (use_validation) @as(?*const anyopaque, &dbg) else null,
            .pApplicationInfo = &app,
            .enabledLayerCount = if (use_validation) @as(u32, 1) else 0,
            .ppEnabledLayerNames = if (use_validation) @as([*c]const [*c]const u8, @ptrCast(&layers)) else null,
            .enabledExtensionCount = if (use_validation) @as(u32, 1) else 0,
            .ppEnabledExtensionNames = if (use_validation) @as([*c]const [*c]const u8, @ptrCast(&exts)) else null,
        });
        try check(ctx.ifns.CreateInstance.?(&ici, null, &ctx.instance));
        loadInstanceFns(&ctx.ifns, gipa, ctx.instance);
        if (use_validation) try check(ctx.ifns.CreateDebugUtilsMessengerEXT.?(ctx.instance, &dbg, null, &ctx.messenger));

        // Pick the first GPU that has a graphics queue (prefer a discrete one).
        var count: u32 = 0;
        try check(ctx.ifns.EnumeratePhysicalDevices.?(ctx.instance, &count, null));
        var devs: [8]c.VkPhysicalDevice = undefined;
        if (count > devs.len) count = devs.len;
        try check(ctx.ifns.EnumeratePhysicalDevices.?(ctx.instance, &count, &devs));
        var best: ?usize = null;
        for (devs[0..count], 0..) |d, i| {
            if (findGraphicsQueueFamily(&ctx.ifns, d) == null) continue;
            var props: c.VkPhysicalDeviceProperties = undefined;
            ctx.ifns.GetPhysicalDeviceProperties.?(d, &props);
            if (best == null or props.deviceType == c.VK_PHYSICAL_DEVICE_TYPE_DISCRETE_GPU) best = i;
        }
        const bi = best orelse return error.NoSuitableDevice;
        ctx.phys = devs[bi];
        ctx.queue_family = findGraphicsQueueFamily(&ctx.ifns, ctx.phys).?;

        const prio: f32 = 1.0;
        var qci = std.mem.zeroInit(c.VkDeviceQueueCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
            .queueFamilyIndex = ctx.queue_family,
            .queueCount = 1,
            .pQueuePriorities = &prio,
        });
        var dci = std.mem.zeroInit(c.VkDeviceCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &qci,
        });
        try check(ctx.ifns.CreateDevice.?(ctx.phys, &dci, null, &ctx.device));
        ctx.finishDevice();
        return ctx;
    }

    /// Loads device functions and fetches the queue. Called once `device` exists (any path).
    pub fn finishDevice(ctx: *Context) void {
        loadDeviceFns(&ctx.dfns, &ctx.ifns, ctx.device);
        ctx.dfns.GetDeviceQueue.?(ctx.device, ctx.queue_family, 0, &ctx.queue);
    }

    pub fn deinitHeadless(ctx: *Context) void {
        _ = ctx.dfns.DeviceWaitIdle.?(ctx.device);
        ctx.dfns.DestroyDevice.?(ctx.device, null);
        if (ctx.messenger != null) ctx.ifns.DestroyDebugUtilsMessengerEXT.?(ctx.instance, ctx.messenger, null);
        ctx.ifns.DestroyInstance.?(ctx.instance, null);
    }

    pub fn findMemoryType(ctx: *const Context, type_bits: u32, props: c.VkMemoryPropertyFlags) VkError!u32 {
        var mp: c.VkPhysicalDeviceMemoryProperties = undefined;
        ctx.ifns.GetPhysicalDeviceMemoryProperties.?(ctx.phys, &mp);
        var i: u32 = 0;
        while (i < mp.memoryTypeCount) : (i += 1) {
            if (type_bits & (@as(u32, 1) << @intCast(i)) != 0 and mp.memoryTypes[i].propertyFlags & props == props) return i;
        }
        return error.NoMemoryType;
    }
};

pub const Buffer = struct { buf: c.VkBuffer = null, mem: c.VkDeviceMemory = null, ptr: ?[*]u8 = null };

pub fn createBuffer(ctx: *const Context, size: u64, usage: c.VkBufferUsageFlags, props: c.VkMemoryPropertyFlags, map: bool) VkError!Buffer {
    const d = &ctx.dfns;
    var out: Buffer = .{};
    var bci = std.mem.zeroInit(c.VkBufferCreateInfo, .{
        .sType = c.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
        .size = size,
        .usage = usage,
        .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE,
    });
    try check(d.CreateBuffer.?(ctx.device, &bci, null, &out.buf));
    var req: c.VkMemoryRequirements = undefined;
    d.GetBufferMemoryRequirements.?(ctx.device, out.buf, &req);
    var mai = std.mem.zeroInit(c.VkMemoryAllocateInfo, .{
        .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = req.size,
        .memoryTypeIndex = try ctx.findMemoryType(req.memoryTypeBits, props),
    });
    try check(d.AllocateMemory.?(ctx.device, &mai, null, &out.mem));
    try check(d.BindBufferMemory.?(ctx.device, out.buf, out.mem, 0));
    if (map) {
        var p: ?*anyopaque = null;
        try check(d.MapMemory.?(ctx.device, out.mem, 0, c.VK_WHOLE_SIZE, 0, &p));
        out.ptr = @ptrCast(p);
    }
    return out;
}

pub fn destroyBuffer(ctx: *const Context, b: *Buffer) void {
    if (b.buf != null) ctx.dfns.DestroyBuffer.?(ctx.device, b.buf, null);
    if (b.mem != null) ctx.dfns.FreeMemory.?(ctx.device, b.mem, null);
    b.* = .{};
}

pub const Image = struct { img: c.VkImage = null, mem: c.VkDeviceMemory = null, view: c.VkImageView = null };

pub fn createImage(ctx: *const Context, w: u32, h: u32, format: c.VkFormat, usage: c.VkImageUsageFlags, aspect: c.VkImageAspectFlags) VkError!Image {
    const d = &ctx.dfns;
    var out: Image = .{};
    var ici = std.mem.zeroInit(c.VkImageCreateInfo, .{
        .sType = c.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
        .imageType = c.VK_IMAGE_TYPE_2D,
        .format = format,
        .extent = .{ .width = w, .height = h, .depth = 1 },
        .mipLevels = 1,
        .arrayLayers = 1,
        .samples = c.VK_SAMPLE_COUNT_1_BIT,
        .tiling = c.VK_IMAGE_TILING_OPTIMAL,
        .usage = usage,
        .sharingMode = c.VK_SHARING_MODE_EXCLUSIVE,
        .initialLayout = c.VK_IMAGE_LAYOUT_UNDEFINED,
    });
    try check(d.CreateImage.?(ctx.device, &ici, null, &out.img));
    var req: c.VkMemoryRequirements = undefined;
    d.GetImageMemoryRequirements.?(ctx.device, out.img, &req);
    var mai = std.mem.zeroInit(c.VkMemoryAllocateInfo, .{
        .sType = c.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
        .allocationSize = req.size,
        .memoryTypeIndex = try ctx.findMemoryType(req.memoryTypeBits, c.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT),
    });
    try check(d.AllocateMemory.?(ctx.device, &mai, null, &out.mem));
    try check(d.BindImageMemory.?(ctx.device, out.img, out.mem, 0));
    out.view = try createView(ctx, out.img, format, aspect);
    return out;
}

pub fn createView(ctx: *const Context, img: c.VkImage, format: c.VkFormat, aspect: c.VkImageAspectFlags) VkError!c.VkImageView {
    var vci = std.mem.zeroInit(c.VkImageViewCreateInfo, .{
        .sType = c.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
        .image = img,
        .viewType = c.VK_IMAGE_VIEW_TYPE_2D,
        .format = format,
        .subresourceRange = .{ .aspectMask = aspect, .baseMipLevel = 0, .levelCount = 1, .baseArrayLayer = 0, .layerCount = 1 },
    });
    var v: c.VkImageView = null;
    try check(ctx.dfns.CreateImageView.?(ctx.device, &vci, null, &v));
    return v;
}

pub fn destroyImage(ctx: *const Context, i: *Image) void {
    if (i.view != null) ctx.dfns.DestroyImageView.?(ctx.device, i.view, null);
    if (i.img != null) ctx.dfns.DestroyImage.?(ctx.device, i.img, null);
    if (i.mem != null) ctx.dfns.FreeMemory.?(ctx.device, i.mem, null);
    i.* = .{};
}
