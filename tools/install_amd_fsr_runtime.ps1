[CmdletBinding()]
param(
    [string]$OutputDirectory = ""
)

$ErrorActionPreference = "Stop"

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path $projectRoot "zig-out\bin\amd-fsr-sdk"
}
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null

# AMD FSR SDK 2.4.0, tag v2.4.0. These upstream Git blob SHA-1s are checked
# over "blob <length><NUL><contents>" before any downloaded binary is installed.
$files = @(
    @{
        Name = "amd_fidelityfx_upscaler_vk.dll"
        Url = "https://raw.githubusercontent.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK/v2.4.0/Kits/FidelityFX/signedbin/amd_fidelityfx_upscaler_vk.dll"
        Size = 36135696
        GitBlobSha1 = "9e2fade37c51fc2fd6323218bf3d736969e9dd2a"
    }
)

$loaderSource = Join-Path $projectRoot "third_party\amd-fsr-sdk\amd_fidelityfx_loader_vk.dll"
$loaderTarget = Join-Path $OutputDirectory "amd_fidelityfx_loader_vk.dll"
if (-not (Test-Path -LiteralPath $loaderSource)) {
    throw "Bundled AMD Vulkan loader DLL is missing: $loaderSource"
}
Copy-Item -LiteralPath $loaderSource -Destination $loaderTarget -Force

foreach ($file in $files) {
    $destination = Join-Path $OutputDirectory $file.Name
    $temporary = "$destination.download"

    try {
        if (Test-Path -LiteralPath $destination) {
            $existing = [System.IO.File]::ReadAllBytes($destination)
            if ($existing.Length -eq $file.Size) {
                $prefix = [System.Text.Encoding]::ASCII.GetBytes(("blob $($existing.Length)" + [char]0))
                $inputBytes = New-Object byte[] ($prefix.Length + $existing.Length)
                [Array]::Copy($prefix, 0, $inputBytes, 0, $prefix.Length)
                [Array]::Copy($existing, 0, $inputBytes, $prefix.Length, $existing.Length)
                $sha = [System.Security.Cryptography.SHA1]::Create()
                try {
                    $actual = [BitConverter]::ToString($sha.ComputeHash($inputBytes)).Replace("-", "").ToLowerInvariant()
                } finally { $sha.Dispose() }
                if ($actual -eq $file.GitBlobSha1) {
                    Write-Host "Verified existing $($file.Name)"
                    continue
                }
            }
            Remove-Item -LiteralPath $destination -Force
        }

        Write-Host "Downloading $($file.Name) from AMD FSR SDK v2.4.0..."
        Invoke-WebRequest -Uri $file.Url -OutFile $temporary -UseBasicParsing

        $bytes = [System.IO.File]::ReadAllBytes($temporary)
        if ($bytes.Length -ne $file.Size) {
            throw "Unexpected size for $($file.Name): $($bytes.Length) bytes (expected $($file.Size))."
        }

        $prefix = [System.Text.Encoding]::ASCII.GetBytes(("blob $($bytes.Length)" + [char]0))
        $inputBytes = New-Object byte[] ($prefix.Length + $bytes.Length)
        [Array]::Copy($prefix, 0, $inputBytes, 0, $prefix.Length)
        [Array]::Copy($bytes, 0, $inputBytes, $prefix.Length, $bytes.Length)
        $sha = [System.Security.Cryptography.SHA1]::Create()
        try {
            $actual = [BitConverter]::ToString($sha.ComputeHash($inputBytes)).Replace("-", "").ToLowerInvariant()
        } finally { $sha.Dispose() }

        if ($actual -ne $file.GitBlobSha1) {
            throw "SHA-1 verification failed for $($file.Name): got $actual."
        }

        Move-Item -LiteralPath $temporary -Destination $destination -Force
        Write-Host "Installed verified $($file.Name)"
    } finally {
        if (Test-Path -LiteralPath $temporary) {
            Remove-Item -LiteralPath $temporary -Force
        }
    }
}

Write-Host "AMD FSR SDK 2.4.0 Vulkan runtime installed in $OutputDirectory"
