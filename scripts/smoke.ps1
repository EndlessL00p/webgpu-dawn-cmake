#!/usr/bin/env pwsh
#Requires -Version 7.0

<#
.SYNOPSIS
	Tests a release archive the way a consumer uses it.

.DESCRIPTION
	Unpacks the archive into a temporary folder, builds tests/smoke against it with find_package(Dawn),
	with no Dawn sources present, and runs it. The smoke test creates a device on the platform's
	adapter and compiles a compute pipeline; on Windows it also checks that DXC was used. No release
	is published without this passing.

	Where it runs:
	- windows-x64, linux-x64, macos-arm64: on this machine.
	- iossimulator-arm64: as an app, in an iOS simulator booted for the test (a Mac with Xcode).
	- android-arm64, android-x64: copied to the device or emulator adb is connected to and run there,
	  beside the library (the NDK in ANDROID_NDK_ROOT, adb on PATH).
	- ios-arm64: built and linked, with the framework embedded, but not run: that needs a signed app
	  on an iPhone. -BuildOnly does the same for any platform.

.PARAMETER Archive
	The .zip to test. Its name gives the platform: webgpu-dawn-<version>-<platform>.zip.

.PARAMETER BuildOnly
	Builds the smoke test against the archive without running it.

.EXAMPLE
	./scripts/smoke.ps1 -Archive dist/webgpu-dawn-dev-linux-x64.zip

.EXAMPLE
	./scripts/smoke.ps1 -Archive dist/webgpu-dawn-dev-android-arm64.zip -BuildOnly
#>
param(
	[Parameter(Mandatory)] [string] $Archive,
	[switch] $BuildOnly
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
Set-Location (Join-Path $PSScriptRoot '..')

$Platform = $Platforms | Where-Object { [IO.Path]::GetFileName($Archive) -like "*-$_.zip" } | Select-Object -First 1
if (-not $Platform) { throw "The archive's name does not end in one of: $($Platforms -join ', ')." }
Assert-CanBuild $Platform
if ($Platform -eq 'ios-arm64') { $BuildOnly = $true }

# Runs the smoke test and returns its output, by platform.
function Invoke-Smoke([string] $Build)
{
	if (Test-IosPlatform $Platform)
	{
		$App = Join-Path $Build 'smoke.app'
		# Simulator apps need a signature, ad hoc will do; the framework is signed first, as Xcode does.
		Invoke-Checked codesign --force --sign - --timestamp=none (Join-Path $App 'Frameworks/webgpu_dawn.framework')
		Invoke-Checked codesign --force --sign - --timestamp=none $App
		$Devices = (xcrun simctl list devices available --json | ConvertFrom-Json).devices
		# Runtimes are named like com.apple.CoreSimulator.SimRuntime.iOS-18-2: the newest first.
		$Device = $Devices.PSObject.Properties | Where-Object { $_.Name -match 'SimRuntime\.iOS-' } |
			Sort-Object { [version]((($_.Name -replace '.*iOS-', '') -replace '-', '.') + '.0') } -Descending |
			ForEach-Object { $_.Value } | Where-Object { $_.name -like 'iPhone*' } | Select-Object -First 1
		if (-not $Device) { throw 'No iPhone simulator is available: install an iOS simulator runtime with Xcode.' }
		Write-Host "simulator: $($Device.name) ($($Device.udid))"
		$Booted = $Device.state -eq 'Booted'
		if (-not $Booted) { Invoke-Checked xcrun simctl boot $Device.udid }
		try
		{
			Invoke-Checked xcrun simctl bootstatus $Device.udid -b
			Invoke-Checked xcrun simctl install $Device.udid $App
			# What the app prints is written to a file in its own container, which the simulator keeps
			# on the Mac at the same path, and read there. simctl's --console and --stdout both pass on
			# the app's output to the Mac, and on GitHub's runners both often passed on nothing while
			# the simulator's log showed the app running to the end.
			#
			# The app is launched up to three times; each attempt that gives no result records what
			# the simulator logged about the app, and where it was if it is still running.
			$Bundle = 'com.github.endlessl00p.webgpu-dawn.smoke'
			$Container = "$(xcrun simctl get_app_container $Device.udid $Bundle data)".Trim()
			if (-not $Container -or -not (Test-Path $Container)) { throw "The app's data container was not found: '$Container'." }
			$Output = @()
			for ($Attempt = 1; $Attempt -le 3; ++$Attempt)
			{
				$Log = Join-Path $Container "tmp/smoke-output-$Attempt.txt"
				New-Item -ItemType Directory -Force (Split-Path $Log) | Out-Null
				Remove-Item $Log -ErrorAction SilentlyContinue
				$Started = Get-Date
				# simctl passes SIMCTL_CHILD_<name> to the app as <name>.
				$env:SIMCTL_CHILD_SMOKE_OUTPUT = $Log
				$Launched = "$(xcrun simctl launch --terminate-running-process $Device.udid $Bundle 2>&1)"
				Remove-Item Env:SIMCTL_CHILD_SMOKE_OUTPUT
				$Output += "attempt $Attempt, simctl launch: $Launched"
				if ($LASTEXITCODE -ne 0) { Start-Sleep -Seconds 10; continue }
				# It prints <bundle id>: <process id>; a simulator's processes are the Mac's own.
				$ProcessId = if ($Launched -match ':\s*(\d+)\s*$') { $Matches[1] } else { $null }
				$Deadline = $Started.AddSeconds(150)
				while ((Get-Date) -lt $Deadline)
				{
					if ((Test-Path $Log) -and (Select-String -Path $Log -Pattern '^SMOKE_(PASS|FAIL)' -Quiet)) { break }
					# Gone without a result: no use waiting longer.
					if ($ProcessId -and ((Get-Date) - $Started).TotalSeconds -gt 10 -and -not (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)) { break }
					Start-Sleep -Seconds 2
				}
				Start-Sleep -Seconds 1
				$Printed = if (Test-Path $Log) { @(Get-Content $Log) } else { @() }
				$Output += $Printed
				if ($Printed -match '^SMOKE_(PASS|FAIL)') { return $Output }

				$Running = $ProcessId -and (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)
				$Output += "attempt ${Attempt}: no result; the app is $(if ($Running) { 'still running' } else { 'no longer running' }); its output file $(if (Test-Path $Log) { 'exists' } else { 'does not exist' })"
				if ($Running)
				{
					$Sample = Join-Path $Build "smoke-sample-$Attempt.txt"
					sample $ProcessId 2 -file $Sample 2>&1 | Out-Null
					if (Test-Path $Sample) { $Output += "where process $ProcessId is:"; $Output += @(Get-Content $Sample -TotalCount 80) }
				}
				$Since = $Started.AddSeconds(-5).ToString('yyyy-MM-dd HH:mm:ss')
				$Output += 'what the simulator logged about the app:'
				$Output += @(xcrun simctl spawn $Device.udid log show --style compact --start $Since `
					--predicate 'process == "smoke"' 2>&1 | Select-Object -Last 40 | ForEach-Object { "  $_" })
				Get-ChildItem (Join-Path $HOME 'Library/Logs/DiagnosticReports') -ErrorAction SilentlyContinue |
					Where-Object { $_.LastWriteTime -gt $Started -and $_.Name -like '*smoke*' } | Select-Object -First 1 |
					ForEach-Object { $Output += "crash report $($_.Name):"; $Output += @(Get-Content $_.FullName -TotalCount 60) }
				xcrun simctl terminate $Device.udid $Bundle 2>&1 | Out-Null
			}
			$Output += 'SMOKE_FAIL: the app gave no result in three attempts'
			return $Output
		}
		finally
		{
			if (-not $Booted) { xcrun simctl shutdown $Device.udid 2>&1 | Out-Null }
		}
	}
	if (Test-AndroidPlatform $Platform)
	{
		$Abi = if ($Platform -eq 'android-arm64') { 'arm64-v8a' } else { 'x86_64' }
		$DeviceAbis = "$(adb shell getprop ro.product.cpu.abilist)".Trim()
		if ($LASTEXITCODE -ne 0) { throw 'No Android device or emulator: adb could not reach one.' }
		if (($DeviceAbis -split ',') -notcontains $Abi) { throw "The device runs $DeviceAbis, not $Abi." }
		$Remote = '/data/local/tmp/webgpu-dawn-smoke'
		Invoke-Checked adb shell "rm -rf $Remote && mkdir -p $Remote"
		Invoke-Checked adb push (Join-Path $Build 'smoke') "$Remote/smoke"
		Invoke-Checked adb push (Join-Path $Build 'libwebgpu_dawn.so') "$Remote/libwebgpu_dawn.so"
		# adb shell does not pass on the exit code of older devices: the test prints it.
		$Output = @(adb shell "cd $Remote && chmod 755 smoke && LD_LIBRARY_PATH=. ./smoke; echo SMOKE_EXIT=`$?" 2>&1 | ForEach-Object { "$_" })
		adb shell "rm -rf $Remote" 2>&1 | Out-Null
		if (-not ($Output -match '^SMOKE_EXIT=0\s*$')) { $Output += 'SMOKE_FAIL: the test did not exit with 0' }
		return $Output
	}
	$Executable = @("$Build/smoke", "$Build/smoke.exe", "$Build/Release/smoke.exe") |
		Where-Object { Test-Path $_ } | Select-Object -First 1
	if (-not $Executable) { throw 'The smoke test was not built.' }
	$Output = @(& $Executable 2>&1 | ForEach-Object { "$_" })
	if ($LASTEXITCODE -ne 0) { $Output += "SMOKE_FAIL: exit code $LASTEXITCODE" }
	return $Output
}

$Work = Join-Path ([IO.Path]::GetTempPath()) ('webgpu-dawn-smoke-' + [IO.Path]::GetRandomFileName())
try
{
	$Root = Join-Path $Work 'archive'
	Expand-Archive -Path $Archive -DestinationPath $Root
	Get-Content (Join-Path $Root 'VERSIONS') | Write-Host

	# Built as the archive was, from the platform's preset; Dawn_DIR, since a cross-compiling toolchain
	# looks for packages only under its own sysroot.
	$Build = Join-Path $Work 'build'
	$Arguments = @(Get-PresetArguments $Platform) + @("-DDawn_DIR=$Root/lib/cmake/Dawn")
	Invoke-Checked cmake -S tests/smoke -B $Build @Arguments
	Invoke-Checked cmake --build $Build --config Release
	if ($BuildOnly)
	{
		Write-Host "BUILT: $Archive (not run on $Platform)"
		exit 0
	}

	$Output = Invoke-Smoke $Build
	$Output | Write-Host
	if (($Output -match 'SMOKE_FAIL') -or -not ($Output -match 'SMOKE_PASS'))
	{
		Write-Host "FAIL: $Archive"
		exit 1
	}
	Write-Host "PASS: $Archive"
}
finally
{
	Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}
