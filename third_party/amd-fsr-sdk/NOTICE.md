AMD FSR SDK 2.4.0 — Vulkan runtime notice

The amd_fidelityfx_loader_vk.dll file in this directory is an unmodified, prebuilt and signed AMD binary from:
https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/tree/v2.4.0/Kits/FidelityFX/signedbin

Copyright (C) Advanced Micro Devices, Inc. All rights reserved.

AMD's v2.4.0 Kits/FidelityFX/docs/license.md explicitly lists amd_fidelityfx_loader_vk.dll and amd_fidelityfx_upscaler_vk.dll among the files subject to the MIT license. The upscaler DLL is downloaded by tools/install_amd_fsr_runtime.ps1 directly from the same AMD release tag and is verified against its upstream Git blob SHA-1 and exact file size.

MIT License

Copyright (C) Advanced Micro Devices, Inc. All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

Upstream AMD Git blob SHA-1 (loader):
fb9877780927cd41ee0a25d5cd9314da118ddd27

Upstream AMD Git blob SHA-1 (upscaler):
9e2fade37c51fc2fd6323218bf3d736969e9dd2a
