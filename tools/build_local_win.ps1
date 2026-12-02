param(
    [Parameter(Mandatory = $true)]
    [string]$BaseIpa,

    [string]$DylibPath,
    [string]$DylibFromIpa,
    [string]$IconPath,
    [string]$AppName = "Antigravity",
    [string]$Url = "https://antigravity.google.com",
    [string]$BundleId = "com.551uk.gwa.kiosk1",

    [Parameter(Mandatory = $true)]
    [string]$OutputIpa,

    [switch]$NoSlim
)

$ErrorActionPreference = "Stop"

if ($BundleId.Length -ne 20 -or $BundleId -notmatch "^[A-Za-z0-9.-]+$") {
    throw "BundleId must be exactly 20 ASCII chars matching com.minh-ton.Reynard (got '$BundleId')"
}
$uri = $null
if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri) -or ($uri.Scheme -ne "http" -and $uri.Scheme -ne "https") -or [string]::IsNullOrWhiteSpace($uri.Host)) {
    throw "Url must be a valid http:// or https:// URL with hostname (got '$Url')"
}
if (-not (Test-Path $BaseIpa)) {
    throw "BaseIpa not found: $BaseIpa"
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$patchMjs = Join-Path $scriptDir "patch_ipa.mjs"
if (-not (Test-Path $patchMjs)) {
    throw "Missing helper script: $patchMjs"
}

$nodeCmd = Get-Command node -ErrorAction SilentlyContinue
if (-not $nodeCmd) {
    throw "Node.js is required in PATH"
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
Add-Type -AssemblyName System.Drawing

$APP = "Payload/Reynard.app/"
$KEEP_LPROJ = @("en.lproj", "en-GB.lproj", "Base.lproj", "zh-Hans.lproj", "zh-Hant.lproj")

function Test-OptionalResource([string]$entryPath) {
    if (-not $entryPath.StartsWith($APP)) { return $false }
    $sub = $entryPath.Substring($APP.Length)
    $firstSlash = $sub.IndexOf('/')
    $top = if ($firstSlash -ge 0) { $sub.Substring(0, $firstSlash) } else { $sub }
    if ($top.EndsWith(".lproj") -and ($KEEP_LPROJ -notcontains $top)) {
        return $true
    }
    $hyfPrefix = "Frameworks/GeckoView.framework/Frameworks/hyphenation/"
    if ($sub.StartsWith($hyfPrefix) -and $sub.EndsWith(".hyf")) {
        $fname = $sub.Substring($hyfPrefix.Length).ToLowerInvariant()
        return -not ($fname.StartsWith("hyph_en") -or $fname.StartsWith("hyph_und"))
    }
    return $false
}

function Invoke-NodeChecked([string[]]$nodeArgs) {
    & node $patchMjs @nodeArgs
    if ($LASTEXITCODE -ne 0) {
        throw "node patch_ipa.mjs failed ($LASTEXITCODE): $($nodeArgs -join ' ')"
    }
}

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("gecko-build-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $tempDir | Out-Null

try {
    # 1. Obtain GeckoKiosk.dylib
    $resolvedDylib = Join-Path $tempDir "GeckoKiosk.dylib"
    if ($DylibPath) {
        if (-not (Test-Path $DylibPath)) { throw "DylibPath not found: $DylibPath" }
        Copy-Item -Path $DylibPath -Destination $resolvedDylib -Force
    } elseif ($DylibFromIpa) {
        if (-not (Test-Path $DylibFromIpa)) { throw "DylibFromIpa not found: $DylibFromIpa" }
        $zd = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path $DylibFromIpa).Path)
        try {
            $de = $zd.GetEntry($APP + "Frameworks/GeckoKiosk.dylib")
            if (-not $de) { throw "GeckoKiosk.dylib not found inside $DylibFromIpa" }
            $fs = [System.IO.File]::Create($resolvedDylib)
            $ds = $de.Open()
            $ds.CopyTo($fs)
            $ds.Close()
            $fs.Close()
        } finally {
            $zd.Dispose()
        }
    } else {
        throw "Specify either -DylibPath or -DylibFromIpa"
    }

    $dylibHead = [System.IO.File]::ReadAllBytes($resolvedDylib)
    if ($dylibHead.Length -lt 32 -or [BitConverter]::ToUInt32($dylibHead, 0) -ne [uint32](0xfeedfacfL) -or [BitConverter]::ToUInt32($dylibHead, 12) -ne 6) {
        throw "GeckoKiosk.dylib is not a valid 64-bit iOS ARM64 Mach-O dylib"
    }

    # 2. Generate opaque 24bppRGB icons
    $assets = @{}
    $siteJsonObj = [ordered]@{
        homepage   = $Url
        websiteApp = $true
        version    = 4
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $assets[$APP + "GeckoSite.json"] = $utf8NoBom.GetBytes(($siteJsonObj | ConvertTo-Json -Compress))
    $assets[$APP + "Frameworks/GeckoKiosk.dylib"] = $dylibHead

    if ($IconPath) {
        if (-not (Test-Path $IconPath)) { throw "IconPath not found: $IconPath" }
        $srcImg = [System.Drawing.Image]::FromFile((Resolve-Path $IconPath).Path)
        try {
            $w = $srcImg.Width
            $h = $srcImg.Height
            $z = [Math]::Min($w, $h)
            $srcRect = New-Object System.Drawing.Rectangle([int](($w - $z) / 2), [int](($h - $z) / 2), $z, $z)

            $specs = @(
                @{ Suffix = "60x60@2x"; Size = 120 },
                @{ Suffix = "60x60@3x"; Size = 180 },
                @{ Suffix = "76x76@2x~ipad"; Size = 152 },
                @{ Suffix = "83.5x83.5@2x~ipad"; Size = 167 }
            )
            foreach ($sp in $specs) {
                $dim = $sp.Size
                $bmp = New-Object System.Drawing.Bitmap($dim, $dim, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
                $g = [System.Drawing.Graphics]::FromImage($bmp)
                $g.Clear([System.Drawing.Color]::White)
                $g.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceOver
                $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
                $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
                $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
                $destRect = New-Object System.Drawing.Rectangle(0, 0, $dim, $dim)
                $imgAttr = New-Object System.Drawing.Imaging.ImageAttributes
                $imgAttr.SetWrapMode([System.Drawing.Drawing2D.WrapMode]::TileFlipXY)
                $g.DrawImage($srcImg, $destRect, $srcRect.X, $srcRect.Y, $srcRect.Width, $srcRect.Height, [System.Drawing.GraphicsUnit]::Pixel, $imgAttr)
                $imgAttr.Dispose()
                $g.Dispose()

                $ms = New-Object System.IO.MemoryStream
                $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                $assets[$APP + "AntigravityIcon" + $sp.Suffix + ".png"] = $ms.ToArray()
                $ms.Dispose()
            }
        } finally {
            $srcImg.Dispose()
        }
    } else {
        throw "IconPath is required for Windows local build"
    }

    # 3. Repackage IPA
    $outFull = [System.IO.Path]::GetFullPath($OutputIpa)
    $outParent = Split-Path -Parent $outFull
    if ($outParent -and -not (Test-Path $outParent)) {
        New-Item -ItemType Directory -Force -Path $outParent | Out-Null
    }
    $stagingOut = Join-Path $tempDir "output.ipa"

    $binaries = @(
        ($APP + "Reynard"),
        ($APP + "PlugIns/OpenIn.appex/OpenIn"),
        ($APP + "PlugIns/Reynard Helper.appex/Reynard Helper"),
        ($APP + "ts_ptrace_jit"),
        ($APP + "jb_ptrace_jit")
    )

    $attrMap = @{}
    $zin = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path $BaseIpa).Path)
    $outStream = [System.IO.File]::Create($stagingOut)
    $zout = New-Object System.IO.Compression.ZipArchive($outStream, [System.IO.Compression.ZipArchiveMode]::Create, $false)

    try {
        $i = 0
        foreach ($info in $zin.Entries) {
            $p = $info.FullName
            if ($p.Contains("/_CodeSignature/") -or $p.Contains("embedded.mobileprovision") -or $assets.ContainsKey($p)) {
                continue
            }
            if (-not $NoSlim -and (Test-OptionalResource $p)) {
                continue
            }

            $attrMap[$p] = [BitConverter]::ToUInt32([BitConverter]::GetBytes([int]$info.ExternalAttributes), 0)
            $isDir = $p.EndsWith("/")
            if ($isDir) {
                $newEntry = $zout.CreateEntry($p, [System.IO.Compression.CompressionLevel]::NoCompression)
                $newEntry.LastWriteTime = $info.LastWriteTime
                $es = $newEntry.Open()
                $es.Close()
                continue
            }

            $newEntry = $zout.CreateEntry($p, [System.IO.Compression.CompressionLevel]::Optimal)
            $newEntry.LastWriteTime = $info.LastWriteTime

            if ($p.StartsWith($APP) -and $p.EndsWith("/Info.plist")) {
                $inTmp = Join-Path $tempDir "in.plist"
                $outTmp = Join-Path $tempDir "out.plist"
                $ms = New-Object System.IO.MemoryStream
                $src = $info.Open(); $src.CopyTo($ms); $src.Close()
                [System.IO.File]::WriteAllBytes($inTmp, $ms.ToArray())
                $ms.Dispose()

                Invoke-NodeChecked @("patch-plist", "--in", $inTmp, "--out", $outTmp, "--bundle-id", $BundleId, "--name", $AppName)
                $patchedBytes = [System.IO.File]::ReadAllBytes($outTmp)
                $dst = $newEntry.Open()
                $dst.Write($patchedBytes, 0, $patchedBytes.Length)
                $dst.Close()
            } elseif ($binaries -contains $p) {
                $inTmp = Join-Path $tempDir "in.bin"
                $outTmp = Join-Path $tempDir "out.bin"
                $ms = New-Object System.IO.MemoryStream
                $src = $info.Open(); $src.CopyTo($ms); $src.Close()
                [System.IO.File]::WriteAllBytes($inTmp, $ms.ToArray())
                $ms.Dispose()

                $injectFlag = if ($p -eq ($APP + "Reynard")) { "true" } else { "false" }
                Invoke-NodeChecked @("patch-macho", "--in", $inTmp, "--out", $outTmp, "--bundle-id", $BundleId, "--inject", $injectFlag)
                $patchedBytes = [System.IO.File]::ReadAllBytes($outTmp)
                $dst = $newEntry.Open()
                $dst.Write($patchedBytes, 0, $patchedBytes.Length)
                $dst.Close()
            } else {
                $src = $info.Open()
                $dst = $newEntry.Open()
                $src.CopyTo($dst, 1048576)
                $dst.Close()
                $src.Close()
            }
            $i++
        }

        foreach ($assetPath in $assets.Keys) {
            $data = $assets[$assetPath]
            $newEntry = $zout.CreateEntry($assetPath, [System.IO.Compression.CompressionLevel]::Optimal)
            $dst = $newEntry.Open()
            $dst.Write($data, 0, $data.Length)
            $dst.Close()
            if ($assetPath.EndsWith(".dylib")) {
                $attrMap[$assetPath] = [uint32](0x81ED0000L)
            } else {
                $attrMap[$assetPath] = [uint32](0x81A40000L)
            }
        }
    } finally {
        $zout.Dispose()
        $outStream.Dispose()
        $zin.Dispose()
    }

    # 4. Patch ZIP Central Directory Unix HostOS + POSIX modes
    $attrJsonPath = Join-Path $tempDir "attrs.json"
    [System.IO.File]::WriteAllText($attrJsonPath, ($attrMap | ConvertTo-Json -Compress), $utf8NoBom)
    Invoke-NodeChecked @("fix-zip", "--zip", $stagingOut, "--attrs", $attrJsonPath)

    Move-Item -Path $stagingOut -Destination $outFull -Force
    $size = (Get-Item $outFull).Length
    Write-Output "Created $outFull ($size bytes), bundle ID $BundleId, name '$AppName'"
} finally {
    Remove-Item -Recurse -Force -Path $tempDir -ErrorAction SilentlyContinue
}
