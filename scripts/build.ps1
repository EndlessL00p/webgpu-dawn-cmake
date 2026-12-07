#!/usr/bin/env pwsh
#Requires -Version 7.0

<#
.SYNOPSIS
	Builds Dawn for a platform and packages it as a release archive in dist/.

.DESCRIPTION
	Configures this project with the platform's preset (CMakePresets.json), builds the shared library,
	installs it into dist/stage, checks it, writes VERSIONS, and zips the stage as
	dist/webgpu-dawn-<Version>-<platform>.zip with a .sha256 file beside it.

	The checks:
	- Windows: the library and DXC link the static C runtime (no VCRUNTIME, MSVCP or UCRT imports);
	- Linux: the library needs no newer glibc than -MaxGlibc;
	- iOS: webgpu_dawn.framework is for the right platform, arm64 and iOS 17, and is found through
	  @rpath;
	- Android: the library is for the right ABI, links the C++ library statically, is aligned for
	  16 KB pages and exports the C API.

	CI runs exactly this script; ./scripts/smoke.ps1 then tests the archive.

.PARAMETER Platform
	The platform to build for: windows-x64, linux-x64 or macos-arm64 on that platform itself;
	ios-arm64 or iossimulator-arm64 on a Mac with Xcode; android-arm64 or android-x64 on Linux or a
	Mac, with the Android NDK in ANDROID_NDK_ROOT. Defaults to this machine's own platform.

.PARAMETER Version
	The archive's version label, such as v20261204.172925-1. Defaults to dev.

.PARAMETER BuildDir
	The build folder. Defaults to build. Dawn's dependencies nest deeply, so on Windows a short path
	such as C:/b keeps file paths under Windows' 260-character limit.

.PARAMETER MaxGlibc
	Linux only: fail if the library needs a newer glibc than this, such as 2.28.

.EXAMPLE
	./scripts/build.ps1 -Version v20261204.172925-1 -BuildDir C:/b

.EXAMPLE
	ANDROID_NDK_ROOT=~/Android/Sdk/ndk/28.2.13676358 ./scripts/build.ps1 -Platform android-arm64
#>
param(
	[string] $Platform = '',
	[string] $Version = 'dev',
	[string] $BuildDir = 'build',
	[string] $MaxGlibc = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Set-Location (Join-Path $PSScriptRoot '..')

if (-not $Platform) { $Platform = Get-HostPlatform }
Assert-CanBuild $Platform
if ($IsWindows) { Enter-VisualStudioShell }

$Dist = 'dist'
$Stage = Join-Path $Dist 'stage'
Remove-Item -Recurse -Force $Stage -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $Stage | Out-Null

Invoke-Checked cmake --preset $Platform -B $BuildDir
Invoke-Checked cmake --build $BuildDir --parallel
if (Test-AndroidPlatform $Platform)
{
	# The NDK compiles with debug information in every configuration; apps ship without it.
	Invoke-Checked cmake --install $BuildDir --prefix $Stage --strip
}
else
{
	Invoke-Checked cmake --install $BuildDir --prefix $Stage
}

# Checks on what was built.
$Notes = @()
if ($IsWindows)
{
	foreach ($Library in @('bin/webgpu_dawn.dll', 'bin/dxcompiler.dll'))
	{
		$Path = Join-Path $Stage $Library
		if (-not (Test-Path $Path)) { throw "$Library is missing from the archive." }
		$Imports = @(dumpbin /nologo /dependents $Path | Where-Object { $_ -match '^\s+\S+\.dll\s*$' } | ForEach-Object { $_.Trim() })
		$Runtime = @($Imports | Where-Object { $_ -match '^(vcruntime|msvcp|api-ms-win-crt-)' })
		if ($Runtime.Count -gt 0)
		{
			throw "$Library links the dynamic C runtime ($($Runtime -join ', ')); it must link the static one."
		}
		$Notes += "imports:  $Library -> $($Imports -join ', ')"
	}
}
elseif (Test-IosPlatform $Platform)
{
	# LC_BUILD_VERSION's platform: 2 is iOS, 7 the iOS simulator.
	$Simulator = $Platform -like 'iossimulator-*'
	$Framework = Join-Path $Stage 'lib/webgpu_dawn.framework'
	$Library = Join-Path $Framework 'webgpu_dawn'
	if (-not (Test-Path $Library)) { throw 'lib/webgpu_dawn.framework/webgpu_dawn is missing from the archive.' }
	$Load = (otool -l $Library) -join "`n"
	$BuildVersion = [regex]::Match($Load, 'cmd LC_BUILD_VERSION.*?platform (\d+).*?minos (\S+)', 'Singleline')
	if (-not $BuildVersion.Success) { throw 'The framework has no LC_BUILD_VERSION.' }
	$ExpectedPlatform = if ($Simulator) { '7' } else { '2' }
	if ($BuildVersion.Groups[1].Value -ne $ExpectedPlatform)
	{
		throw "The framework is built for platform $($BuildVersion.Groups[1].Value), not $ExpectedPlatform ($Platform)."
	}
	$MinimumOs = $BuildVersion.Groups[2].Value
	if ([version]$MinimumOs -gt [version]'17.0') { throw "The framework needs iOS $MinimumOs, newer than 17.0." }
	$Architectures = (lipo -archs $Library).Trim()
	if ($Architectures -ne 'arm64') { throw "The framework holds $Architectures, not arm64 alone." }
	$InstallName = @(otool -D $Library)[-1].Trim()
	if ($InstallName -ne '@rpath/webgpu_dawn.framework/webgpu_dawn')
	{
		throw "The framework's install name is $InstallName, not @rpath/webgpu_dawn.framework/webgpu_dawn."
	}
	$PlistPlatform = (plutil -extract CFBundleSupportedPlatforms.0 raw -o - (Join-Path $Framework 'Info.plist')).Trim()
	$ExpectedPlist = if ($Simulator) { 'iPhoneSimulator' } else { 'iPhoneOS' }
	if ($PlistPlatform -ne $ExpectedPlist) { throw "The framework's Info.plist names $PlistPlatform, not $ExpectedPlist." }
	$Exported = Get-ChildItem (Join-Path $Stage 'lib/cmake/Dawn/DawnTargets-*.cmake') | Get-Content -Raw
	if ($Exported -notmatch 'webgpu_dawn\.framework/webgpu_dawn') { throw 'The exported target does not point into the framework.' }
	$Notes += "ios:      $MinimumOs or later$(if ($Simulator) { ', simulator' })"
	$Notes += "sdk:      $((xcrun --sdk $(if ($Simulator) { 'iphonesimulator' } else { 'iphoneos' }) --show-sdk-version).Trim())"
}
elseif (Test-AndroidPlatform $Platform)
{
	$Library = Join-Path $Stage 'lib/libwebgpu_dawn.so'
	if (-not (Test-Path $Library)) { throw 'lib/libwebgpu_dawn.so is missing from the archive.' }
	$ReadElf = Get-NdkTool 'llvm-readelf'
	$Machine = ((& $ReadElf -h $Library) | Select-String -Pattern '^\s*Machine:\s*(.+)$').Matches[0].Groups[1].Value.Trim()
	$ExpectedMachine = if ($Platform -eq 'android-arm64') { 'AArch64' } else { 'Advanced Micro Devices X86-64' }
	if ($Machine -ne $ExpectedMachine) { throw "libwebgpu_dawn.so is built for $Machine, not $ExpectedMachine." }
	$Needed = @((& $ReadElf -d $Library) | Select-String -Pattern '\(NEEDED\).*\[(.+)\]' | ForEach-Object { $_.Matches[0].Groups[1].Value })
	if ($Needed -contains 'libc++_shared.so') { throw 'libwebgpu_dawn.so needs libc++_shared.so; it must link the C++ library statically.' }
	$Alignments = @((& $ReadElf -l --wide $Library) | Select-String -Pattern '^\s*LOAD\s.*\s(0x[0-9a-fA-F]+)\s*$' |
		ForEach-Object { [Convert]::ToInt64($_.Matches[0].Groups[1].Value, 16) })
	if ($Alignments.Count -eq 0) { throw 'No LOAD segments were found in libwebgpu_dawn.so.' }
	$Smallest = ($Alignments | Measure-Object -Minimum).Minimum
	if ($Smallest -lt 16384) { throw "libwebgpu_dawn.so has a LOAD segment aligned to $Smallest bytes; 16 KB pages need 16384." }
	$Exports = (& $ReadElf --dyn-syms --wide $Library) -join "`n"
	if ($Exports -notmatch '\swgpuCreateInstance\b') { throw 'libwebgpu_dawn.so does not export wgpuCreateInstance.' }
	$Revision = (Get-Content (Join-Path $env:ANDROID_NDK_ROOT 'source.properties') | Select-String -Pattern '^Pkg\.Revision\s*=\s*(\S+)').Matches[0].Groups[1].Value
	$Notes += "android:  API 29 or later, $(if ($Platform -eq 'android-arm64') { 'arm64-v8a' } else { 'x86_64' })"
	$Notes += "ndk:      $Revision"
	$Notes += "needs:    $($Needed -join ', ')"
	$Notes += "pages:    LOAD segments aligned to $Smallest bytes"
}
elseif ($IsMacOS)
{
	$Library = Join-Path $Stage 'lib/libwebgpu_dawn.dylib'
	$MinimumOs = (otool -l $Library | Select-String -Pattern '^\s+minos (\S+)' | Select-Object -First 1).Matches[0].Groups[1].Value
	$Notes += "macos:    $MinimumOs or later"
}
else
{
	$Library = Join-Path $Stage 'lib/libwebgpu_dawn.so'
	$Glibc = objdump -T $Library | Select-String -Pattern 'GLIBC_([0-9.]+)' -AllMatches |
		ForEach-Object { $_.Matches } | ForEach-Object { [version]$_.Groups[1].Value } | Sort-Object -Unique | Select-Object -Last 1
	if ($MaxGlibc -and $Glibc -gt [version]$MaxGlibc)
	{
		throw "libwebgpu_dawn.so needs glibc $Glibc, newer than $MaxGlibc."
	}
	$Notes += "glibc:    $Glibc or later"
}

# Provenance: exactly what is in the archive.
function Get-CacheValue([string] $Key)
{
	$Hit = Select-String -Path (Join-Path $BuildDir 'CMakeCache.txt') -Pattern "^${Key}:\w+=(.*)$" | Select-Object -First 1
	if (-not $Hit) { throw "$Key is not in $BuildDir/CMakeCache.txt." }
	return $Hit.Matches[0].Groups[1].Value
}
$CompilerFile = Get-ChildItem (Join-Path $BuildDir 'CMakeFiles/*/CMakeCXXCompiler.cmake') | Select-Object -First 1
$CompilerText = Get-Content -Raw $CompilerFile
$Compiler = [regex]::Match($CompilerText, 'set\(CMAKE_CXX_COMPILER "([^"]+)"\)').Groups[1].Value
$CompilerId = [regex]::Match($CompilerText, 'set\(CMAKE_CXX_COMPILER_ID "([^"]+)"\)').Groups[1].Value
$CompilerVersion = [regex]::Match($CompilerText, 'set\(CMAKE_CXX_COMPILER_VERSION "([^"]+)"\)').Groups[1].Value
$DawnSource = Join-Path $BuildDir '_deps/dawn-src'
@(
	"package:  webgpu-dawn-cmake $Version"
	"dawn:     $(Get-CacheValue 'DAWN_TAG') ($(git -C $DawnSource rev-parse HEAD))"
	"compiler: $CompilerId $CompilerVersion ($Compiler)"
	"platform: $Platform"
	$Notes
	"built:    $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC"
) | Set-Content (Join-Path $Stage 'VERSIONS')

# The archive and its checksum.
$Name = "webgpu-dawn-$Version-$Platform"
$Zip = Join-Path $Dist "$Name.zip"
Remove-Item $Zip -ErrorAction SilentlyContinue
Compress-Archive -Path "$Stage/*" -DestinationPath $Zip
$Hash = (Get-FileHash -Algorithm SHA256 $Zip).Hash.ToLower()
"$Hash  $Name.zip" | Set-Content (Join-Path $Dist "$Name.zip.sha256")

Get-Content (Join-Path $Stage 'VERSIONS') | Write-Host
Write-Host "packaged $Zip"
Write-Host "sha256   $Hash"
