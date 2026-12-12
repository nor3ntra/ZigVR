// Small C ABI bridge for AMD FidelityFX Vulkan. The renderer owns image allocation and
// synchronization; this bridge owns the AMD loader/context ABI so Zig does not duplicate it.
#pragma once
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api_types.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api_loader.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/vk/ffx_api_vk.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/upscalers/include/ffx_upscale.h"

#if defined(_WIN32) || defined(_WINDOWS)
#include <windows.h>

typedef struct ZigvrFsr {
    HMODULE module;
    ffxFunctions functions;
    ffxContext context;
} ZigvrFsr;

static inline uint32_t zigvrFsrOpen(
    ZigvrFsr* fsr,
    const char* loaderPath,
    VkDevice device,
    VkPhysicalDevice physicalDevice,
    PFN_vkGetDeviceProcAddr getDeviceProcAddr,
    uint32_t width,
    uint32_t height)
{
    if (!fsr || !loaderPath || !device || !physicalDevice || !getDeviceProcAddr || !width || !height)
        return FFX_API_RETURN_ERROR_PARAMETER;
    ZeroMemory(fsr, sizeof(*fsr));
    fsr->module = LoadLibraryA(loaderPath);
    if (!fsr->module)
        return (uint32_t)GetLastError();
    ffxLoadFunctions(&fsr->functions, fsr->module);
    if (!fsr->functions.CreateContext || !fsr->functions.DestroyContext ||
        !fsr->functions.Query || !fsr->functions.Dispatch) {
        FreeLibrary(fsr->module);
        ZeroMemory(fsr, sizeof(*fsr));
        return FFX_API_RETURN_ERROR;
    }

    struct ffxCreateBackendVKDesc backend = {0};
    backend.header.type = FFX_API_CREATE_CONTEXT_DESC_TYPE_BACKEND_VK;
    backend.header.pNext = NULL;
    backend.deviceContext.vkDevice = device;
    backend.deviceContext.vkPhysicalDevice = physicalDevice;
    backend.deviceContext.vkDeviceProcAddr = getDeviceProcAddr;

    struct ffxCreateContextDescUpscale upscale = {0};
    upscale.header.type = FFX_API_CREATE_CONTEXT_DESC_TYPE_UPSCALE;
    upscale.header.pNext = &backend.header;
    upscale.flags = FFX_UPSCALE_ENABLE_DEBUG_CHECKING;
    upscale.maxRenderSize.width = width;
    upscale.maxRenderSize.height = height;
    upscale.maxUpscaleSize.width = width;
    upscale.maxUpscaleSize.height = height;

    const uint32_t result = fsr->functions.CreateContext(&fsr->context, &upscale.header, NULL);
    if (result != FFX_API_RETURN_OK) {
        FreeLibrary(fsr->module);
        ZeroMemory(fsr, sizeof(*fsr));
    }
    return result;
}

static inline void zigvrFsrClose(ZigvrFsr* fsr) {
    if (!fsr) return;
    if (fsr->context && fsr->functions.DestroyContext)
        fsr->functions.DestroyContext(&fsr->context, NULL);
    if (fsr->module)
        FreeLibrary(fsr->module);
    ZeroMemory(fsr, sizeof(*fsr));
}

static inline uint32_t zigvrFsrGetJitterPhaseCount(
    ZigvrFsr* fsr, uint32_t renderWidth, uint32_t displayWidth, int32_t* phaseCount)
{
    if (!fsr || !fsr->context || !phaseCount)
        return FFX_API_RETURN_ERROR_PARAMETER;
    struct ffxQueryDescUpscaleGetJitterPhaseCount q = {0};
    q.header.type = FFX_API_QUERY_DESC_TYPE_UPSCALE_GETJITTERPHASECOUNT;
    q.renderWidth = renderWidth;
    q.displayWidth = displayWidth;
    q.pOutPhaseCount = phaseCount;
    return fsr->functions.Query(fsr->context, &q.header);
}

static inline uint32_t zigvrFsrGetJitterOffset(
    ZigvrFsr* fsr, int32_t index, int32_t phaseCount, float* x, float* y)
{
    if (!fsr || !fsr->context || !x || !y)
        return FFX_API_RETURN_ERROR_PARAMETER;
    struct ffxQueryDescUpscaleGetJitterOffset q = {0};
    q.header.type = FFX_API_QUERY_DESC_TYPE_UPSCALE_GETJITTEROFFSET;
    q.index = index;
    q.phaseCount = phaseCount;
    q.pOutX = x;
    q.pOutY = y;
    return fsr->functions.Query(fsr->context, &q.header);
}
#endif
