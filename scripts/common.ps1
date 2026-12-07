# Shared helpers for the scripts in this folder. Dot-source, don't run:
#   . (Join-Path $PSScriptRoot 'common.ps1')

# Runs a native command and stops on a failing exit code, which $ErrorActionPreference = 'Stop'
# alone does not cover.
function Invoke-Checked
{
	& $args[0] @($args[1..($args.Count - 1)])
	if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}

# Every platform an archive is built for, by its label (and the preset of that name).
$Platforms = @('windows-x64', 'linux-x64', 'macos-arm64', 'ios-arm64', 'iossimulator-arm64', 'android-arm64', 'android-x64')

# The platform label of archives built on this machine: windows-x64, linux-x64 or macos-arm64.
function Get-HostPlatform
{
	if ($IsWindows) { return 'windows-x64' }
	if ($IsMacOS) { return 'macos-arm64' }
	return 'linux-x64'
}

function Test-IosPlatform([string] $Platform) { return $Platform -like 'ios*' }
function Test-AndroidPlatform([string] $Platform) { return $Platform -like 'android-*' }

# Stops unless this machine can build for the platform: its own desktop platform, iOS on a Mac with
# Xcode, or Android on Linux or a Mac with the NDK in ANDROID_NDK_ROOT.
function Assert-CanBuild([string] $Platform)
{
	if ($Platform -notin $Platforms) { throw "Unknown platform '$Platform': one of $($Platforms -join ', ')." }
	if (Test-IosPlatform $Platform)
	{
		if (-not $IsMacOS) { throw "$Platform is built on a Mac, with Xcode." }
	}
	elseif (Test-AndroidPlatform $Platform)
	{
		if ($IsWindows) { throw "$Platform is built on Linux or a Mac." }
		if (-not $env:ANDROID_NDK_ROOT -or -not (Test-Path (Join-Path $env:ANDROID_NDK_ROOT 'build/cmake/android.toolchain.cmake')))
		{
			throw "$Platform needs the Android NDK: set ANDROID_NDK_ROOT to it."
		}
	}
	elseif ($Platform -ne (Get-HostPlatform))
	{
		throw "$Platform is built on $Platform itself; this machine is $(Get-HostPlatform)."
	}
}

# A preset's CMake settings, with those it inherits, as -D arguments (and the toolchain file's), so
# the smoke test is built for a platform exactly as the archive was.
function Get-PresetArguments([string] $Platform)
{
	$Presets = @((Get-Content -Raw (Join-Path $PSScriptRoot '../CMakePresets.json') | ConvertFrom-Json).configurePresets)
	$Variables = [ordered]@{}
	$Toolchain = $null
	$Chain = @()
	$Name = $Platform
	while ($Name)
	{
		$Preset = $Presets | Where-Object { $_.name -eq $Name }
		if (-not $Preset) { throw "No preset '$Name' in CMakePresets.json." }
		$Chain = @($Preset) + $Chain
		$Name = if ($Preset.PSObject.Properties['inherits']) { @($Preset.inherits)[0] } else { $null }
	}
	foreach ($Preset in $Chain)
	{
		if ($Preset.PSObject.Properties['toolchainFile']) { $Toolchain = $Preset.toolchainFile }
		if ($Preset.PSObject.Properties['cacheVariables'])
		{
			foreach ($Property in $Preset.cacheVariables.PSObject.Properties) { $Variables[$Property.Name] = $Property.Value }
		}
	}
	$Arguments = @()
	if ($Toolchain)
	{
		$Expanded = [regex]::Replace($Toolchain, '\$env\{(\w+)\}', { param($Match) [Environment]::GetEnvironmentVariable($Match.Groups[1].Value) })
		$Arguments += "-DCMAKE_TOOLCHAIN_FILE=$Expanded"
	}
	foreach ($Key in $Variables.Keys) { $Arguments += "-D$Key=$($Variables[$Key])" }
	return $Arguments
}

# The Android NDK's llvm tool of that name, such as llvm-readelf.
function Get-NdkTool([string] $Name)
{
	# The prebuilt folder is named for the host (linux-x86_64, darwin-x86_64): a wildcard path names
	# the folders it matches, not what is in them, so each is looked in.
	foreach ($Bin in @(Resolve-Path -Path (Join-Path $env:ANDROID_NDK_ROOT 'toolchains/llvm/prebuilt/*/bin') -ErrorAction SilentlyContinue))
	{
		$Tool = Join-Path $Bin.Path $Name
		if (Test-Path -LiteralPath $Tool) { return $Tool }
	}
	throw "$Name was not found in the NDK at $env:ANDROID_NDK_ROOT."
}

# Enters a Visual Studio developer environment for x64, unless cl is already on PATH.
function Enter-VisualStudioShell
{
	if (Get-Command cl -ErrorAction SilentlyContinue) { return }
	$VsWhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
	$VsPath = & $VsWhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
	if (-not $VsPath) { throw 'No Visual Studio with the x64 C++ tools was found.' }
	Import-Module (Join-Path $VsPath 'Common7\Tools\Microsoft.VisualStudio.DevShell.dll')
	Enter-VsDevShell -VsInstallPath $VsPath -DevCmdArguments '-arch=x64 -host_arch=x64' -SkipAutomaticLocation
}
