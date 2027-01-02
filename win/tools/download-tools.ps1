# ImageOptim Windows tool download script.
# Called by MSBuild during build to download Windows prebuilt binaries of each
# image optimizer tool into the Tools directory.
# Download failures only produce warnings and do not block the build
# (users can manually place .exe files into the Tools directory).
#
# IMPORTANT: keep this file ASCII-only.
# Windows PowerShell 5.1 reads a BOM-less .ps1 as the system ANSI codepage, so any
# UTF-8 Chinese text gets mis-decoded, swallows nearby quotes and breaks parsing
# (see commit 5d5318a: "'<' is reserved for future use", "Missing closing '}'").
#
# ---------------------------------------------------------------------------
# Integrity policy
#   * Every artifact is pinned to a SHA-256 (the Sha256 field below) and verified
#     right after download, before extraction.
#   * A mismatch aborts the run with exit 1: it means the upstream artifact was
#     replaced/tampered with, or the version drifted.
#   * The installed exe is pinned as well (the ExeSha256 field). A file that is already
#     in the output directory is reused only when it matches; anything else (an older
#     version restored from a CI cache, a truncated copy) is replaced.
#   * To upgrade a tool on purpose, run with -UpdateLock, copy the new hashes into
#     this file, and let it be reviewed in the PR diff.
#   * Never use a "latest" URL; the URL must carry an explicit version.
# ---------------------------------------------------------------------------
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File download-tools.ps1 -Destination <ToolsDir>
#   powershell -NoProfile -ExecutionPolicy Bypass -File download-tools.ps1 -UpdateLock

param(
    [string]$Destination = "",
    [switch]$UpdateLock
)

$ErrorActionPreference = "Continue"

if ([string]::IsNullOrEmpty($Destination)) {
    $Destination = Join-Path $PSScriptRoot "..\ImageOptim\Tools"
}

New-Item -ItemType Directory -Force -Path $Destination | Out-Null
Write-Host "Tool output directory: $Destination"

# Each tool entry: name, file name, download URL list (tried in priority order),
# Sha256 = expected hash of the downloaded artifact (the zip or the exe itself,
# NOT the exe extracted from a zip).
# ExeSha256 = expected hash of the final exe in the output directory; the offline
# fallback copy in win/tools/fallback/ must have the same hash.
$tools = @(
    @{
        Name = "oxipng"
        File = "oxipng.exe"
        Urls = @(
            "https://github.com/oxipng/oxipng/releases/download/v10.2.1/oxipng-10.2.1-x86_64-pc-windows-msvc.zip"
        )
        IsZip = $true
        Sha256 = "7e940f83ee46874b73f53031f96a15834cb70b220af27391fb06fe7b4dd798e1"
        ExeSha256 = "35ae3980ab831af64f4aecc98f69b81bfa146fa750a61d17ebbb12520128cbc8"
    },
    @{
        # pngquant.org only serves the current release under a fixed file name, so the
        # version cannot be pinned in the URL. The Sha256 below is what actually freezes
        # the content: a new upstream release fails verification until reviewed.
        Name = "pngquant"
        File = "pngquant.exe"
        Urls = @(
            "https://pngquant.org/pngquant-windows.zip"
        )
        IsZip = $true
        Sha256 = "bd0257aeeccfe446a4cd764927e26f8af6051796f28abed104307284107b120d"
        ExeSha256 = "7aadad6a50aa5c40cfcb20f9478c92f6030360a3424bc262ce383dc1e97fb86a"
    },
    @{
        # Upstream is a raw/main file; the Sha256 below is what pins it.
        Name = "zopflipng"
        File = "zopflipng.exe"
        Urls = @(
            "https://github.com/imagemin/zopflipng-bin/raw/main/vendor/win32/zopflipng.exe"
        )
        IsZip = $false
        Sha256 = "bc5ae2d6fd8b1af54bd127a36fe21e02b3b768835ec61c9daac9170367f956df"
        ExeSha256 = "bc5ae2d6fd8b1af54bd127a36fe21e02b3b768835ec61c9daac9170367f956df"
    },
    @{
        Name = "jpegoptim"
        File = "jpegoptim.exe"
        Urls = @(
            "https://github.com/tjko/jpegoptim/releases/download/v1.5.6/jpegoptim-1.5.6-x64-windows.zip"
        )
        IsZip = $true
        Sha256 = "db2d8caee88f2665b772c4591cba223b8b729500b88266dc06d4bf79d28fe11a"
        ExeSha256 = "0a79681b56961ec2c5f45c4f9dff01a64e7274b4f3250c22cde5f09c0bb457f3"
    },
    @{
        # jpegli (preferred JPEG tool): extract cjpegli.exe from the official libjxl Windows static package
        Name = "cjpegli"
        File = "cjpegli.exe"
        Urls = @(
            "https://github.com/libjxl/libjxl/releases/download/v0.11.1/jxl-x64-windows-static.zip"
        )
        IsZip = $true
        ZipExeName = "cjpegli.exe"
        Sha256 = "8f53ebce91820c30c9fc9294f06380213c1e2e66b361718880580246b2be008e"
        ExeSha256 = "db564007b69b8f038eb4703fc72278c15a992aad9865fa59166735d6fd41b740"
    },
    @{
        # MozJPEG official Windows static jpegtran (secondary): extract static/Release/jpegtran-static.exe from mozjpeg-v4.0.3-win-x64.zip
        Name = "jpegtran"
        File = "jpegtran.exe"
        Urls = @(
            "https://github.com/mozilla/mozjpeg/releases/download/v4.0.3/mozjpeg-v4.0.3-win-x64.zip"
        )
        IsZip = $true
        ZipExeName = "jpegtran-static.exe"
        Sha256 = "c8db69b2bbf9cff05447e60454b55317f719d9793b9100597bfcd4682836f7ee"
        ExeSha256 = "57f898924bdffd64c58a53081cf44c23e6cf2917df30d78c63532cc532a8d79b"
    },
    @{
        Name = "gifsicle"
        File = "gifsicle.exe"
        Urls = @(
            "https://eternallybored.org/misc/gifsicle/releases/gifsicle-1.97-win64.zip"
        )
        IsZip = $true
        Sha256 = "bb3ad4e1521a3953152f406eaafabda153fb5986938405860a7e7f12a3d13227"
        ExeSha256 = "061d368541f422f8169291f36145630590a36236bdd28d3eb184e34b0d0f423a"
    },
    @{
        Name = "advpng"
        File = "advpng.exe"
        Urls = @(
            "https://github.com/amadvance/advancecomp/releases/download/v2.6/advancecomp-2.6-windows-x64.zip"
        )
        IsZip = $true
        Sha256 = "39478e2810d2e6fecea321d11a8e8aad678e9e52f83c684d85dcb70342607704"
        ExeSha256 = "7c23a32cfc7e8dc0687806f17cf17189c6b04ce1a302e50254c2d2ca1358be12"
    },
    @{
        Name = "guetzli"
        File = "guetzli.exe"
        Urls = @(
            "https://github.com/google/guetzli/releases/download/v1.0.1/guetzli_windows_x86-64.exe"
        )
        IsZip = $false
        Sha256 = "bbac41d606c96cc57a94c802e581591647d6e1cfc83a97522509edbd392faeca"
        ExeSha256 = "bbac41d606c96cc57a94c802e581591647d6e1cfc83a97522509edbd392faeca"
    },
    @{
        Name = "svgcleaner"
        File = "svgcleaner.exe"
        Urls = @(
            "https://github.com/RazrFalcon/svgcleaner/releases/download/v0.9.5/svgcleaner_win32_0.9.5.zip"
        )
        IsZip = $true
        Sha256 = "97f2d832edbd7146261a01d0de3c64f7fdcb014fac384ec46597cb3fa9c77046"
        ExeSha256 = "5f0b5d64e7975275cd8649f4b29bd0526ba06961aef92aa9812e26443e454fe0"
    },
    @{
        # libwebp official Windows x64 package: extract bin/dwebp.exe.
        # Fallback WebP decoder used when the system WIC codec is unavailable
        # (Windows 10 without the Store "WebP Image Extensions" package).
        # Hash verified 2026-10-22 against the downloaded zip.
        Name = "dwebp"
        File = "dwebp.exe"
        Urls = @(
            "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.4.0-windows-x64.zip"
        )
        IsZip = $true
        ZipExeName = "dwebp.exe"
        Sha256 = "0e77cfd844f9a25ee10c7bc4fef145a0a855e3be61f9ce0e1893c27a604dab81"
        ExeSha256 = "b2284d94400064fc0b54a8960f5cee57ed9bfac3ac794ceee776fdeaf1a52bab"
    },
    @{
        # pngcrush 1.8.13 never existed in the SourceForge files section (the old
        # pmt.sourceforge.io/pngcrush-1.8.13-win64.zip URL 404'd). 1.8.11 is the latest
        # published win64 build and is distributed as a raw .exe, not a zip.
        # Verified 2026-11-30: 447488 bytes, PE32+ x86-64, SHA-256 pinned below.
        # downloads.sourceforge.net is the canonical file endpoint; the second URL serves
        # the identical bytes. Both return an HTML page to browser-like User-Agents,
        # see $userAgent below.
        Name = "pngcrush"
        File = "pngcrush.exe"
        Urls = @(
            "https://downloads.sourceforge.net/project/pmt/pngcrush-executables/1.8.11/pngcrush_1_8_11_w64.exe",
            "https://master.dl.sourceforge.net/project/pmt/pngcrush-executables/1.8.11/pngcrush_1_8_11_w64.exe?viasf=1"
        )
        IsZip = $false
        Sha256 = "196f868188f2393dbea39d331402c7b0debc5192e30cd0185fd32c0739bfdb65"
        ExeSha256 = "196f868188f2393dbea39d331402c7b0debc5192e30cd0185fd32c0739bfdb65"
    }
)
# NOTE: svgo is intentionally absent. Upstream never shipped a Windows single-file
# executable (v3 releases only contain svgo.browser.js and require Node.js), so svgo
# is macOS-only. Do not re-add a download entry without a real Windows binary.

function Get-Sha256([string]$path) {
    return (Get-FileHash -Path $path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# True when the file starts with the magic bytes of a zip ("PK") or an exe ("MZ").
function Test-BinaryMagic([string]$path, [bool]$isZip) {
    $stream = [System.IO.File]::OpenRead($path)
    try {
        $b0 = $stream.ReadByte()
        $b1 = $stream.ReadByte()
    }
    finally {
        $stream.Dispose()
    }
    if ($isZip) { return ($b0 -eq 0x50 -and $b1 -eq 0x4B) }
    return ($b0 -eq 0x4D -and $b1 -eq 0x5A)
}

# Invoke-WebRequest defaults to a "Mozilla/5.0 ..." User-Agent, and SourceForge answers
# browsers with an HTML download page instead of the file. Use a non-browser one.
$userAgent = "ImageOptim-download-tools/1.0"

$integrityFailures = @()

foreach ($tool in $tools) {
    $target = Join-Path $Destination $tool.File
    if (Test-Path $target) {
        $actual = Get-Sha256 $target
        if ($actual -eq $tool.ExeSha256 -and -not $UpdateLock) {
            Write-Host "[Skip] $($tool.Name) already up to date: $target"
            continue
        }
        # Remove it right away: if every download fails, a missing tool is reported,
        # while a stale one would be packaged silently.
        Write-Host "[Replace] $($tool.Name) does not match the pinned version (sha256=$actual)"
        Remove-Item -Path $target -Force -ErrorAction Stop
    }

    $downloaded = $false
    foreach ($url in $tool.Urls) {
        # Retry each URL up to 3 times to handle network jitter and large-file timeouts (e.g. the 50MB libjxl package)
        for ($attempt = 1; $attempt -le 3 -and -not $downloaded; $attempt++) {
            # Windows PowerShell 5.1 Expand-Archive requires the input path to end with .zip,
            # so zip tools must be downloaded to a .zip temp file, otherwise:
            # "is not a supported archive file format. .zip is the only supported archive file format."
            $tmpSuffix = if ($tool.IsZip) { ".zip" } else { ".bin" }
            $tmpZip = Join-Path $env:TEMP "$($tool.Name)-download$tmpSuffix"
            try {
                if ($attempt -gt 1) {
                    Write-Host "[Retry] $($tool.Name) attempt $attempt <- $url"
                }
                else {
                    Write-Host "[Download] $($tool.Name) <- $url"
                }
                Invoke-WebRequest -Uri $url -OutFile $tmpZip -UseBasicParsing -TimeoutSec 300 -UserAgent $userAgent

                # An HTML/error page served with HTTP 200 is a failed download, not a tampered
                # artifact: throw so it goes through retry -> next URL -> offline fallback.
                if (-not (Test-BinaryMagic $tmpZip $tool.IsZip)) {
                    throw "response is not a valid $(if ($tool.IsZip) { 'zip' } else { 'exe' }) file (probably an HTML page)"
                }

                # ---- Integrity check: verify the hash before extracting ----
                $actual = Get-Sha256 $tmpZip
                $expected = if ($tool.ContainsKey('Sha256')) { $tool.Sha256 } else { "" }

                if ([string]::IsNullOrEmpty($expected)) {
                    Write-Warning "[Unlocked] $($tool.Name) has no pinned SHA-256, actual: $actual"
                }
                elseif ($actual -ne $expected) {
                    if ($UpdateLock) {
                        # Intentional upgrade: report both hashes and keep going, the
                        # maintainer then copies the new value back into this file.
                        Write-Warning "[Update] $($tool.Name) hash changed (-UpdateLock mode, not fatal)"
                        Write-Host "          old: $expected"
                        Write-Host "          new: $actual"
                    }
                    else {
                        # A hash mismatch is a definitive verdict, retrying is pointless.
                        Write-Error "[Integrity] $($tool.Name) SHA-256 mismatch. expected: $expected actual: $actual source: $url For a deliberate upgrade run with -UpdateLock and update this script."
                        $integrityFailures += $tool.Name
                        break
                    }
                }
                else {
                    Write-Host "[Verified] $($tool.Name) sha256=$actual"
                }

                if ($tool.IsZip) {
                    # Extract and locate the exe
                    $extractDir = Join-Path $env:TEMP "$($tool.Name)-extract"
                    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
                    # Clear the extract dir first to avoid leftover exe from a previous tool affecting the match
                    Get-ChildItem -Path $extractDir -Recurse -Force -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                    Expand-Archive -Path $tmpZip -DestinationPath $extractDir -Force
                    # Prefer exact exe name inside the zip when ZipExeName is specified (avoid shared/ vs static/ confusion)
                    if ($tool.ContainsKey('ZipExeName') -and -not [string]::IsNullOrEmpty($tool.ZipExeName)) {
                        $exe = Get-ChildItem -Path $extractDir -Recurse -Filter $tool.ZipExeName | Select-Object -First 1
                    }
                    else {
                        $exe = Get-ChildItem -Path $extractDir -Recurse -Filter "*.exe" | Where-Object { $_.Name -like "*$($tool.Name)*" } | Select-Object -First 1
                    }
                    if (-not $exe) { throw "no matching exe inside the archive" }
                    $exePath = $exe.FullName
                }
                else {
                    $exePath = $tmpZip
                }

                $actual = Get-Sha256 $exePath
                if ($actual -ne $tool.ExeSha256) {
                    if ($UpdateLock) {
                        Write-Warning "[Update] $($tool.Name) exe hash changed (-UpdateLock mode, not fatal)"
                        Write-Host "          old ExeSha256: $($tool.ExeSha256)"
                        Write-Host "          new ExeSha256: $actual"
                    }
                    else {
                        Write-Error "[Integrity] $($tool.Name) exe SHA-256 mismatch. expected: $($tool.ExeSha256) actual: $actual source: $url"
                        $integrityFailures += $tool.Name
                        break
                    }
                }

                Copy-Item -Path $exePath -Destination $target -Force -ErrorAction Stop
                Write-Host "[Done] $($tool.Name) -> $target"
                $downloaded = $true
            }
            catch {
                Write-Warning "[Failed] $($tool.Name) download failed (attempt $attempt) from ${url}: $($_.Exception.Message)"
                if ($attempt -lt 3) { Start-Sleep -Seconds 3 }
            }
            finally {
                Remove-Item -Path $tmpZip -Force -ErrorAction SilentlyContinue
            }
        }
        if ($downloaded) { break }
    }

    if (-not $downloaded) {
        # Offline fallback: win/tools/fallback/ commits the same-version exe files,
        # verified against ExeSha256, so dead upstream links do not break builds.
        $fallback = Join-Path (Join-Path $PSScriptRoot "fallback") $tool.File
        if (Test-Path $fallback) {
            $actual = Get-Sha256 $fallback
            $expected = if ($tool.ContainsKey('ExeSha256')) { $tool.ExeSha256 } else { "" }
            if (-not [string]::IsNullOrEmpty($expected) -and $actual -eq $expected) {
                Copy-Item -Path $fallback -Destination $target -Force
                Write-Host "[Fallback] $($tool.Name) <- $fallback (sha256=$actual)"
                $downloaded = $true
            }
            else {
                Write-Warning "[Integrity] $($tool.Name) fallback SHA-256 mismatch. expected: $expected actual: $actual path: $fallback"
                $integrityFailures += $tool.Name
            }
        }
    }

    if (-not $downloaded) {
        Write-Warning "[Warning] Could not download $($tool.Name); please manually place $($tool.File) into $Destination"
    }
}

# A hash mismatch is a supply-chain / integrity incident: fail the run.
# (MSBuild's ContinueOnError swallows the exit code, but the dedicated CI step and a
# local dotnet build both surface it.)
if ($integrityFailures.Count -gt 0) {
    Write-Error "Integrity check failed for: $($integrityFailures -join ', ')"
    exit 1
}

# Required tools: missing any of these breaks core PNG/JPEG optimization, so fail the build.
# Other tools (zopflipng/pngcrush, etc.) are optional enhancements; missing ones only warn.
# (svgo is macOS-only and intentionally not downloaded here.)
$requiredTools = @(
    "oxipng.exe",    # core PNG lossless
    "pngquant.exe",  # core PNG lossy
    "jpegoptim.exe", # core JPEG lossless
    "cjpegli.exe",   # jpegli (preferred JPEG tool)
    "jpegtran.exe"   # MozJPEG (secondary JPEG tool)
)

$missingRequired = @()
foreach ($f in $requiredTools) {
    $p = Join-Path $Destination $f
    if (-not (Test-Path $p)) {
        $missingRequired += $f
    }
}

if ($missingRequired.Count -gt 0) {
    Write-Error "Missing required tools: $($missingRequired -join ', '). Please check the download URLs or manually place the exe files into $Destination"
    exit 1
}

Write-Host "All required tools are ready: $($requiredTools -join ', ')"
Write-Host "Tool download script completed."
