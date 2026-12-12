# third_party

Vendored, unmodified Khronos headers (translated by `zig build` via `addTranslateC`; no SDK or
import library is needed to build, the Vulkan/OpenXR libraries are opened at run time).

| Path | What | Version | License |
|---|---|---|---|
| `include/vulkan/`, `include/vk_video/` | Vulkan headers | `VK_HEADER_VERSION 275` | Apache-2.0 |
| `include/openxr/` | OpenXR headers | API 1.0.20 | Apache-2.0 OR MIT |

`openxr_loader_negotiation.h` is not part of the packaged SDK headers, so the two small structs it defines
(`XrNegotiateLoaderInfo`, `XrNegotiateRuntimeRequest`) are re-declared in `src/xr.zig`.
