# AGENTS.md: handoff notes for the next agent / contributor

Read this first. Goal of the project (from the owner): a **from-scratch VR player controller in Zig, no game
engine, for the VDXR (Virtual Desktop OpenXR) runtime, Vulkan deferred rendering, optimised**. v0.1 scope was:
grid scene with steps and slopes, floating hand blocks, simple joystick movement, **no physics rig / body yet**.

## Status at handoff

| Area | State |
|---|---|
| Math, level, player controller, meshes | done, **15 unit tests pass** (`zig build test`) |
| Shaders (Zig -> SPIR-V) | done, `spirv-val` clean, Khronos validation layer clean |
| Deferred renderer | done, verified by `--headless` screenshots on llvmpipe with validation |
| OpenXR integration | done, **verified end to end against Monado** (Linux): both discovery routes, 300 stereo frames, clean session shutdown, validation clean |
| Windows cross-build | builds (`x86_64-windows-gnu`, ~730 KB exe) |
| **Real VDXR + headset run** | **NOT TESTED**: no Windows / headset / Virtual Desktop was available. See "Risks on real hardware". |
| Real-controller feel (stick sign, deadzone, comfort) | NOT TESTED on hardware (logic is unit tested) |

## How to verify things (do this before and after every change)

```sh
export PATH=<dir containing zig 0.17.1>:$PATH
zig build test --summary all                      # 15 tests
zig build shaders && for f in zig-out/shaders/*.spv; do spirv-val --target-env vulkan1.2 $f; done
zig build -Dtarget=x86_64-windows-gnu             # must stay green
./zig-out/bin/zigvr --headless --validate --out /tmp/a.ppm   # exit code 2 = validation errors
./zig-out/bin/zigvr --headless --at -4,0,-2 --move 0,1 --sim 3.2   # expect rig y = 1.200 (on the platform)
```
Looking at the PPM (convert to PNG with PIL) is the fastest renderer check.

**Testing the OpenXR path without a headset (works on Linux, what I did):**
```sh
sudo apt install monado-service libopenxr-loader1 mesa-vulkan-drivers vulkan-validationlayers
# monado needs a pollable stdin (a pipe, not /dev/null) and the NULL compositor + simulated HMD:
( setsid bash -c 'tail -f /dev/null | XRT_COMPOSITOR_NULL=1 SIMULATED_ENABLE=1 XRT_DEBUG_GUI=0 monado-service' >monado.log 2>&1 & )
XR_RUNTIME_JSON=/usr/share/openxr/1/openxr_monado.json ./zig-out/bin/zigvr --validate --max-frames 300
XR_RUNTIME_JSON=... ./zig-out/bin/zigvr --xr-loader --max-frames 100     # the loader route
```
(Env var names matter: `XRT_COMPOSITOR_NULL`, not `..._FORCE_NULL`; the wrong one made monado crash.)
Monado's own OpenXR validation found a real bug in my code (action subaction paths), so it is worth running.

## Architecture (one paragraph per file)

* `build.zig`: shaders are separate `addObject` compiles for target `spirv32-vulkan` (`-fno-llvm`, cpu
  `vulkan_v1_2`), embedded with `addAnonymousImport` + `@embedFile`. C headers go through `addTranslateC`
  (`src/c.h`, includes in `third_party/include`). Default optimize mode is `.fast`.
* `math.zig`: Vec/Quat/Mat4. **Column-major, right-handed, -Z forward, Vulkan depth 0..1, clip-space Y down.**
  `projectionFov` takes OpenXR half-angles and already includes the Vulkan Y flip.
* `level.zig`: the test level, built at comptime into fixed arrays. Single source of truth for rendering AND
  collision (`supportHeight(x,z,radius)` = highest walkable surface under the player cylinder; steep ramps are horizontal blockers queried separately with `overlapsUnwalkableRamp`).
* `player.zig`: locomotion. Pure Zig, no GPU/XR. The rig (tracking-space origin) moves; world = rig_pos + Ry(yaw)*stage_pose.
  Collision body = head XZ. Step-up is rate-limited (`climb_speed`) so stairs do not "pop". See tests at the bottom.
* `app.zig`: `Tracking` (stage-space eyes/fov/hands/sticks) -> `App.step` -> `renderer.Scene` (world space).
* `renderer.zig`: pass 1 G-buffer (albedo R8G8B8A8_SRGB, normal A2B10G10R10, depth D32), pass 2 lighting into the
  target. Both eyes in one wide image (viewport/scissor per eye). 2 frames in flight, UBO ring, push constants
  (128 B) per object. Static level push constants are prebuilt in `buildStaticDraws`.
* `shaders/*.zig`: vertex/fragment shaders in Zig. Shared structs live in `gpu_types.zig` (twin definitions,
  host = plain `struct`, GPU = `extern struct`; host asserts the offsets).
* `vk.zig`: runtime-loaded Vulkan (`vulkan-1.dll` / `libvulkan.so.1`), function tables, headless bootstrap, validation hook.
* `xr.zig`: finds the runtime manifest, loads the runtime, calls `xrNegotiateLoaderRuntimeInterface` itself
  (no loader needed), `XR_KHR_vulkan_enable2` device creation, session/actions/spaces/swapchain, frame loop.
* `headless.zig`: simulated head/hands + PPM readback. Same renderer and player code as VR.

## Conventions to keep

* Comments explain WHY and carry the hand-off info; keep them current. No per-frame allocation in the hot path.
* New CPU<->GPU data goes in `gpu_types.zig` (both twins + offset asserts), then check
  `spirv-dis ... | grep -E "Offset|ArrayStride"`.
* Keep `src/player.zig` and `src/level.zig` free of GPU/XR imports so they stay unit-testable.
* Every behaviour change in locomotion gets a test in `player.zig`.

## Zig 0.17.1 gotchas I hit (this is a new, changing toolchain)

* `std.process.Init` main: `pub fn main(init: std.process.Init) !u8`, args via `init.minimal.args.toSlice(init.arena.allocator())`.
* Optimize enum is `.debug/.safe/.fast/.small`. `standardOptimizeOption(.{.preferred_optimize_mode=...})` only applies with `-Drelease`; build.zig uses its own `-Doptimize` option with default `.fast`.
* `std.meta.fields` is removed; use `@typeInfo(T).@"struct".field_names`.
* `@Vector` is not allowed in host `extern struct` (but is on the SPIR-V target) hence the twin structs in `gpu_types.zig`.
* Zig's SPIR-V backend emits `OpSource` language 12 and `ArrayStride` on block pointers, which the Khronos validation
  layer's bundled spirv-val rejects/warns about. `renderer.zig: sanitizeSpirv` patches both at comptime.
* Shader syntax used: `@extern(*addrspace(.uniform) const T, .{ .name, .decoration = .{ .descriptor = .{ .set, .binding } } })`,
  `extern const pc: T addrspace(.push_constant)`, `callconv(.spirv_vertex)` / `callconv(.{ .spirv_fragment = .{} })`, `std.spirv.imageSampleImplicitLod`.
  Input attachments are not expressible, so the lighting pass uses sampled images.
* translate-c: struct fields named `type` must be written `.@"type" = ...`; use `std.mem.zeroInit(c.VkX, .{...})`.
* Windows externs use `callconv(.winapi)`.

## Risks on real hardware (verify first when a headset is available)

1. **VDXR specifics** (from reading its source): it requires an exact negotiation (`maxInterfaceVersion == 1`, struct sizes),
   an instance API version `1.x` with minor <= 1 (we request 1.0.0), and offers `XR_KHR_vulkan_enable(2)`. All handled, but the
   Windows registry/`LoadLibraryExA` discovery in `xr.zig` has only been compiled, not run. If it fails, try `--xr-loader`
   with a side-by-side `openxr_loader.dll`, and read `%ProgramData%\Virtual Desktop\OpenXR.log`.
2. Swapchain format: we require `VK_FORMAT_R8G8B8A8_SRGB` (43); if VDXR does not list it, `createSwapchain` errors.
   Easy fix: make `renderer.target_format` follow what the runtime offers (a B8G8R8A8_SRGB variant).
3. Controller bindings: Quest through Virtual Desktop should appear as `oculus/touch_controller`. If sticks do nothing,
   log `xrGetCurrentInteractionProfile`. Stick-Y sign follows the OpenXR spec (up = +1 = forward).
4. Grip pose axes: hand blocks extend along the grip's -Z; adjust `hand_size` / the 0.35 offset in `renderer.zig` if they look off.
5. Comfort: no vignette, no smoothing of head height on steps beyond `climb_speed`. Tune `Config` in `player.zig`.

## Known limitations / deliberate simplifications

* Player collision is a single cylinder driven by head XZ; no ceilings, no head-vs-wall, no slope sliding, no jumping.
* Level is axis-aligned boxes + straight ramps only. Collision uses 9 samples per cylinder; walls thinner than the
  cylinder or very sharp inner corners could be glitchy.
* One directional light, no shadows, no transparency, no MSAA (deferred): add FXAA/TAA or a post pass if edges look rough.
* Both eyes are drawn with two draw calls per object (no multiview yet).

## Next steps (suggested order)

1. Run on real VDXR; fix whatever the log shows (see risks). Add `xrGetCurrentInteractionProfile` logging.
2. Choose the swapchain format from what the runtime offers (risk 2).
3. Comfort options: vignette while moving, smooth-turn toggle, configurable speed (a tiny config file or flags).
4. Hand/controller buttons: grab/trigger actions, then the **physics rig / body** that the owner wants next
   (replace `Player`'s cylinder with a body that the hands can push; keep `level.zig` as the world).
5. Performance: Vulkan multiview (`VK_KHR_multiview`, core in 1.1) to draw both eyes in one pass, frustum culling,
   device-local geometry via staging, fixed foveation (Quest via VDXR supports it at the runtime level), GPU timestamps.
6. Rendering: depth layer submission (`XR_KHR_composition_layer_depth`), shadows, more lights (tiled).
7. CI: GitHub Actions running `zig build test`, the Windows cross-build, and `--headless --validate` under lavapipe.
