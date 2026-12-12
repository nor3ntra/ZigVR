// AMD FidelityFX SDK 2.4.0 API loader declarations (Windows Vulkan runtime).
// Copyright (C) 2026 Advanced Micro Devices, Inc. Distributed under the MIT license.
#pragma once
#include "ffx_api.h"
#if defined(_WIN32) && !defined(_WINDOWS)
#define _WINDOWS 1
#endif
#if defined(_WIN32) || defined(_WINDOWS) || defined(PLATFORM_WINDOWS)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
typedef struct ffxFunctions {
    PfnFfxCreateContext CreateContext;
    PfnFfxDestroyContext DestroyContext;
    PfnFfxConfigure Configure;
    PfnFfxQuery Query;
    PfnFfxDispatch Dispatch;
} ffxFunctions;
static inline void ffxLoadFunctions(ffxFunctions* out, void* module) {
    out->CreateContext = (PfnFfxCreateContext)GetProcAddress((HMODULE)module, "ffxCreateContext");
    out->DestroyContext = (PfnFfxDestroyContext)GetProcAddress((HMODULE)module, "ffxDestroyContext");
    out->Configure = (PfnFfxConfigure)GetProcAddress((HMODULE)module, "ffxConfigure");
    out->Query = (PfnFfxQuery)GetProcAddress((HMODULE)module, "ffxQuery");
    out->Dispatch = (PfnFfxDispatch)GetProcAddress((HMODULE)module, "ffxDispatch");
}
#endif
