#ifndef VULKAN_H_
#define VULKAN_H_ 1

// ZigVR uses Vulkan core and dynamically loads all entry points. Platform surface
// headers are intentionally not included: OpenXR's Vulkan-enable2 path creates
// the graphics device and does not use VK_KHR_win32_surface.
#include "vulkan_core.h"

#endif // VULKAN_H_
