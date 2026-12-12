// Small C ABI bridge for AMD FidelityFX Vulkan. The renderer owns image allocation and
// synchronization; this bridge owns the AMD loader/context ABI so Zig does not duplicate it.
#pragma once
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api_types.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/vk/ffx_api_vk.h"
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/upscalers/include/ffx_upscale.h"

#if defined(_WIN32) || defined(_WINDOWS)
#include "../third_party/amd-fsr-sdk/Kits/FidelityFX/api/include/ffx_api_loader.h"
#include <windows.h>
#include <string.h>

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
    fsr->module = LoadLibraryExA(loaderPath, NULL, LOAD_WITH_ALTERED_SEARCH_PATH);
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

    struct ffxCreateContextDescUpscaleVersion upscaleVersion = {0};
    upscaleVersion.header.type = FFX_API_CREATE_CONTEXT_DESC_TYPE_UPSCALE_VERSION;
    upscaleVersion.header.pNext = &backend.header;
    upscaleVersion.version = FFX_UPSCALER_VERSION;

    struct ffxCreateContextDescUpscale upscale = {0};
    upscale.header.type = FFX_API_CREATE_CONTEXT_DESC_TYPE_UPSCALE;
    upscale.header.pNext = &upscaleVersion.header;
    upscale.flags = FFX_UPSCALE_ENABLE_DEBUG_CHECKING | FFX_UPSCALE_ENABLE_MOTION_VECTORS_JITTER_CANCELLATION | FFX_UPSCALE_ENABLE_AUTO_EXPOSURE;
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


static inline uint32_t zigvrFsrOpenFromExe(
    ZigvrFsr* fsr, VkDevice device, VkPhysicalDevice physicalDevice,
    PFN_vkGetDeviceProcAddr getDeviceProcAddr, uint32_t width, uint32_t height)
{
    char path[MAX_PATH + 1] = {0};
    DWORD n = GetModuleFileNameA(NULL, path, MAX_PATH);
    if (!n || n >= MAX_PATH) return FFX_API_RETURN_ERROR;
    char* slash = strrchr(path, '\\');
    char* forward = strrchr(path, '/');
    if (forward && (!slash || forward > slash)) slash = forward;
    if (!slash) return FFX_API_RETURN_ERROR;
    slash[1] = 0;
    if (strlen(path) + sizeof("amd-fsr-sdk\\amd_fidelityfx_loader_vk.dll") > MAX_PATH)
        return FFX_API_RETURN_ERROR;
    strcat(path, "amd-fsr-sdk\\amd_fidelityfx_loader_vk.dll");
    return zigvrFsrOpen(fsr, path, device, physicalDevice, getDeviceProcAddr, width, height);
}

static inline void zigvrFsrClose(ZigvrFsr* fsr) {
    if (!fsr) return;
    if (fsr->context && fsr->functions.DestroyContext)
        fsr->functions.DestroyContext(&fsr->context, NULL);
    if (fsr->module)
        FreeLibrary(fsr->module);
    ZeroMemory(fsr, sizeof(*fsr));
}


static inline uint32_t zigvrFsrGetProviderVersion(
    ZigvrFsr* fsr, char* output, uint32_t outputCapacity)
{
    if (!fsr || !fsr->context || !output || outputCapacity < 2)
        return FFX_API_RETURN_ERROR_PARAMETER;
    output[0] = 0;
    struct ffxQueryGetProviderVersion q = {0};
    q.header.type = FFX_API_QUERY_DESC_TYPE_GET_PROVIDER_VERSION;
    const uint32_t result = fsr->functions.Query(&fsr->context, &q.header);
    if (result != FFX_API_RETURN_OK || !q.versionName)
        return result == FFX_API_RETURN_OK ? FFX_API_RETURN_ERROR : result;
    const size_t length = strlen(q.versionName);
    const size_t count = length < outputCapacity - 1 ? length : outputCapacity - 1;
    memcpy(output, q.versionName, count);
    output[count] = 0;
    return FFX_API_RETURN_OK;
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
    return fsr->functions.Query(&fsr->context, &q.header);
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
    return fsr->functions.Query(&fsr->context, &q.header);
}

static inline struct FfxApiResource zigvrFsrResource(
    VkImage image, uint32_t format, uint32_t width, uint32_t height,
    uint32_t usage, uint32_t state)
{
    struct FfxApiResource resource = {0};
    resource.resource = (void*)image;
    resource.state = state;
    resource.description.type = FFX_API_RESOURCE_TYPE_TEXTURE2D;
    resource.description.format = format;
    resource.description.width = width;
    resource.description.height = height;
    resource.description.depth = 1;
    resource.description.mipCount = 1;
    resource.description.flags = FFX_API_RESOURCE_FLAGS_NONE;
    resource.description.usage = usage;
    return resource;
}

static inline uint32_t zigvrFsrDispatch(
    ZigvrFsr* fsr, VkCommandBuffer commandBuffer,
    VkImage color, VkImage depth, VkImage motion, VkImage reactive, VkImage output,
    uint32_t width, uint32_t height, float jitterX, float jitterY,
    float frameTimeMs, float verticalFov, uint32_t reset)
{
    if (!fsr || !fsr->context || !commandBuffer || !color || !depth || !motion || !reactive || !output)
        return FFX_API_RETURN_ERROR_PARAMETER;

    struct ffxDispatchDescUpscale dispatch = {0};
    dispatch.header.type = FFX_API_DISPATCH_DESC_TYPE_UPSCALE;
    dispatch.commandList = (void*)commandBuffer;
    dispatch.color = zigvrFsrResource(color, FFX_API_SURFACE_FORMAT_R16G16B16A16_FLOAT,
        width, height, FFX_API_RESOURCE_USAGE_READ_ONLY, FFX_API_RESOURCE_STATE_COMPUTE_READ);
    dispatch.depth = zigvrFsrResource(depth, FFX_API_SURFACE_FORMAT_R32_FLOAT,
        width, height, FFX_API_RESOURCE_USAGE_READ_ONLY | FFX_API_RESOURCE_USAGE_DEPTHTARGET, FFX_API_RESOURCE_STATE_COMPUTE_READ);
    dispatch.motionVectors = zigvrFsrResource(motion, FFX_API_SURFACE_FORMAT_R16G16_FLOAT,
        width, height, FFX_API_RESOURCE_USAGE_READ_ONLY, FFX_API_RESOURCE_STATE_COMPUTE_READ);
    dispatch.reactive = zigvrFsrResource(reactive, FFX_API_SURFACE_FORMAT_R8_UNORM,
        width, height, FFX_API_RESOURCE_USAGE_READ_ONLY, FFX_API_RESOURCE_STATE_COMPUTE_READ);
    dispatch.output = zigvrFsrResource(output, FFX_API_SURFACE_FORMAT_R16G16B16A16_FLOAT,
        width, height, FFX_API_RESOURCE_USAGE_UAV, FFX_API_RESOURCE_STATE_UNORDERED_ACCESS);
    // FSR's dispatch convention is the inverse of the projection offset applied by the camera.
    // This matches AMD's official Vulkan integration sample.
    dispatch.jitterOffset.x = -jitterX;
    dispatch.jitterOffset.y = -jitterY;
    dispatch.motionVectorScale.x = (float)width;
    dispatch.motionVectorScale.y = (float)height;
    dispatch.renderSize.width = width;
    dispatch.renderSize.height = height;
    dispatch.upscaleSize.width = width;
    dispatch.upscaleSize.height = height;
    dispatch.enableSharpening = false;
    dispatch.sharpness = 0.0f;
    dispatch.frameTimeDelta = frameTimeMs;
    dispatch.preExposure = 1.0f;
    dispatch.reset = reset != 0;
    dispatch.cameraNear = 0.05f;
    dispatch.cameraFar = 200.0f;
    dispatch.cameraFovAngleVertical = verticalFov;
    dispatch.viewSpaceToMetersFactor = 1.0f;
    dispatch.flags = 0;
    return fsr->functions.Dispatch(&fsr->context, &dispatch.header);
}

#endif
