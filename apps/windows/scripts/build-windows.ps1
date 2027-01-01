param(
    [ValidateSet("Debug", "Release")]
    [string]$Configuration = "Release",
    [ValidateSet("win-arm64", "win-x64")]
    [string]$Runtime = "win-arm64",
    [string]$KernelDir = "",
    [string]$LibmpvDir = "",
    [switch]$RequireLibmpv,
    [switch]$SkipTests,
    [switch]$AllowMissingCore,
    [switch]$SelfContained,
    [switch]$FrameworkDependent,
    [switch]$Publish
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$appDir = Split-Path -Parent $scriptDir
$repoRoot = Split-Path -Parent (Split-Path -Parent $appDir)
$csproj = Join-Path $appDir "Scena.Windows.csproj"
$testProj = Join-Path $appDir "Scena.Windows.Tests\Scena.Windows.Tests.csproj"

function Find-CoreDll([string]$dir) {
    if ([string]::IsNullOrWhiteSpace($dir)) { return $null }
    foreach ($name in @("spina_kernel.dll", "scena_core.dll")) {
        $candidate = Join-Path $dir $name
        if (Test-Path $candidate) { return (Resolve-Path $candidate).Path }
    }
    return $null
}

function Find-LibmpvDll([string]$dir) {
    if ([string]::IsNullOrWhiteSpace($dir)) { return $null }
    $candidate = Join-Path $dir "libmpv-2.dll"
    if (Test-Path $candidate) { return (Resolve-Path $candidate).Path }
    return $null
}

function Get-PeMachineArchitecture([string]$dllPath) {
    $fs = [System.IO.File]::OpenRead($dllPath)
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        if ($fs.Length -lt 0x40) { return $null }
        if ($br.ReadUInt16() -ne 0x5A4D) { return $null } # MZ
        $fs.Seek(0x3C, [System.IO.SeekOrigin]::Begin) | Out-Null
        $peOffset = $br.ReadInt32()
        if ($peOffset -lt 0 -or ($peOffset + 6) -gt $fs.Length) { return $null }
        $fs.Seek($peOffset, [System.IO.SeekOrigin]::Begin) | Out-Null
        if ($br.ReadUInt32() -ne 0x00004550) { return $null } # PE\0\0
        return $br.ReadUInt16()
    }
    finally {
        $fs.Dispose()
    }
}

function Assert-PeMachineMatchesRuntime([string]$dllPath, [string]$expectedRuntime, [string]$label) {
    $expectedMachine = if ($expectedRuntime -eq "win-arm64") { 0xAA64 } else { 0x8664 }
    $actualMachine = Get-PeMachineArchitecture $dllPath
    if ($null -eq $actualMachine) {
        Write-Error "$label at '$dllPath' is not a valid PE binary."
        exit 2
    }
    if ($actualMachine -ne $expectedMachine) {
        $expHex = "0x{0:X4}" -f $expectedMachine
        $actHex = "0x{0:X4}" -f $actualMachine
        Write-Error "$label architecture mismatch for '$dllPath': expected $expectedRuntime ($expHex), got $actHex."
        exit 2
    }
    Write-Host "==> Verified PE machine for $label ($expectedRuntime): 0x$('{0:X4}' -f $actualMachine)"
}

$resolvedCoreDll = Find-CoreDll $KernelDir
if (-not $resolvedCoreDll) {
    $resolvedCoreDll = Find-CoreDll (Join-Path $appDir "Native\$Runtime")
}
if (-not $resolvedCoreDll) {
    $resolvedCoreDll = Find-CoreDll (Join-Path $repoRoot "core\target\release")
}

if (-not $resolvedCoreDll -and -not $AllowMissingCore) {
    Write-Error ("Native Rust core DLL (spina_kernel.dll / scena_core.dll) not found for $Runtime. " +
        "Stage it in apps\windows\Native\$Runtime, pass -KernelDir <dir>, build core/ with cargo build --release, " +
        "or pass -AllowMissingCore to build without native core verification.")
    exit 2
}
if ($resolvedCoreDll) {
    Assert-PeMachineMatchesRuntime $resolvedCoreDll $Runtime "Core DLL"
}

$resolvedLibmpvDll = Find-LibmpvDll $LibmpvDir
if (-not $resolvedLibmpvDll) {
    $resolvedLibmpvDll = Find-LibmpvDll (Join-Path $appDir "Native\$Runtime")
}
if (-not $resolvedLibmpvDll -and -not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $resolvedLibmpvDll = Find-LibmpvDll (Join-Path $env:LOCALAPPDATA "Scena\deps\libmpv\$Runtime")
}
if (-not $resolvedLibmpvDll -and -not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
    $resolvedLibmpvDll = Find-LibmpvDll (Join-Path $env:USERPROFILE "scena-deps\libmpv\$Runtime")
}

if ($RequireLibmpv -and -not $resolvedLibmpvDll) {
    Write-Error ("libmpv-2.dll not found for $Runtime (-RequireLibmpv was specified). " +
        "Stage it in apps\windows\Native\$Runtime or %LOCALAPPDATA%\Scena\deps\libmpv\$Runtime, or pass -LibmpvDir <dir>.")
    exit 2
}
if ($resolvedLibmpvDll) {
    Assert-PeMachineMatchesRuntime $resolvedLibmpvDll $Runtime "libmpv-2.dll"
    if ($LibmpvDir -eq "") {
        $LibmpvDir = Split-Path -Parent $resolvedLibmpvDll
    }
}

$useSelfContained = if ($FrameworkDependent) {
    $false
} elseif ($SelfContained -or $Publish) {
    $true
} else {
    $false
}

$scArgs = if ($useSelfContained) {
    @("--self-contained", "-p:WindowsAppSDKSelfContained=true")
} else {
    @("--no-self-contained", "-p:WindowsAppSDKSelfContained=false")
}

$buildArgs = @("build", $csproj, "-c", $Configuration, "-r", $Runtime) + $scArgs
if ($KernelDir -ne "") {
    $buildArgs += "-p:ScenaKernelDir=$KernelDir"
}
if ($LibmpvDir -ne "") {
    $buildArgs += "-p:ScenaLibmpvDir=$LibmpvDir"
}

Write-Host "==> Building Scena.Windows ($Configuration, $Runtime, SelfContained=$useSelfContained)"
& dotnet @buildArgs
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if ($Publish) {
    $pubArgs = @("publish", $csproj, "-c", $Configuration, "-r", $Runtime) + $scArgs
    if ($KernelDir -ne "") {
        $pubArgs += "-p:ScenaKernelDir=$KernelDir"
    }
    if ($LibmpvDir -ne "") {
        $pubArgs += "-p:ScenaLibmpvDir=$LibmpvDir"
    }
    Write-Host "==> Publishing Scena.Windows ($Configuration, $Runtime, SelfContained=$useSelfContained)"
    & dotnet @pubArgs
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

if (-not $SkipTests -and (Test-Path $testProj)) {
    if ($resolvedCoreDll) {
        $coreDirForTests = Split-Path -Parent $resolvedCoreDll
        $testArgs = @("test", $testProj, "-c", $Configuration, "-r", $Runtime, "-p:ScenaKernelDir=$coreDirForTests")
        if ($LibmpvDir -ne "") {
            $testArgs += "-p:ScenaLibmpvDir=$LibmpvDir"
        } elseif ($resolvedLibmpvDll) {
            $testArgs += "-p:ScenaLibmpvDir=$(Split-Path -Parent $resolvedLibmpvDll)"
        }
        $prevRequirePixelTest = $env:SCENA_REQUIRE_LIBMPV_PIXEL_TEST
        if ($RequireLibmpv) {
            $env:SCENA_REQUIRE_LIBMPV_PIXEL_TEST = "1"
            $testArgs += @("--logger", "console;verbosity=normal")
        }
        if ($Configuration -eq "Debug") {
            $env:SCENA_CORE_DLL = $resolvedCoreDll
            if ($resolvedLibmpvDll) {
                $env:SCENA_LIBMPV_DLL = $resolvedLibmpvDll
            }
        }
        Write-Host "==> Testing Scena.Windows.Tests ($Configuration, $Runtime) with core from $coreDirForTests"
        try {
            & dotnet @testArgs
            if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
        } finally {
            $env:SCENA_REQUIRE_LIBMPV_PIXEL_TEST = $prevRequirePixelTest
        }
    } elseif ($AllowMissingCore) {
        Write-Warning "==> Skipping Scena.Windows.Tests because no native core DLL was found and -AllowMissingCore was specified."
    } else {
        Write-Error "Native core DLL disappeared before test execution."
        exit 2
    }
}
