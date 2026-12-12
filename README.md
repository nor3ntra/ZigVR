# ZigVR

A from-scratch **VR player controller in Zig**: no game engine, **Vulkan deferred rendering**, **OpenXR for
the Virtual Desktop runtime (VDXR)**. Everything, including the GPU shaders, is Zig.

![headless stereo render](docs/headless-stereo.png)

*(Both eyes side by side, rendered by `--headless` on a software GPU: grid floor, 0.15 m staircase, step-height
ladder, a 0.6 m wall, and 15 / 30 / 50 degree ramps. The two small blocks at the bottom are the hands.)*

## What it does (v0.1)

* Test level: a 100 x 100 m metre-grid floor with **steps and slopes** to test locomotion
  (see "Test level" below).
* **Hands** are floating blocks tracked to the controllers' grip poses (blue = left, orange = right).
* **Locomotion**: left thumbstick moves relative to where your head faces, right thumbstick does 30 degree snap
  turns. Steps up to 0.30 m are climbed (smoothed), steeper ledges and slopes above 40 degrees are walls,
  and you fall off edges. There is **no physics rig or body yet**: the player is a vertical cylinder at your
  head's XZ position and head/hands are not collision checked.
* **Renderer**: Vulkan 1.2 deferred shading: G-buffer pass (albedo, normal, depth) then a lighting pass that
  rebuilds world position from depth (sun + hemisphere ambient + fog + ACES tonemap) straight into the OpenXR
  swapchain. Both eyes share one wide swapchain, 2 frames in flight.

## Build

Requires **Zig 0.17.1** (https://ziglang.org/download/). Nothing else: no Vulkan SDK, no OpenXR loader, no
glslc.

```sh
zig build                                   # native, optimised (ReleaseFast is the default)
zig build -Dtarget=x86_64-windows-gnu       # the VDXR / Windows build -> zig-out/bin/zigvr.exe
zig build test                              # unit tests (math, level, player, meshes)
zig build shaders                           # compile only the shaders to zig-out/shaders/*.spv
zig build fsr-runtime                       # Windows: install AMD FSR SDK 2.4.0 Vulkan DLLs for Native AA integration
```

## Run

**In VR on Windows (VDXR):** install Virtual Desktop, enable *OpenXR runtime = Virtual Desktop* in its
settings (this registers VDXR as the active runtime), start streaming, then run `zigvr.exe`.
The exe finds VDXR through the Windows registry (`HKLM\SOFTWARE\Khronos\OpenXR\1\ActiveRuntime`), loads it and
negotiates directly, so no `openxr_loader.dll` is needed.

```
zigvr [--validate] [--xr-loader] [--supersample 1.0] [--max-frames N]
```

| Flag | Meaning |
|---|---|
| `--validate` | enable the Vulkan validation layer (needs the Vulkan SDK / layer installed); errors are logged |
| `--xr-loader` | use `openxr_loader.dll` / `libopenxr_loader.so.1` instead of negotiating with the runtime directly |
| `--supersample X` | render-resolution multiplier on the runtime's recommended size (0.25 to 2.0) |
| `--max-frames N` | exit after N rendered frames (testing) |

If it exits immediately, read the message in the window (it now waits for Enter) or `zigvr.log` next to where you started it.

`XR_RUNTIME_JSON=path\to\manifest.json` overrides runtime discovery, as with the standard loader.

**Headless (no headset, e.g. CI / any GPU incl. software Vulkan):**

```sh
zigvr --headless --validate --out shot.ppm                          # screenshot at spawn
zigvr --headless --at -4,0,-2 --move 0,1 --sim 3.2 --out up.ppm     # simulate holding the stick forward 3.2 s first
```
Other headless flags: `--yaw DEG`, `--size PX` (per eye), `--frames N`. It prints the final rig position, so
it doubles as a locomotion test.

## Controls

| Input | Action |
|---|---|
| Left thumbstick | move (head-relative) |
| Right thumbstick left/right | 30 degree snap turn |

Bindings are suggested for Meta/Oculus Touch (Quest via Virtual Desktop), Valve Index and Windows MR.

## Test level

| Where (from spawn, facing -Z) | What |
|---|---|
| x = -4, z = -4 .. -7 | staircase, 8 steps x 0.15 m, onto a 1.2 m landing platform (walkable) |
| x = -8, z = -4 / -6.5 / -9 / -11.5 | single ledges 0.10 / 0.20 / 0.30 / 0.40 m: first three climbable, 0.40 m is a wall |
| x = 0, z = -5 | 0.60 m red ledge: wall |
| x = 3 / 6 / 9, z = -4 | ramps 15 deg (walkable), 30 deg (walkable), 50 deg (wall; `max_slope_deg` = 40) |
| z = 8 | pillars as motion references |

## Project layout

See [`AGENTS.md`](AGENTS.md) for the architecture, conventions, what is verified vs not, and the next steps.

```
build.zig            build graph (Zig -> SPIR-V shaders, translate-c headers, tests, Windows target)
src/main.zig         CLI + mode dispatch          src/xr.zig        OpenXR / VDXR integration
src/app.zig          tracking -> player -> scene  src/renderer.zig  Vulkan deferred renderer
src/player.zig       locomotion + collision       src/vk.zig        Vulkan loading / helpers
src/level.zig        the test level (comptime)    src/headless.zig  no-headset mode
src/math.zig         vectors, quats, matrices     src/meshes.zig    comptime cube + wedge meshes
src/gpu_types.zig    CPU<->GPU shared layouts     src/shaders/      GLSL-free shaders written in Zig
```

## AMD FSR runtime (Windows)

The AMD FSR 4 Vulkan runtime uses AMD's signed SDK 2.4.0 DLLs. Run `zig build fsr-runtime` to place the Vulkan loader and upscaler DLLs in `zig-out/bin/amd-fsr-sdk`. The installer downloads the upscaler directly from AMD's official SDK v2.4.0 tag and verifies its Git blob SHA-1 and file size before installing it. The loader DLL is kept in `third_party/amd-fsr-sdk` and copied into the runtime folder.

This supplies the vendor runtime only; the renderer still needs the FSR API dispatch and temporal inputs before Native AA is active. FSR 4 support is Vulkan/Windows-specific in this project.
