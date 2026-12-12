// Single translate-c entry point: Vulkan + OpenXR + a sliver of libc.
// Vulkan is loaded dynamically (no import library), hence VK_NO_PROTOTYPES.
#define VK_NO_PROTOTYPES 1
#include <vulkan/vulkan_core.h>
#define XR_USE_GRAPHICS_API_VULKAN 1
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <dlfcn.h>
#include <unistd.h>
#endif
