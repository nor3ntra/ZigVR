//! Vulkan DEFERRED renderer for stereo VR.
//!
//! Frame structure (both eyes rendered side by side into ONE wide target; viewport/scissor select
//! the eye):
//!
//!   pass 1  "G-buffer"  : draws every object per eye into
//!                           albedo  R8G8B8A8_SRGB
//!                           normal  A2B10G10R10_UNORM (world normal * 0.5 + 0.5)
//!                           depth   D32_SFLOAT
//!   pass 2  "Lighting"  : one full-screen triangle per eye; samples the G-buffer and shades
//!                         into an intermediate color image.
//!   pass 3  "FXAA"       : edge-aware spatial filtering into the OpenXR swapchain image.
//!
//! Performance notes (what is already done / what is left):
//!   done : 2 frames in flight, no per-frame allocation, persistently mapped UBO ring, static
//!          level push constants prebuilt at init, pipelines/render passes created once,
//!          comptime mesh + level data, depth-tested back-face-culled single mesh buffer.
//!   todo : multiview (render both eyes with one draw), frustum culling, device-local vertex
//!          buffer through a staging copy (meshes are ~1.3 KB so it does not matter yet),
//!          hardware MSAA / temporal AA, fixed foveated rendering / variable rate shading.
const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vk.zig");
const math = @import("math");
const gpu = @import("gpu_types");
const meshes = @import("meshes.zig");
const level_mod = @import("level.zig");
const c = vk.c;

const gbuffer_vert = @embedFile("gbuffer.vert.spv");
const gbuffer_frag = @embedFile("gbuffer.frag.spv");
const light_vert = @embedFile("light.vert.spv");
const light_frag = @embedFile("light.frag.spv");
const fxaa_frag = @embedFile("fxaa.frag.spv");

pub const frames_in_flight = 2;
pub const albedo_format = c.VK_FORMAT_R8G8B8A8_SRGB;
pub const normal_format = c.VK_FORMAT_A2B10G10R10_UNORM_PACK32;
pub const depth_format = c.VK_FORMAT_D32_SFLOAT;
pub const motion_format = c.VK_FORMAT_R16G16_SFLOAT;
pub const reactive_format = c.VK_FORMAT_R8_UNORM;
pub const fsr_output_format = c.VK_FORMAT_R16G16B16A16_SFLOAT;
const FsrState = if (builtin.os.tag == .windows) c.ZigvrFsr else struct { unused: u8 = 0 };
/// Color format of the final target (the OpenXR swapchain). Linear shader output is converted to
/// sRGB by the hardware because this is an *_SRGB format.
pub const target_format = c.VK_FORMAT_R8G8B8A8_SRGB;
/// Linear FP16 lighting target supplied to FSR4. AMD recommends linear color input.
pub const linear_color_format = c.VK_FORMAT_R16G16B16A16_SFLOAT;

pub const max_targets = 8;
const max_static = level_mod.Level.max_boxes + level_mod.Level.max_ramps + 1;
const ubo_stride: u64 = 512; // >= minUniformBufferOffsetAlignment on every GPU we care about (checked at init)

pub const Pose = struct { pos: math.Vec3, rot: math.Quat };

pub const EyeView = struct {
    /// World-space head-eye pose and field of view (OpenXR half-angles in radians).
    pos: math.Vec3,
    rot: math.Quat,
    fov: [4]f32, // left, right, up, down
};

/// Everything the renderer needs to draw one frame.
pub const Scene = struct {
    eyes: [2]EyeView,
    hands: [2]?Pose, // world-space grip poses; null = not tracked
    frame_time_ms: f32 = 1000.0 / 72.0,
    sun_dir: math.Vec3 = math.normalize3(.{ 0.4, 0.8, 0.45 }),
};

/// Hand block size (full extents, metres): a slim box that points down the grip's -Z (forward).
pub const hand_size: math.Vec3 = .{ 0.07, 0.04, 0.16 };
const hand_colors = [2]gpu.Vec4{ .{ 0.15, 0.55, 1.0, 0 }, .{ 1.0, 0.45, 0.12, 0 } };

/// Converts the embedded SPIR-V bytes to words and sanitises two quirks of Zig 0.17's SPIR-V backend
/// that strict validators (e.g. the Khronos validation layer's bundled spirv-val) complain about:
///   * OpSource with Zig's own source-language id (12)       -> rewritten to 0 (Unknown)
///   * ArrayStride decorations placed on POINTERS to blocks   -> removed
/// Real drivers ignore both, but this keeps `--validate` runs clean so real errors stand out.
/// Runs entirely at comptime. Called twice: once to measure the output, once to fill it.
fn sanitizeSpirv(comptime bytes: []const u8, comptime out: ?[]u32) usize {
    @setEvalBranchQuota(20_000_000);
    const n = bytes.len / 4;
    var w: [n]u32 = undefined;
    for (&w, 0..) |*x, i| x.* = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
    var ptr_ids: [512]u32 = undefined;
    var np: usize = 0;
    var i: usize = 5;
    while (i < n) { // pass 1: ids of all OpTypePointer results
        const op = w[i] & 0xffff;
        if (op == 32) {
            ptr_ids[np] = w[i + 1];
            np += 1;
        }
        i += w[i] >> 16;
    }
    var o: usize = 0;
    if (out) |dst| @memcpy(dst[0..5], w[0..5]);
    o = 5;
    i = 5;
    while (i < n) { // pass 2: copy, patching / dropping
        const op = w[i] & 0xffff;
        const len = w[i] >> 16;
        var drop = false;
        if (op == 71 and w[i + 2] == 6) { // OpDecorate <target> ArrayStride
            for (ptr_ids[0..np]) |pid| {
                if (pid == w[i + 1]) drop = true;
            }
        }
        if (!drop) {
            if (out) |dst| {
                @memcpy(dst[o..][0..len], w[i..][0..len]);
                if (op == 3) dst[o + 1] = 0; // OpSource: word1 = SourceLanguage
            }
            o += len;
        }
        i += len;
    }
    return o;
}

fn spirvWords(comptime bytes: []const u8) [sanitizeSpirv(bytes, null)]u32 {
    var out: [sanitizeSpirv(bytes, null)]u32 = undefined;
    _ = sanitizeSpirv(bytes, &out);
    return out;
}

/// Object -> push constants (model rows + normal-matrix rows).
pub fn makePush(pos: math.Vec3, rot: math.Quat, scale: math.Vec3, color: [3]f32, grid: bool) gpu.ObjPush {
    const m = math.Mat4.fromPose(.{ 0, 0, 0 }, rot); // columns of R
    var push: gpu.ObjPush = undefined;
    inline for (0..3) |r| {
        // row r of R * diag(s) | translation   and   row r of R * diag(1/s)
        push.m[r] = .{ m.c[0][r] * scale[0], m.c[1][r] * scale[1], m.c[2][r] * scale[2], pos[r] };
        push.n[r] = .{ m.c[0][r] / scale[0], m.c[1][r] / scale[1], m.c[2][r] / scale[2], 0 };
    }
    push.color = .{ color[0], color[1], color[2], 0 };
    push.params = .{ if (grid) 1 else 0, 0, 0, 0 };
    return push;
}

const Draw = struct { push: gpu.ObjPush, mesh: meshes.Mesh };

const Target = struct { image: c.VkImage = null, view: c.VkImageView = null, fb: c.VkFramebuffer = null };

pub const Renderer = struct {
    ctx: *const vk.Context,
    eye_w: u32,
    eye_h: u32,
    wide_w: u32,

    albedo: vk.Image = .{},
    normal: vk.Image = .{},
    depth: vk.Image = .{},
    final_color: vk.Image = .{},
    motion: vk.Image = .{},
    reactive: vk.Image = .{},
    fsr_output: vk.Image = .{},
    fsr: FsrState = std.mem.zeroes(FsrState),
    fsr_enabled: bool = false,
    fsr_phase_count: i32 = 0,
    fsr_jitter: [2]f32 = .{ 0, 0 },
    previous_vp: [2]math.Mat4 = undefined,
    has_previous_vp: bool = false,
    fsr_output_initialized: bool = false,
    gbuf_rp: c.VkRenderPass = null,
    light_rp: c.VkRenderPass = null,
    fxaa_rp: c.VkRenderPass = null,
    gbuf_fb: c.VkFramebuffer = null,
    light_fb: c.VkFramebuffer = null,
    sampler: c.VkSampler = null,
    fxaa_sampler: c.VkSampler = null,
    set_layout: c.VkDescriptorSetLayout = null,
    pipe_layout: c.VkPipelineLayout = null,
    pool: c.VkDescriptorPool = null,
    sets: [frames_in_flight]c.VkDescriptorSet = .{ null, null },
    ubo: vk.Buffer = .{},
    geom: vk.Buffer = .{}, // vertices followed by indices
    index_offset: u64 = 0,
    gbuf_pipe: c.VkPipeline = null,
    light_pipe: c.VkPipeline = null,
    fxaa_pipe: c.VkPipeline = null,
    cmd_pool: c.VkCommandPool = null,
    cmds: [frames_in_flight]c.VkCommandBuffer = .{ null, null },
    fences: [frames_in_flight]c.VkFence = .{ null, null },
    modules: [5]c.VkShaderModule = .{ null, null, null, null, null },

    targets: [max_targets]Target = @splat(.{}),
    target_count: u32 = 0,

    statics: [max_static]Draw = undefined,
    static_count: usize = 0,
    frame: u32 = 0,

    /// `ctx` must outlive the renderer. `eye_w/eye_h` is the per-eye render resolution.
    pub fn init(ctx: *const vk.Context, eye_w: u32, eye_h: u32) !Renderer {
        var r: Renderer = .{ .ctx = ctx, .eye_w = eye_w, .eye_h = eye_h, .wide_w = eye_w * 2 };
        errdefer r.deinit();
        try r.createGbuffer();
        r.initFsr();
        try r.createRenderPasses();
        try r.createDescriptors();
        try r.createPipelines();
        try r.createGeometry();
        try r.createFrameObjects();
        r.buildStaticDraws();
        return r;
    }


    fn initFsr(r: *Renderer) void {
        if (comptime builtin.os.tag == .windows) {
            const rc = c.zigvrFsrOpenFromExe(&r.fsr, r.ctx.device, r.ctx.phys, r.ctx.ifns.GetDeviceProcAddr, r.wide_w, r.eye_h);
            if (rc == c.FFX_API_RETURN_OK) {
                var provider_version: [96]u8 = std.mem.zeroes([96]u8);
                const vrc = c.zigvrFsrGetProviderVersion(&r.fsr, &provider_version[0], @intCast(provider_version.len));
                const provider_name = std.mem.sliceTo(provider_version[0..], 0);
                if (vrc != c.FFX_API_RETURN_OK or std.mem.indexOf(u8, provider_name, "4.") == null) {
                    std.log.warn("FSR provider is not confirmed as FSR 4 (query code {d}, provider '{s}'); using FXAA fallback", .{ vrc, provider_name });
                    c.zigvrFsrClose(&r.fsr);
                    return;
                }
                r.fsr_enabled = true;
                std.log.info("Active AMD upscaler provider: {s}", .{provider_name});
                std.log.info("Querying FSR jitter phases (render {d}x{d}, display width {d})", .{ r.wide_w, r.eye_h, r.wide_w });
                const qrc = c.zigvrFsrGetJitterPhaseCount(&r.fsr, r.wide_w, r.wide_w, &r.fsr_phase_count);
                std.log.info("FSR jitter phase query returned code {d}, phase count {d}", .{ qrc, r.fsr_phase_count });
                if (qrc != c.FFX_API_RETURN_OK or r.fsr_phase_count <= 0) {
                    std.log.warn("FSR jitter query failed (code {d}); temporal AA disabled", .{qrc});
                    c.zigvrFsrClose(&r.fsr);
                    r.fsr_enabled = false;
                } else {
                    std.log.info("AMD FSR upscaler context ready ({d}x{d}, Native AA)", .{ r.wide_w, r.eye_h });
                }
            } else {
                std.log.warn("AMD FSR runtime unavailable (code {d}); using FXAA fallback", .{rc});
            }
        }
    }

    fn updateFsrJitter(r: *Renderer) void {
        if (comptime builtin.os.tag == .windows) {
            if (!r.fsr_enabled) return;
        const index: i32 = @intCast((r.frame - 1) % @as(u32, @intCast(r.fsr_phase_count)));
        const rc = c.zigvrFsrGetJitterOffset(&r.fsr, index, r.fsr_phase_count, &r.fsr_jitter[0], &r.fsr_jitter[1]);
        if (rc != c.FFX_API_RETURN_OK) {
            r.fsr_jitter = .{ 0, 0 };
            std.log.warn("FSR jitter offset query failed (code {d})", .{rc});
            }
        }
    }

    // ---------------------------------------------------------------------------------------
    fn createGbuffer(r: *Renderer) !void {
        const ctx = r.ctx;
        const color_sampled = c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT;
        r.albedo = try vk.createImage(ctx, r.wide_w, r.eye_h, albedo_format, color_sampled, c.VK_IMAGE_ASPECT_COLOR_BIT);
        r.normal = try vk.createImage(ctx, r.wide_w, r.eye_h, normal_format, color_sampled, c.VK_IMAGE_ASPECT_COLOR_BIT);
        r.depth = try vk.createImage(ctx, r.wide_w, r.eye_h, depth_format, c.VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT, c.VK_IMAGE_ASPECT_DEPTH_BIT);
        r.final_color = try vk.createImage(ctx, r.wide_w, r.eye_h, linear_color_format, c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT, c.VK_IMAGE_ASPECT_COLOR_BIT);
        r.motion = try vk.createImage(ctx, r.wide_w, r.eye_h, motion_format, c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT, c.VK_IMAGE_ASPECT_COLOR_BIT);
        r.reactive = try vk.createImage(ctx, r.wide_w, r.eye_h, reactive_format, c.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT, c.VK_IMAGE_ASPECT_COLOR_BIT);
        r.fsr_output = try vk.createImage(ctx, r.wide_w, r.eye_h, fsr_output_format, c.VK_IMAGE_USAGE_STORAGE_BIT | c.VK_IMAGE_USAGE_SAMPLED_BIT, c.VK_IMAGE_ASPECT_COLOR_BIT);
    }

    fn createRenderPasses(r: *Renderer) !void {
        const d = &r.ctx.dfns;
        // ---- pass 1: G-buffer ----
        var att = [3]c.VkAttachmentDescription{
            attachment(albedo_format, c.VK_ATTACHMENT_LOAD_OP_CLEAR, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
            attachment(normal_format, c.VK_ATTACHMENT_LOAD_OP_CLEAR, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
            attachment(depth_format, c.VK_ATTACHMENT_LOAD_OP_CLEAR, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL),
        };
        const color_refs = [2]c.VkAttachmentReference{
            .{ .attachment = 0, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
            .{ .attachment = 1, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
        };
        const depth_ref = c.VkAttachmentReference{ .attachment = 2, .layout = c.VK_IMAGE_LAYOUT_DEPTH_STENCIL_ATTACHMENT_OPTIMAL };
        var sub = std.mem.zeroInit(c.VkSubpassDescription, .{
            .pipelineBindPoint = c.VK_PIPELINE_BIND_POINT_GRAPHICS,
            .colorAttachmentCount = 2,
            .pColorAttachments = &color_refs,
            .pDepthStencilAttachment = &depth_ref,
        });
        const all_writes = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT | c.VK_PIPELINE_STAGE_EARLY_FRAGMENT_TESTS_BIT | c.VK_PIPELINE_STAGE_LATE_FRAGMENT_TESTS_BIT;
        const deps = [2]c.VkSubpassDependency{
            // The previous frame's lighting pass may still be READING the G-buffer: wait for it.
            .{
                .srcSubpass = c.VK_SUBPASS_EXTERNAL,
                .dstSubpass = 0,
                .srcStageMask = c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | all_writes,
                .dstStageMask = all_writes,
                .srcAccessMask = c.VK_ACCESS_SHADER_READ_BIT | c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | c.VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | c.VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT | c.VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_READ_BIT,
                .dependencyFlags = 0,
            },
            // G-buffer writes must be visible to the lighting pass's fragment shader reads.
            .{
                .srcSubpass = 0,
                .dstSubpass = c.VK_SUBPASS_EXTERNAL,
                .srcStageMask = all_writes,
                .dstStageMask = c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                .srcAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT | c.VK_ACCESS_DEPTH_STENCIL_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = @as(c.VkAccessFlags, @intCast(c.VK_ACCESS_SHADER_READ_BIT)),
                .dependencyFlags = 0,
            },
        };
        var rpci = std.mem.zeroInit(c.VkRenderPassCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = 3,
            .pAttachments = &att,
            .subpassCount = 1,
            .pSubpasses = &sub,
            .dependencyCount = 2,
            .pDependencies = &deps,
        });
        try vk.check(d.CreateRenderPass.?(r.ctx.device, &rpci, null, &r.gbuf_rp));

        // ---- pass 2: lighting into an intermediate sampled image ----
        // The FXAA pass reads this image after lighting has finished.
        var latt = [3]c.VkAttachmentDescription{
            attachment(linear_color_format, c.VK_ATTACHMENT_LOAD_OP_DONT_CARE, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
            attachment(motion_format, c.VK_ATTACHMENT_LOAD_OP_DONT_CARE, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
            attachment(reactive_format, c.VK_ATTACHMENT_LOAD_OP_DONT_CARE, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL),
        };
        const lrefs = [3]c.VkAttachmentReference{
            .{ .attachment = 0, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
            .{ .attachment = 1, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
            .{ .attachment = 2, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL },
        };
        var lsub = std.mem.zeroInit(c.VkSubpassDescription, .{
            .pipelineBindPoint = c.VK_PIPELINE_BIND_POINT_GRAPHICS,
            .colorAttachmentCount = 3,
            .pColorAttachments = &lrefs,
        });
        const ldeps = [2]c.VkSubpassDependency{
            // Do not overwrite the intermediate while the previous frame's FXAA pass samples it.
            .{
                .srcSubpass = c.VK_SUBPASS_EXTERNAL,
                .dstSubpass = 0,
                .srcStageMask = c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT | c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dstStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .srcAccessMask = c.VK_ACCESS_SHADER_READ_BIT | c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                .dependencyFlags = 0,
            },
            // Make this frame's lighting output visible to the following FXAA fragment shader.
            .{
                .srcSubpass = 0,
                .dstSubpass = c.VK_SUBPASS_EXTERNAL,
                .srcStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dstStageMask = c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT | c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT,
                .srcAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = @as(c.VkAccessFlags, @intCast(c.VK_ACCESS_SHADER_READ_BIT)),
                .dependencyFlags = 0,
            },
        };
        var lrpci = std.mem.zeroInit(c.VkRenderPassCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = 3,
            .pAttachments = &latt,
            .subpassCount = 1,
            .pSubpasses = &lsub,
            .dependencyCount = 2,
            .pDependencies = &ldeps,
        });
        try vk.check(d.CreateRenderPass.?(r.ctx.device, &lrpci, null, &r.light_rp));

        // ---- pass 3: FXAA/copy into the OpenXR swapchain target ----
        const fref = c.VkAttachmentReference{ .attachment = 0, .layout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL };
        var fsub = std.mem.zeroInit(c.VkSubpassDescription, .{
            .pipelineBindPoint = c.VK_PIPELINE_BIND_POINT_GRAPHICS,
            .colorAttachmentCount = 1,
            .pColorAttachments = &fref,
        });
        var fatt = attachment(target_format, c.VK_ATTACHMENT_LOAD_OP_DONT_CARE, c.VK_ATTACHMENT_STORE_OP_STORE, c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL);
        const fdep = c.VkSubpassDependency{
            .srcSubpass = c.VK_SUBPASS_EXTERNAL,
            .dstSubpass = 0,
            .srcStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .dstStageMask = c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT,
            .srcAccessMask = 0,
            .dstAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
            .dependencyFlags = 0,
        };
        var frpci = std.mem.zeroInit(c.VkRenderPassCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_CREATE_INFO,
            .attachmentCount = 1,
            .pAttachments = &fatt,
            .subpassCount = 1,
            .pSubpasses = &fsub,
            .dependencyCount = 1,
            .pDependencies = &fdep,
        });
        try vk.check(d.CreateRenderPass.?(r.ctx.device, &frpci, null, &r.fxaa_rp));

        var views = [3]c.VkImageView{ r.albedo.view, r.normal.view, r.depth.view };
        var fci = std.mem.zeroInit(c.VkFramebufferCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = r.gbuf_rp,
            .attachmentCount = 3,
            .pAttachments = &views,
            .width = r.wide_w,
            .height = r.eye_h,
            .layers = 1,
        });
        try vk.check(d.CreateFramebuffer.?(r.ctx.device, &fci, null, &r.gbuf_fb));

        var light_views = [3]c.VkImageView{ r.final_color.view, r.motion.view, r.reactive.view };
        var lfci = std.mem.zeroInit(c.VkFramebufferCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = r.light_rp,
            .attachmentCount = 3,
            .pAttachments = &light_views,
            .width = r.wide_w,
            .height = r.eye_h,
            .layers = 1,
        });
        try vk.check(d.CreateFramebuffer.?(r.ctx.device, &lfci, null, &r.light_fb));
    }

    fn attachment(format: c.VkFormat, load: c.VkAttachmentLoadOp, store: c.VkAttachmentStoreOp, final: c.VkImageLayout) c.VkAttachmentDescription {
        return std.mem.zeroInit(c.VkAttachmentDescription, .{
            .format = format,
            .samples = c.VK_SAMPLE_COUNT_1_BIT,
            .loadOp = load,
            .storeOp = store,
            .stencilLoadOp = c.VK_ATTACHMENT_LOAD_OP_DONT_CARE,
            .stencilStoreOp = c.VK_ATTACHMENT_STORE_OP_DONT_CARE,
            .initialLayout = c.VK_IMAGE_LAYOUT_UNDEFINED,
            .finalLayout = final,
        });
    }

    fn createDescriptors(r: *Renderer) !void {
        const d = &r.ctx.dfns;
        const dev = r.ctx.device;
        var sci = std.mem.zeroInit(c.VkSamplerCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = c.VK_FILTER_NEAREST,
            .minFilter = c.VK_FILTER_NEAREST,
            .mipmapMode = c.VK_SAMPLER_MIPMAP_MODE_NEAREST,
            .addressModeU = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = c.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
        });
        try vk.check(d.CreateSampler.?(dev, &sci, null, &r.sampler));
        // FXAA samples the intermediate color with linear filtering for sub-pixel blends.
        var fsci = sci;
        fsci.magFilter = c.VK_FILTER_LINEAR;
        fsci.minFilter = c.VK_FILTER_LINEAR;
        try vk.check(d.CreateSampler.?(dev, &fsci, null, &r.fxaa_sampler));

        var bindings = [5]c.VkDescriptorSetLayoutBinding{
            .{ .binding = 0, .descriptorType = c.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT, .pImmutableSamplers = null },
            .{ .binding = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_FRAGMENT_BIT, .pImmutableSamplers = null },
            .{ .binding = 2, .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_FRAGMENT_BIT, .pImmutableSamplers = null },
            .{ .binding = 3, .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_FRAGMENT_BIT, .pImmutableSamplers = null },
            .{ .binding = 4, .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 1, .stageFlags = c.VK_SHADER_STAGE_FRAGMENT_BIT, .pImmutableSamplers = null },
        };
        var slci = std.mem.zeroInit(c.VkDescriptorSetLayoutCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
            .bindingCount = 5,
            .pBindings = &bindings,
        });
        try vk.check(d.CreateDescriptorSetLayout.?(dev, &slci, null, &r.set_layout));

        const push_range = c.VkPushConstantRange{ .stageFlags = c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT, .offset = 0, .size = @sizeOf(gpu.ObjPush) };
        var plci = std.mem.zeroInit(c.VkPipelineLayoutCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
            .setLayoutCount = 1,
            .pSetLayouts = &r.set_layout,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = &push_range,
        });
        try vk.check(d.CreatePipelineLayout.?(dev, &plci, null, &r.pipe_layout));

        const pool_sizes = [2]c.VkDescriptorPoolSize{
            .{ .type = c.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .descriptorCount = frames_in_flight },
            .{ .type = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 4 * frames_in_flight },
        };
        var dpci = std.mem.zeroInit(c.VkDescriptorPoolCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .maxSets = frames_in_flight,
            .poolSizeCount = 2,
            .pPoolSizes = &pool_sizes,
        });
        try vk.check(d.CreateDescriptorPool.?(dev, &dpci, null, &r.pool));

        var layouts: [frames_in_flight]c.VkDescriptorSetLayout = @splat(r.set_layout);
        var dsai = std.mem.zeroInit(c.VkDescriptorSetAllocateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
            .descriptorPool = r.pool,
            .descriptorSetCount = frames_in_flight,
            .pSetLayouts = &layouts,
        });
        try vk.check(d.AllocateDescriptorSets.?(dev, &dsai, &r.sets));

        // One persistently mapped, host-coherent UBO holding one slot per frame in flight.
        r.ubo = try vk.createBuffer(r.ctx, ubo_stride * frames_in_flight, c.VK_BUFFER_USAGE_UNIFORM_BUFFER_BIT, c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, true);
        var props: c.VkPhysicalDeviceProperties = undefined;
        r.ctx.ifns.GetPhysicalDeviceProperties.?(r.ctx.phys, &props);
        if (props.limits.minUniformBufferOffsetAlignment > ubo_stride) return error.Vulkan;

        const post_view = if (r.fsr_enabled) r.fsr_output.view else r.final_color.view;
        const infos = [4]c.VkDescriptorImageInfo{
            .{ .sampler = r.sampler, .imageView = r.albedo.view, .imageLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL },
            .{ .sampler = r.sampler, .imageView = r.normal.view, .imageLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL },
            .{ .sampler = r.sampler, .imageView = r.depth.view, .imageLayout = c.VK_IMAGE_LAYOUT_DEPTH_STENCIL_READ_ONLY_OPTIMAL },
            .{ .sampler = r.fxaa_sampler, .imageView = post_view, .imageLayout = c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL },
        };
        for (0..frames_in_flight) |f| {
            const binfo = c.VkDescriptorBufferInfo{ .buffer = r.ubo.buf, .offset = ubo_stride * f, .range = @sizeOf(gpu.FrameUbo) };
            var writes: [5]c.VkWriteDescriptorSet = undefined;
            writes[0] = std.mem.zeroInit(c.VkWriteDescriptorSet, .{ .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = r.sets[f], .dstBinding = 0, .descriptorCount = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER, .pBufferInfo = &binfo });
            for (0..4) |i| {
                writes[1 + i] = std.mem.zeroInit(c.VkWriteDescriptorSet, .{ .sType = c.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET, .dstSet = r.sets[f], .dstBinding = @as(u32, @intCast(i)) + 1, .descriptorCount = 1, .descriptorType = c.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .pImageInfo = &infos[i] });
            }
            d.UpdateDescriptorSets.?(dev, 5, &writes, 0, null);
        }
    }

    fn shaderModule(r: *Renderer, comptime bytes: []const u8) !c.VkShaderModule {
        const words = comptime spirvWords(bytes);
        var smci = std.mem.zeroInit(c.VkShaderModuleCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
            .codeSize = words.len * 4,
            .pCode = &words,
        });
        var m: c.VkShaderModule = null;
        try vk.check(r.ctx.dfns.CreateShaderModule.?(r.ctx.device, &smci, null, &m));
        return m;
    }

    fn createPipelines(r: *Renderer) !void {
        const d = &r.ctx.dfns;
        r.modules[0] = try r.shaderModule(gbuffer_vert);
        r.modules[1] = try r.shaderModule(gbuffer_frag);
        r.modules[2] = try r.shaderModule(light_vert);
        r.modules[3] = try r.shaderModule(light_frag);
        r.modules[4] = try r.shaderModule(fxaa_frag);

        const bind = c.VkVertexInputBindingDescription{ .binding = 0, .stride = @sizeOf(gpu.Vertex), .inputRate = c.VK_VERTEX_INPUT_RATE_VERTEX };
        const attrs = [2]c.VkVertexInputAttributeDescription{
            .{ .location = 0, .binding = 0, .format = c.VK_FORMAT_R32G32B32_SFLOAT, .offset = @offsetOf(gpu.Vertex, "pos") },
            .{ .location = 1, .binding = 0, .format = c.VK_FORMAT_R32G32B32_SFLOAT, .offset = @offsetOf(gpu.Vertex, "nrm") },
        };
        var vi_geo = std.mem.zeroInit(c.VkPipelineVertexInputStateCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
            .vertexBindingDescriptionCount = 1,
            .pVertexBindingDescriptions = &bind,
            .vertexAttributeDescriptionCount = 2,
            .pVertexAttributeDescriptions = &attrs,
        });
        var vi_none = std.mem.zeroInit(c.VkPipelineVertexInputStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO });
        var ia = std.mem.zeroInit(c.VkPipelineInputAssemblyStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = c.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST });
        var vp = std.mem.zeroInit(c.VkPipelineViewportStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .scissorCount = 1 });
        var rs_geo = std.mem.zeroInit(c.VkPipelineRasterizationStateCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .polygonMode = c.VK_POLYGON_MODE_FILL,
            .cullMode = c.VK_CULL_MODE_BACK_BIT,
            // Meshes are CCW from outside in a right-handed world; the Vulkan projection flips Y,
            // which (per the Vulkan spec's framebuffer-space definition) keeps them CCW.
            .frontFace = c.VK_FRONT_FACE_COUNTER_CLOCKWISE,
            .lineWidth = 1.0,
        });
        var rs_fs = rs_geo;
        rs_fs.cullMode = c.VK_CULL_MODE_NONE;
        var ms = std.mem.zeroInit(c.VkPipelineMultisampleStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = c.VK_SAMPLE_COUNT_1_BIT });
        var ds_on = std.mem.zeroInit(c.VkPipelineDepthStencilStateCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
            .depthTestEnable = c.VK_TRUE,
            .depthWriteEnable = c.VK_TRUE,
            .depthCompareOp = c.VK_COMPARE_OP_LESS,
        });
        const rgba = c.VK_COLOR_COMPONENT_R_BIT | c.VK_COLOR_COMPONENT_G_BIT | c.VK_COLOR_COMPONENT_B_BIT | c.VK_COLOR_COMPONENT_A_BIT;
        const blend_att = [3]c.VkPipelineColorBlendAttachmentState{
            std.mem.zeroInit(c.VkPipelineColorBlendAttachmentState, .{ .colorWriteMask = rgba }),
            std.mem.zeroInit(c.VkPipelineColorBlendAttachmentState, .{ .colorWriteMask = rgba }),
            std.mem.zeroInit(c.VkPipelineColorBlendAttachmentState, .{ .colorWriteMask = rgba }),
        };
        var cb2 = std.mem.zeroInit(c.VkPipelineColorBlendStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 2, .pAttachments = &blend_att });
        var cb1 = std.mem.zeroInit(c.VkPipelineColorBlendStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &blend_att });
        var cb3 = std.mem.zeroInit(c.VkPipelineColorBlendStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 3, .pAttachments = &blend_att });
        const dyn_states = [2]c.VkDynamicState{ c.VK_DYNAMIC_STATE_VIEWPORT, c.VK_DYNAMIC_STATE_SCISSOR };
        var dyn = std.mem.zeroInit(c.VkPipelineDynamicStateCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, .dynamicStateCount = 2, .pDynamicStates = &dyn_states });

        var stages_geo = [2]c.VkPipelineShaderStageCreateInfo{
            std.mem.zeroInit(c.VkPipelineShaderStageCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = c.VK_SHADER_STAGE_VERTEX_BIT, .module = r.modules[0], .pName = "main" }),
            std.mem.zeroInit(c.VkPipelineShaderStageCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = c.VK_SHADER_STAGE_FRAGMENT_BIT, .module = r.modules[1], .pName = "main" }),
        };
        var stages_light = [2]c.VkPipelineShaderStageCreateInfo{
            std.mem.zeroInit(c.VkPipelineShaderStageCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = c.VK_SHADER_STAGE_VERTEX_BIT, .module = r.modules[2], .pName = "main" }),
            std.mem.zeroInit(c.VkPipelineShaderStageCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = c.VK_SHADER_STAGE_FRAGMENT_BIT, .module = r.modules[3], .pName = "main" }),
        };
        var stages_fxaa = [2]c.VkPipelineShaderStageCreateInfo{
            std.mem.zeroInit(c.VkPipelineShaderStageCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = c.VK_SHADER_STAGE_VERTEX_BIT, .module = r.modules[2], .pName = "main" }),
            std.mem.zeroInit(c.VkPipelineShaderStageCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = c.VK_SHADER_STAGE_FRAGMENT_BIT, .module = r.modules[4], .pName = "main" }),
        };
        var infos = [3]c.VkGraphicsPipelineCreateInfo{
            std.mem.zeroInit(c.VkGraphicsPipelineCreateInfo, .{
                .sType = c.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                .stageCount = 2,
                .pStages = &stages_geo,
                .pVertexInputState = &vi_geo,
                .pInputAssemblyState = &ia,
                .pViewportState = &vp,
                .pRasterizationState = &rs_geo,
                .pMultisampleState = &ms,
                .pDepthStencilState = &ds_on,
                .pColorBlendState = &cb2,
                .pDynamicState = &dyn,
                .layout = r.pipe_layout,
                .renderPass = r.gbuf_rp,
                .subpass = 0,
            }),
            std.mem.zeroInit(c.VkGraphicsPipelineCreateInfo, .{
                .sType = c.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                .stageCount = 2,
                .pStages = &stages_light,
                .pVertexInputState = &vi_none,
                .pInputAssemblyState = &ia,
                .pViewportState = &vp,
                .pRasterizationState = &rs_fs,
                .pMultisampleState = &ms,
                .pColorBlendState = &cb3,
                .pDynamicState = &dyn,
                .layout = r.pipe_layout,
                .renderPass = r.light_rp,
                .subpass = 0,
            }),
            std.mem.zeroInit(c.VkGraphicsPipelineCreateInfo, .{
                .sType = c.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                .stageCount = 2,
                .pStages = &stages_fxaa,
                .pVertexInputState = &vi_none,
                .pInputAssemblyState = &ia,
                .pViewportState = &vp,
                .pRasterizationState = &rs_fs,
                .pMultisampleState = &ms,
                .pColorBlendState = &cb1,
                .pDynamicState = &dyn,
                .layout = r.pipe_layout,
                .renderPass = r.fxaa_rp,
                .subpass = 0,
            }),
        };
        var pipes: [3]c.VkPipeline = .{ null, null, null };
        try vk.check(d.CreateGraphicsPipelines.?(r.ctx.device, null, 3, &infos, null, &pipes));
        r.gbuf_pipe = pipes[0];
        r.light_pipe = pipes[1];
        r.fxaa_pipe = pipes[2];
    }

    fn createGeometry(r: *Renderer) !void {
        const m = meshes.built.data;
        const vbytes = @as(u64, m.vertex_count) * @sizeOf(gpu.Vertex);
        const ibytes = @as(u64, m.index_count) * @sizeOf(u16);
        r.index_offset = std.mem.alignForward(u64, vbytes, 16);
        r.geom = try vk.createBuffer(r.ctx, r.index_offset + ibytes, c.VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | c.VK_BUFFER_USAGE_INDEX_BUFFER_BIT, c.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | c.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT, true);
        const dst = r.geom.ptr.?;
        @memcpy(dst[0..vbytes], std.mem.sliceAsBytes(m.vertices[0..m.vertex_count]));
        @memcpy(dst[r.index_offset..][0..ibytes], std.mem.sliceAsBytes(m.indices[0..m.index_count]));
    }

    fn createFrameObjects(r: *Renderer) !void {
        const d = &r.ctx.dfns;
        var cpci = std.mem.zeroInit(c.VkCommandPoolCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .flags = c.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queueFamilyIndex = r.ctx.queue_family,
        });
        try vk.check(d.CreateCommandPool.?(r.ctx.device, &cpci, null, &r.cmd_pool));
        var cbai = std.mem.zeroInit(c.VkCommandBufferAllocateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
            .commandPool = r.cmd_pool,
            .level = c.VK_COMMAND_BUFFER_LEVEL_PRIMARY,
            .commandBufferCount = frames_in_flight,
        });
        try vk.check(d.AllocateCommandBuffers.?(r.ctx.device, &cbai, &r.cmds));
        var fci = std.mem.zeroInit(c.VkFenceCreateInfo, .{ .sType = c.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO, .flags = c.VK_FENCE_CREATE_SIGNALED_BIT });
        for (&r.fences) |*f| try vk.check(d.CreateFence.?(r.ctx.device, &fci, null, f));
    }

    /// Level geometry never changes: build its push constants once.
    fn buildStaticDraws(r: *Renderer) void {
        const lvl = &level_mod.level;
        const cube = meshes.built.cube;
        const wedge = meshes.built.wedge;
        var n: usize = 0;
        for (lvl.boxSlice()) |b| {
            const size = b.max - b.min;
            const center = (b.max + b.min) * math.splat3(0.5);
            r.statics[n] = .{ .push = makePush(center, math.Quat.identity, size, b.color, b.grid), .mesh = cube };
            n += 1;
        }
        for (lvl.rampSlice()) |rp| {
            // wedge: unit footprint, height 0..1, rises along +Z; yaw turns +Z into the ramp direction
            const scale: math.Vec3 = .{ rp.width, rp.rise, rp.run };
            r.statics[n] = .{ .push = makePush(.{ rp.x, rp.y0, rp.z }, math.Quat.fromYaw(rp.yaw()), scale, rp.color, false), .mesh = wedge };
            n += 1;
        }
        // A smooth, dense metallic-looking sphere in front of spawn for specular testing.
        var specular = makePush(.{ 0, 0.85, -3.0 }, math.Quat.identity, .{ 0.85, 0.85, 0.85 }, .{ 0.72, 0.76, 0.82 }, false);
        specular.params[2] = 0.9;
        r.statics[n] = .{ .push = specular, .mesh = meshes.built.sphere };
        n += 1;
        r.static_count = n;
    }

    // ---------------------------------------------------------------------------------------
    /// Register an image to render into (an OpenXR swapchain image, or the headless target).
    /// It must be `target_format`, `wide_w x eye_h`, with COLOR_ATTACHMENT usage. Returns its index.
    pub fn addTarget(r: *Renderer, image: c.VkImage) !u32 {
        if (r.target_count >= max_targets) return error.Vulkan;
        const view = try vk.createView(r.ctx, image, target_format, c.VK_IMAGE_ASPECT_COLOR_BIT);
        var v = view;
        var fci = std.mem.zeroInit(c.VkFramebufferCreateInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_FRAMEBUFFER_CREATE_INFO,
            .renderPass = r.fxaa_rp,
            .attachmentCount = 1,
            .pAttachments = &v,
            .width = r.wide_w,
            .height = r.eye_h,
            .layers = 1,
        });
        var fb: c.VkFramebuffer = null;
        try vk.check(r.ctx.dfns.CreateFramebuffer.?(r.ctx.device, &fci, null, &fb));
        r.targets[r.target_count] = .{ .image = image, .view = view, .fb = fb };
        r.target_count += 1;
        return r.target_count - 1;
    }

    fn writeFrameUbo(r: *Renderer, slot: u32, scene: *const Scene) void {
        // OpenXR supplies each eye's independent pose and asymmetric FOV. These view
        // transforms already account for canted Quest optics; do not rotate screen-space jitter again.
        var u: gpu.FrameUbo = undefined;
        for (0..2) |e| {
            const eye = scene.eyes[e];
            const view = math.Mat4.fromPose(eye.pos, eye.rot).rigidInverse();
            var proj = math.Mat4.projectionFov(eye.fov[0], eye.fov[1], eye.fov[2], eye.fov[3], 0.05, 200.0);
            if (r.fsr_enabled) {
                const jitter_ndc_x = 2.0 * r.fsr_jitter[0] / @as(f32, @floatFromInt(r.eye_w));
                const jitter_ndc_y = -2.0 * r.fsr_jitter[1] / @as(f32, @floatFromInt(r.eye_h));
                proj.c[2][0] -= jitter_ndc_x;
                proj.c[2][1] -= jitter_ndc_y;
            }
            const vp = proj.mul(view);
            const inv = vp.inverse();
            inline for (0..4) |k| {
                u.vp[e * 4 + k] = vp.c[k];
                u.inv_vp[e * 4 + k] = inv.c[k];
            }
            u.eye_pos[e] = .{ eye.pos[0], eye.pos[1], eye.pos[2], 1 };
        }
        const s = math.normalize3(scene.sun_dir);
        u.sun_dir = .{ s[0], s[1], s[2], 0 };
        u.sun_color = .{ 1.5, 1.4, 1.25, 0 };
        const w: f32 = @floatFromInt(r.wide_w);
        const h: f32 = @floatFromInt(r.eye_h);
        u.screen = .{ w, h, 1.0 / w, 1.0 / h };
        for (0..2) |e| {
            const base = e * 4;
            const prev = if (r.has_previous_vp) r.previous_vp[e] else blk: {
                var current: math.Mat4 = undefined;
                inline for (0..4) |k| current.c[k] = u.vp[base + k];
                break :blk current;
            };
            inline for (0..4) |k| u.prev_vp[base + k] = prev.c[k];
            var current: math.Mat4 = undefined;
            inline for (0..4) |k| current.c[k] = u.vp[base + k];
            r.previous_vp[e] = current;
        }
        r.has_previous_vp = true;
        const dst: *gpu.FrameUbo = @ptrCast(@alignCast(r.ubo.ptr.? + ubo_stride * slot));
        dst.* = u;
    }

    fn setEyeViewport(r: *Renderer, cmd: c.VkCommandBuffer, eye: u32) void {
        const x: f32 = @floatFromInt(eye * r.eye_w);
        const vp = c.VkViewport{ .x = x, .y = 0, .width = @floatFromInt(r.eye_w), .height = @floatFromInt(r.eye_h), .minDepth = 0, .maxDepth = 1 };
        const sc = c.VkRect2D{ .offset = .{ .x = @intCast(eye * r.eye_w), .y = 0 }, .extent = .{ .width = r.eye_w, .height = r.eye_h } };
        r.ctx.dfns.CmdSetViewport.?(cmd, 0, 1, &vp);
        r.ctx.dfns.CmdSetScissor.?(cmd, 0, 1, &sc);
    }

    fn drawOne(r: *Renderer, cmd: c.VkCommandBuffer, push: *gpu.ObjPush, mesh: meshes.Mesh, eye: u32) void {
        push.params[1] = @floatFromInt(eye);
        const d = &r.ctx.dfns;
        d.CmdPushConstants.?(cmd, r.pipe_layout, c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT, 0, @sizeOf(gpu.ObjPush), push);
        d.CmdDrawIndexed.?(cmd, mesh.index_count, 1, mesh.first_index, mesh.vertex_offset, 0);
    }

    /// Renders one stereo frame into target `target_index` and submits it.
    /// `readback`: optional host buffer (wide_w*eye_h*4 bytes) to copy the finished image into
    /// (headless screenshots). Blocks until the frame slot's previous use has finished.
    pub fn drawFrame(r: *Renderer, target_index: u32, scene: *const Scene, readback: ?c.VkBuffer) !void {
        const d = &r.ctx.dfns;
        const dev = r.ctx.device;
        const slot = r.frame % frames_in_flight;
        r.frame +%= 1;

        try vk.check(d.WaitForFences.?(dev, 1, &r.fences[slot], c.VK_TRUE, std.math.maxInt(u64)));
        try vk.check(d.ResetFences.?(dev, 1, &r.fences[slot]));
        r.updateFsrJitter();
        r.writeFrameUbo(slot, scene);

        const cmd = r.cmds[slot];
        try vk.check(d.ResetCommandBuffer.?(cmd, 0));
        var bi = std.mem.zeroInit(c.VkCommandBufferBeginInfo, .{ .sType = c.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = c.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT });
        try vk.check(d.BeginCommandBuffer.?(cmd, &bi));

        // ---------------- pass 1: G-buffer ----------------
        var clears = [3]c.VkClearValue{
            .{ .color = .{ .float32 = .{ 0, 0, 0, 0 } } },
            .{ .color = .{ .float32 = .{ 0.5, 0.5, 0.5, 0 } } },
            .{ .depthStencil = .{ .depth = 1.0, .stencil = 0 } },
        };
        var rpbi = std.mem.zeroInit(c.VkRenderPassBeginInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = r.gbuf_rp,
            .framebuffer = r.gbuf_fb,
            .renderArea = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = r.wide_w, .height = r.eye_h } },
            .clearValueCount = 3,
            .pClearValues = &clears,
        });
        d.CmdBeginRenderPass.?(cmd, &rpbi, c.VK_SUBPASS_CONTENTS_INLINE);
        d.CmdBindPipeline.?(cmd, c.VK_PIPELINE_BIND_POINT_GRAPHICS, r.gbuf_pipe);
        d.CmdBindDescriptorSets.?(cmd, c.VK_PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, &r.sets[slot], 0, null);
        const vb = [1]c.VkBuffer{r.geom.buf};
        const vo = [1]c.VkDeviceSize{0};
        d.CmdBindVertexBuffers.?(cmd, 0, 1, &vb, &vo);
        d.CmdBindIndexBuffer.?(cmd, r.geom.buf, r.index_offset, c.VK_INDEX_TYPE_UINT16);

        // Hand blocks (dynamic): built once per frame, drawn per eye.
        var hand_draws: [2]Draw = undefined;
        var hand_n: usize = 0;
        for (scene.hands, 0..) |maybe, i| {
            if (maybe) |p| {
                // The block sits slightly in front of the grip point, along the hand's forward (-Z).
                const centre = p.pos + p.rot.rotate(.{ 0, 0, -hand_size[2] * 0.35 });
                const col = hand_colors[i];
                var hand_push = makePush(centre, p.rot, hand_size, .{ col[0], col[1], col[2] }, false);
                hand_push.params[3] = 1.0; // moving hands use the FSR reactive mask instead of stale static motion
                hand_draws[hand_n] = .{ .push = hand_push, .mesh = meshes.built.cube };
                hand_n += 1;
            }
        }
        for (0..2) |eye| {
            const e: u32 = @intCast(eye);
            r.setEyeViewport(cmd, e);
            for (r.statics[0..r.static_count]) |*s| {
                var p = s.push;
                r.drawOne(cmd, &p, s.mesh, e);
            }
            for (hand_draws[0..hand_n]) |*h| {
                var p = h.push;
                r.drawOne(cmd, &p, h.mesh, e);
            }
        }
        d.CmdEndRenderPass.?(cmd);

        // ---------------- pass 2: lighting ----------------
        const tgt = r.targets[target_index];
        var lrpbi = std.mem.zeroInit(c.VkRenderPassBeginInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = r.light_rp,
            .framebuffer = r.light_fb,
            .renderArea = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = r.wide_w, .height = r.eye_h } },
        });
        d.CmdBeginRenderPass.?(cmd, &lrpbi, c.VK_SUBPASS_CONTENTS_INLINE);
        d.CmdBindPipeline.?(cmd, c.VK_PIPELINE_BIND_POINT_GRAPHICS, r.light_pipe);
        d.CmdBindDescriptorSets.?(cmd, c.VK_PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, &r.sets[slot], 0, null);
        for (0..2) |eye| {
            const e: u32 = @intCast(eye);
            r.setEyeViewport(cmd, e);
            var lp: gpu.LightPush = .{ .params = .{ @floatFromInt(e), 0, 0, 0 } };
            d.CmdPushConstants.?(cmd, r.pipe_layout, c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT, 0, @sizeOf(gpu.LightPush), &lp);
            d.CmdDraw.?(cmd, 3, 1, 0, 0);
        }
        d.CmdEndRenderPass.?(cmd);

        // ---------------- pass 2.5: AMD FSR temporal Native AA ----------------
        if (comptime builtin.os.tag == .windows) {
            if (r.fsr_enabled) {
            var input_barrier = std.mem.zeroInit(c.VkImageMemoryBarrier, .{
                .sType = @as(c.VkStructureType, @intCast(c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER)),
                .srcAccessMask = if (r.fsr_output_initialized) @as(c.VkAccessFlags, @intCast(c.VK_ACCESS_SHADER_READ_BIT)) else @as(c.VkAccessFlags, 0),
                .dstAccessMask = @as(c.VkAccessFlags, @intCast(c.VK_ACCESS_SHADER_WRITE_BIT)),
                .oldLayout = @as(c.VkImageLayout, @intCast(if (r.fsr_output_initialized) c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL else c.VK_IMAGE_LAYOUT_UNDEFINED)),
                .newLayout = @as(c.VkImageLayout, @intCast(c.VK_IMAGE_LAYOUT_GENERAL)),
                .srcQueueFamilyIndex = @as(u32, @intCast(c.VK_QUEUE_FAMILY_IGNORED)),
                .dstQueueFamilyIndex = @as(u32, @intCast(c.VK_QUEUE_FAMILY_IGNORED)),
                .image = r.fsr_output.img,
                .subresourceRange = .{ .aspectMask = @as(c.VkImageAspectFlags, @intCast(c.VK_IMAGE_ASPECT_COLOR_BIT)), .baseMipLevel = 0, .levelCount = 1, .baseArrayLayer = 0, .layerCount = 1 },
            });
            d.CmdPipelineBarrier.?(cmd,
                if (r.fsr_output_initialized) c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT else c.VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,
                c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, 0, 0, null, 0, null, 1, &input_barrier);
            const eye_fov = scene.eyes[0].fov[2] - scene.eyes[0].fov[3];
            const dispatch_result = c.zigvrFsrDispatch(&r.fsr, cmd, r.final_color.img, r.depth.img, r.motion.img, r.reactive.img, r.fsr_output.img, r.wide_w, r.eye_h, r.fsr_jitter[0], r.fsr_jitter[1], scene.frame_time_ms, eye_fov, if (r.frame <= 1 or scene.frame_time_ms > 50.0) 1 else 0);
            if (dispatch_result != c.FFX_API_RETURN_OK) {
                std.log.err("FSR dispatch failed (code {d})", .{dispatch_result});
                return error.FsrDispatch;
            }
            var out_barrier = std.mem.zeroInit(c.VkImageMemoryBarrier, .{
                .sType = @as(c.VkStructureType, @intCast(c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER)),
                .srcAccessMask = @as(c.VkAccessFlags, @intCast(c.VK_ACCESS_SHADER_WRITE_BIT)),
                .dstAccessMask = @as(c.VkAccessFlags, @intCast(c.VK_ACCESS_SHADER_READ_BIT)),
                .oldLayout = @as(c.VkImageLayout, @intCast(c.VK_IMAGE_LAYOUT_GENERAL)),
                .newLayout = @as(c.VkImageLayout, @intCast(c.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL)),
                .srcQueueFamilyIndex = @as(u32, @intCast(c.VK_QUEUE_FAMILY_IGNORED)),
                .dstQueueFamilyIndex = @as(u32, @intCast(c.VK_QUEUE_FAMILY_IGNORED)),
                .image = r.fsr_output.img,
                .subresourceRange = .{ .aspectMask = @as(c.VkImageAspectFlags, @intCast(c.VK_IMAGE_ASPECT_COLOR_BIT)), .baseMipLevel = 0, .levelCount = 1, .baseArrayLayer = 0, .layerCount = 1 },
            });
            d.CmdPipelineBarrier.?(cmd, c.VK_PIPELINE_STAGE_COMPUTE_SHADER_BIT, c.VK_PIPELINE_STAGE_FRAGMENT_SHADER_BIT, 0, 0, null, 0, null, 1, &out_barrier);
            r.fsr_output_initialized = true;
            }
        }

        // ---------------- pass 3: FXAA / final copy ----------------
        var frpbi = std.mem.zeroInit(c.VkRenderPassBeginInfo, .{
            .sType = c.VK_STRUCTURE_TYPE_RENDER_PASS_BEGIN_INFO,
            .renderPass = r.fxaa_rp,
            .framebuffer = tgt.fb,
            .renderArea = .{ .offset = .{ .x = 0, .y = 0 }, .extent = .{ .width = r.wide_w, .height = r.eye_h } },
        });
        d.CmdBeginRenderPass.?(cmd, &frpbi, c.VK_SUBPASS_CONTENTS_INLINE);
        d.CmdBindPipeline.?(cmd, c.VK_PIPELINE_BIND_POINT_GRAPHICS, r.fxaa_pipe);
        d.CmdBindDescriptorSets.?(cmd, c.VK_PIPELINE_BIND_POINT_GRAPHICS, r.pipe_layout, 0, 1, &r.sets[slot], 0, null);
        for (0..2) |eye| {
            const e: u32 = @intCast(eye);
            r.setEyeViewport(cmd, e);
            var fp: gpu.LightPush = .{ .params = .{ @floatFromInt(e), if (r.fsr_enabled) 1 else 0, 0, 0 } };
            d.CmdPushConstants.?(cmd, r.pipe_layout, c.VK_SHADER_STAGE_VERTEX_BIT | c.VK_SHADER_STAGE_FRAGMENT_BIT, 0, @sizeOf(gpu.LightPush), &fp);
            d.CmdDraw.?(cmd, 3, 1, 0, 0);
        }
        d.CmdEndRenderPass.?(cmd);

        if (readback) |buf| {
            // COLOR_ATTACHMENT_OPTIMAL -> TRANSFER_SRC, copy, leave in TRANSFER_SRC.
            var barrier = std.mem.zeroInit(c.VkImageMemoryBarrier, .{
                .sType = @as(c.VkStructureType, @intCast(c.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER)),
                .srcAccessMask = c.VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
                .dstAccessMask = c.VK_ACCESS_TRANSFER_READ_BIT,
                .oldLayout = c.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
                .newLayout = c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,
                .srcQueueFamilyIndex = @as(u32, @intCast(c.VK_QUEUE_FAMILY_IGNORED)),
                .dstQueueFamilyIndex = @as(u32, @intCast(c.VK_QUEUE_FAMILY_IGNORED)),
                .image = tgt.image,
                .subresourceRange = .{ .aspectMask = @as(c.VkImageAspectFlags, @intCast(c.VK_IMAGE_ASPECT_COLOR_BIT)), .baseMipLevel = 0, .levelCount = 1, .baseArrayLayer = 0, .layerCount = 1 },
            });
            d.CmdPipelineBarrier.?(cmd, c.VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, c.VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, null, 0, null, 1, &barrier);
            const region = c.VkBufferImageCopy{
                .bufferOffset = 0,
                .bufferRowLength = 0,
                .bufferImageHeight = 0,
                .imageSubresource = .{ .aspectMask = @as(c.VkImageAspectFlags, @intCast(c.VK_IMAGE_ASPECT_COLOR_BIT)), .mipLevel = 0, .baseArrayLayer = 0, .layerCount = 1 },
                .imageOffset = .{ .x = 0, .y = 0, .z = 0 },
                .imageExtent = .{ .width = r.wide_w, .height = r.eye_h, .depth = 1 },
            };
            d.CmdCopyImageToBuffer.?(cmd, tgt.image, c.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &region);
        }
        try vk.check(d.EndCommandBuffer.?(cmd));

        var si = std.mem.zeroInit(c.VkSubmitInfo, .{ .sType = c.VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &cmd });
        try vk.check(d.QueueSubmit.?(r.ctx.queue, 1, &si, r.fences[slot]));
    }

    /// Wait for this frame's submission before OpenXR releases its swapchain image.
    /// OpenXR must not hand the image to the compositor while Vulkan is still writing it.
    pub fn waitFrameComplete(r: *Renderer) !void {
        if (r.frame == 0) return;
        const slot = (r.frame - 1) % frames_in_flight;
        try vk.check(r.ctx.dfns.WaitForFences.?(r.ctx.device, 1, &r.fences[slot], c.VK_TRUE, std.math.maxInt(u64)));
    }

    /// Wait for all submitted work (used before reading back / destroying).
    pub fn waitIdle(r: *Renderer) void {
        _ = r.ctx.dfns.DeviceWaitIdle.?(r.ctx.device);
    }

    pub fn deinit(r: *Renderer) void {
        const d = &r.ctx.dfns;
        const dev = r.ctx.device;
        r.waitIdle();
        for (r.targets[0..r.target_count]) |t| {
            if (t.fb != null) d.DestroyFramebuffer.?(dev, t.fb, null);
            if (t.view != null) d.DestroyImageView.?(dev, t.view, null);
        }
        for (r.fences) |f| if (f != null) d.DestroyFence.?(dev, f, null);
        if (r.cmd_pool != null) d.DestroyCommandPool.?(dev, r.cmd_pool, null);
        if (r.gbuf_pipe != null) d.DestroyPipeline.?(dev, r.gbuf_pipe, null);
        if (r.light_pipe != null) d.DestroyPipeline.?(dev, r.light_pipe, null);
        if (r.fxaa_pipe != null) d.DestroyPipeline.?(dev, r.fxaa_pipe, null);
        for (r.modules) |m| if (m != null) d.DestroyShaderModule.?(dev, m, null);
        vk.destroyBuffer(r.ctx, &r.geom);
        vk.destroyBuffer(r.ctx, &r.ubo);
        if (comptime builtin.os.tag == .windows) {
            if (r.fsr_enabled) c.zigvrFsrClose(&r.fsr);
        }
        if (r.pool != null) d.DestroyDescriptorPool.?(dev, r.pool, null);
        if (r.pipe_layout != null) d.DestroyPipelineLayout.?(dev, r.pipe_layout, null);
        if (r.set_layout != null) d.DestroyDescriptorSetLayout.?(dev, r.set_layout, null);
        if (r.sampler != null) d.DestroySampler.?(dev, r.sampler, null);
        if (r.fxaa_sampler != null) d.DestroySampler.?(dev, r.fxaa_sampler, null);
        if (r.gbuf_fb != null) d.DestroyFramebuffer.?(dev, r.gbuf_fb, null);
        if (r.light_fb != null) d.DestroyFramebuffer.?(dev, r.light_fb, null);
        if (r.gbuf_rp != null) d.DestroyRenderPass.?(dev, r.gbuf_rp, null);
        if (r.light_rp != null) d.DestroyRenderPass.?(dev, r.light_rp, null);
        if (r.fxaa_rp != null) d.DestroyRenderPass.?(dev, r.fxaa_rp, null);
        vk.destroyImage(r.ctx, &r.albedo);
        vk.destroyImage(r.ctx, &r.normal);
        vk.destroyImage(r.ctx, &r.depth);
        vk.destroyImage(r.ctx, &r.final_color);
        vk.destroyImage(r.ctx, &r.motion);
        vk.destroyImage(r.ctx, &r.reactive);
        vk.destroyImage(r.ctx, &r.fsr_output);
    }
};
