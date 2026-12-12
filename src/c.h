// Single translate-c entry point: Vulkan + OpenXR + a sliver of libc.
// Vulkan is loaded dynamically (no import library), hence VK_NO_PROTOTYPES.
#define VK_NO_PROTOTYPES 1
#include <vulkan/vulkan.h>
#if !defined(_WIN32)
#define __declspec(x)
#endif
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api_loader.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api_types.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/vk/ffx_api_vk.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/upscalers/include/ffx_upscale.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/vk/ffx_api_vk.h"
#define XR_USE_GRAPHICS_API_VULKAN 1
#include "fsr_api.h"
#include <openxr/openxr.h>
#include <openxr/openxr_platform.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef _WIN32
#include <dlfcn.h>
#include <unistd.h>
#endif
