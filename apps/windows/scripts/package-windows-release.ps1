param(
    [string]$Version = "",
    [string[]]$Runtimes = @("win-arm64", "win-x64"),
    [string]$OutDir = "",
    [string]$KernelDir = "",
    [string]$LibmpvDir = "",
    [string]$CertPfxPath = "",
    [string]$CertPfxPassword = "",
    [string]$CertThumbprint = "",
    [switch]$EphemeralSelfSign,
    [string]$TimestampUrl = "http://timestamp.digicert.com",
    [switch]$NoTimestamp,
    [switch]$SkipBuild,
    [switch]$SkipTests
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$appDir = Split-Path -Parent $scriptDir
$repoRoot = Split-Path -Parent (Split-Path -Parent $appDir)
$csprojPath = Join-Path $appDir "Scena.Windows.csproj"
$buildScript = Join-Path $scriptDir "build-windows.ps1"

if ([string]::IsNullOrWhiteSpace($Version)) {
    [xml]$csprojXml = Get-Content -Path $csprojPath -Raw
    $verNode = $csprojXml.SelectSingleNode("/Project/PropertyGroup/Version")
    if (-not $verNode -or [string]::IsNullOrWhiteSpace($verNode.InnerText)) {
        throw "Could not read <Version> from $csprojPath."
    }
    $Version = $verNode.InnerText.Trim()
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') {
    throw "Invalid -Version '$Version' (expected X.Y.Z)."
}

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $repoRoot "build\release-windows"
}

if ([string]::IsNullOrWhiteSpace($CertPfxPath)) { $CertPfxPath = $env:SCENA_WINDOWS_CERT_PFX }
if ([string]::IsNullOrWhiteSpace($CertPfxPassword)) { $CertPfxPassword = $env:SCENA_WINDOWS_CERT_PASSWORD }
if ([string]::IsNullOrWhiteSpace($CertThumbprint)) { $CertThumbprint = $env:SCENA_WINDOWS_CERT_THUMBPRINT }

$signModes = 0
if (-not [string]::IsNullOrWhiteSpace($CertPfxPath)) { $signModes++ }
if (-not [string]::IsNullOrWhiteSpace($CertThumbprint)) { $signModes++ }
if ($EphemeralSelfSign) { $signModes++ }
if ($signModes -ne 1) {
    throw "Specify exactly one signing source: -CertPfxPath (or SCENA_WINDOWS_CERT_PFX), -CertThumbprint (or SCENA_WINDOWS_CERT_THUMBPRINT), or -EphemeralSelfSign."
}

function Find-SignTool {
    $cmd = Get-Command signtool.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }

    $preferArm64 = $env:PROCESSOR_ARCHITECTURE -eq "ARM64" -or $env:PROCESSOR_ARCHITEW6432 -eq "ARM64"
    $archOrder = if ($preferArm64) { @("arm64", "x64") } else { @("x64", "arm64") }

    $searchRoots = New-Object System.Collections.Generic.List[string]
    foreach ($pf in @(${env:ProgramFiles(x86)}, $env:ProgramFiles)) {
        if (-not [string]::IsNullOrWhiteSpace($pf)) {
            $searchRoots.Add((Join-Path $pf "Windows Kits\10\bin"))
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:NUGET_PACKAGES)) {
        $searchRoots.Add((Join-Path $env:NUGET_PACKAGES "microsoft.windows.sdk.buildtools"))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $searchRoots.Add((Join-Path $env:USERPROFILE ".nuget\packages\microsoft.windows.sdk.buildtools"))
    }

    foreach ($root in $searchRoots) {
        if (-not (Test-Path $root)) { continue }
        foreach ($arch in $archOrder) {
            $found = Get-ChildItem -Path $root -Recurse -Filter signtool.exe -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -match "\\$arch\\signtool\.exe$" } |
                Sort-Object FullName -Descending |
                Select-Object -First 1
            if ($found) { return $found.FullName }
        }
    }

    throw "signtool.exe not found (install Windows SDK Signing Tools or restore Microsoft.Windows.SDK.BuildTools)."
}

function Get-PeImportedDlls([string]$DllPath) {
    $bytes = [System.IO.File]::ReadAllBytes($DllPath)
    if ($bytes.Length -lt 64 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw "Not a valid PE file: $DllPath"
    }
    $peOffset = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOffset + 24 -gt $bytes.Length) { throw "Truncated PE header: $DllPath" }
    $sig = [BitConverter]::ToUInt32($bytes, $peOffset)
    if ($sig -ne 0x00004550) { throw "Invalid PE signature: $DllPath" }

    $numSections = [BitConverter]::ToUInt16($bytes, $peOffset + 6)
    $optSize = [BitConverter]::ToUInt16($bytes, $peOffset + 20)
    $optOffset = $peOffset + 24
    $magic = [BitConverter]::ToUInt16($bytes, $optOffset)
    if ($magic -eq 0x20B) {
        $importDirOffset = $optOffset + 112 + 8
    } elseif ($magic -eq 0x10B) {
        $importDirOffset = $optOffset + 96 + 8
    } else {
        throw "Unsupported PE optional header magic 0x$($magic.ToString('X')): $DllPath"
    }
    $importRva = [BitConverter]::ToUInt32($bytes, $importDirOffset)
    if ($importRva -eq 0) { return @() }

    $secTable = $optOffset + $optSize
    $sections = @()
    for ($i = 0; $i -lt $numSections; $i++) {
        $s = $secTable + ($i * 40)
        $sections += [PSCustomObject]@{
            VirtualSize = [BitConverter]::ToUInt32($bytes, $s + 8)
            VirtualAddress = [BitConverter]::ToUInt32($bytes, $s + 12)
            RawSize = [BitConverter]::ToUInt32($bytes, $s + 16)
            RawPointer = [BitConverter]::ToUInt32($bytes, $s + 20)
        }
    }

    function RvaToOffset([uint32]$rva) {
        foreach ($sec in $sections) {
            $span = [Math]::Max($sec.VirtualSize, $sec.RawSize)
            if ($rva -ge $sec.VirtualAddress -and $rva -lt ($sec.VirtualAddress + $span)) {
                return [int]($sec.RawPointer + ($rva - $sec.VirtualAddress))
            }
        }
        return -1
    }

    $descOffset = RvaToOffset $importRva
    if ($descOffset -lt 0) { throw "Could not resolve PE import table RVA for $DllPath" }

    $dlls = New-Object System.Collections.Generic.List[string]
    while ($descOffset + 20 -le $bytes.Length) {
        $nameRva = [BitConverter]::ToUInt32($bytes, $descOffset + 12)
        if ($nameRva -eq 0) { break }
        $nameOff = RvaToOffset $nameRva
        if ($nameOff -ge 0) {
            $end = $nameOff
            while ($end -lt $bytes.Length -and $bytes[$end] -ne 0) { $end++ }
            $dlls.Add([System.Text.Encoding]::ASCII.GetString($bytes, $nameOff, $end - $nameOff))
        }
        $descOffset += 20
    }
    return $dlls
}

function Assert-StaticCrtDll([string]$DllPath) {
    if (-not (Test-Path $DllPath)) {
        throw "Required native core DLL missing: $DllPath"
    }
    $imports = @(Get-PeImportedDlls $DllPath)
    $bad = @($imports | Where-Object {
        $_ -match '^(vcruntime\d+(_\d+)?|msvcp\d+(_\d+)?|api-ms-win-crt-)'
    })
    if ($bad.Count -gt 0) {
        throw "Dynamic CRT dependency detected in ${DllPath}: $($bad -join ', '). Build Rust core with static CRT (+crt-static)."
    }
    Write-Host "OK: Verified static-CRT core DLL ($DllPath; $($imports.Count) imports checked)"
}

function Resolve-PublishDir([string]$Runtime) {
    $platform = if ($Runtime -eq "win-arm64") { "ARM64" } else { "x64" }
    $candidates = @(
        (Join-Path $appDir "bin\$platform\Release\net9.0-windows10.0.26100.0\$Runtime\publish"),
        (Join-Path $appDir "bin\Release\net9.0-windows10.0.26100.0\$Runtime\publish")
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { return (Resolve-Path $c).Path }
    }
    throw "Publish directory not found for $Runtime. Checked: $($candidates -join '; ')"
}

$signtool = Find-SignTool
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$cerPath = Join-Path $OutDir "Scena-Windows-SelfSigned.cer"
$tempCert = $null
$signArgs = @("sign", "/fd", "SHA256")

try {
    if ($EphemeralSelfSign) {
        Write-Warning "Using ephemeral self-signed Authenticode certificate (-EphemeralSelfSign). Not suitable for persistent trust."
        $tempCert = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=Scena" -CertStoreLocation "Cert:\CurrentUser\My" -NotAfter (Get-Date).AddYears(1)
        Export-Certificate -Cert $tempCert -FilePath $cerPath -Force | Out-Null
        $signArgs += @("/sha1", $tempCert.Thumbprint)
    } elseif (-not [string]::IsNullOrWhiteSpace($CertPfxPath)) {
        if (-not (Test-Path $CertPfxPath)) { throw "PFX file not found: $CertPfxPath" }
        $resolvedPfx = (Resolve-Path $CertPfxPath).Path
        $securePw = $null
        if (-not [string]::IsNullOrEmpty($CertPfxPassword)) {
            $securePw = ConvertTo-SecureString $CertPfxPassword -AsPlainText -Force
        }
        $pfxCert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($resolvedPfx, $securePw)
        Export-Certificate -Cert $pfxCert -FilePath $cerPath -Force | Out-Null
        $signArgs += @("/f", $resolvedPfx)
        if (-not [string]::IsNullOrEmpty($CertPfxPassword)) {
            $signArgs += @("/p", $CertPfxPassword)
        }
    } else {
        $thumb = $CertThumbprint.Replace(" ", "").ToUpperInvariant()
        $cert = Get-ChildItem "Cert:\CurrentUser\My\$thumb" -ErrorAction SilentlyContinue
        if (-not $cert) {
            $cert = Get-ChildItem "Cert:\LocalMachine\My\$thumb" -ErrorAction SilentlyContinue
        }
        if (-not $cert -or -not $cert.HasPrivateKey) {
            throw "Signing certificate '$thumb' with private key not found in CurrentUser\My or LocalMachine\My."
        }
        Export-Certificate -Cert $cert -FilePath $cerPath -Force | Out-Null
        $signArgs += @("/sha1", $thumb)
    }

    if (-not $NoTimestamp -and -not $EphemeralSelfSign -and -not [string]::IsNullOrWhiteSpace($TimestampUrl)) {
        $signArgs += @("/tr", $TimestampUrl, "/td", "SHA256")
    }

    $sumFiles = New-Object System.Collections.Generic.List[string]
    foreach ($rt in $Runtimes) {
        if ($rt -notin @("win-arm64", "win-x64")) {
            throw "Unsupported runtime '$rt' (expected win-arm64 or win-x64)."
        }
        if (-not $SkipBuild) {
            $buildParams = @{
                Configuration = "Release"
                Runtime = $rt
                SelfContained = $true
                Publish = $true
                SkipTests = $SkipTests
            }
            if ($KernelDir -ne "") { $buildParams["KernelDir"] = $KernelDir }
            if ($LibmpvDir -ne "") { $buildParams["LibmpvDir"] = $LibmpvDir }
            & $buildScript @buildParams
            if ($LASTEXITCODE -ne 0) { throw "build-windows.ps1 failed for $rt (exit $LASTEXITCODE)." }
        }

        $pubDir = Resolve-PublishDir $rt
        $coreclr = Join-Path $pubDir "coreclr.dll"
        if (-not (Test-Path $coreclr)) {
            throw "Self-contained check failed: coreclr.dll missing in $pubDir"
        }
        Write-Host "OK: Verified self-contained runtime ($coreclr)"

        $coreDll = @(@("spina_kernel.dll", "scena_core.dll") |
            ForEach-Object { Join-Path $pubDir $_ } |
            Where-Object { Test-Path $_ }) |
            Select-Object -First 1
        if (-not $coreDll) {
            throw "Native Rust core DLL (spina_kernel.dll / scena_core.dll) missing in $pubDir"
        }
        Assert-StaticCrtDll $coreDll

        $exePath = Join-Path $pubDir "Scena.Windows.exe"
        if (-not (Test-Path $exePath)) {
            throw "Executable missing in publish dir: $exePath"
        }

        foreach ($target in @($coreDll, $exePath)) {
            & $signtool @signArgs $target
            if ($LASTEXITCODE -ne 0) { throw "signtool failed for $target (exit $LASTEXITCODE)." }
            $sig = Get-AuthenticodeSignature -FilePath $target
            if (-not $sig.SignerCertificate) {
                throw "Signature verification failed (missing signer certificate): $target"
            }
            if (-not $EphemeralSelfSign -and $sig.Status -ne "Valid") {
                throw "Signature status for $target is '$($sig.Status)' (expected Valid)."
            }
        }

        $archSlug = if ($rt -eq "win-arm64") { "arm64" } else { "x64" }
        $zipName = "Scena-$Version-windows-$archSlug.zip"
        $zipPath = Join-Path $OutDir $zipName
        if (Test-Path $zipPath) { Remove-Item -Path $zipPath -Force }
        Compress-Archive -Path (Join-Path $pubDir "*") -DestinationPath $zipPath -Force
        Write-Host "OK: Packed $zipPath"
        $sumFiles.Add($zipName)
    }

    $sumFiles.Add((Split-Path -Leaf $cerPath))
    $sumLines = foreach ($name in $sumFiles) {
        $full = Join-Path $OutDir $name
        $hash = (Get-FileHash -Path $full -Algorithm SHA256).Hash.ToLowerInvariant()
        "$hash  $name"
    }
    Set-Content -Path (Join-Path $OutDir "SHA256SUMS.txt") -Value ($sumLines -join "`n") -Encoding UTF8
    Write-Host "OK: Wrote $(Join-Path $OutDir 'SHA256SUMS.txt')"
}
finally {
    if ($tempCert -and (Test-Path "Cert:\CurrentUser\My\$($tempCert.Thumbprint)")) {
        Remove-Item -Path "Cert:\CurrentUser\My\$($tempCert.Thumbprint)" -Force -ErrorAction SilentlyContinue
    }
}
