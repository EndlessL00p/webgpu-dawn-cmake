# Built standalone against an unpacked release archive, the way a consumer uses it:
#   cmake -B build -S tests/smoke -DDawn_DIR=<unpacked archive>/lib/cmake/Dawn
# For iOS and Android, with the archive's platform preset's settings (scripts/smoke.ps1 passes them).
cmake_minimum_required(VERSION 3.21)
project(webgpu_dawn_smoke C)

find_package(Dawn CONFIG REQUIRED)

if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
	# An app, to install and run in the simulator, with the framework embedded in it.
	add_executable(smoke MACOSX_BUNDLE Smoke.c)
	set_target_properties(smoke PROPERTIES
		MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/Info.plist.in"
		MACOSX_BUNDLE_GUI_IDENTIFIER "com.github.endlessl00p.webgpu-dawn.smoke"
	)
	if(CMAKE_OSX_SYSROOT MATCHES "[Ss]imulator")
		set(SMOKE_BUNDLE_PLATFORM iPhoneSimulator)
	else()
		set(SMOKE_BUNDLE_PLATFORM iPhoneOS)
	endif()
else()
	# Android included: a plain executable, run with adb beside the library.
	add_executable(smoke Smoke.c)
endif()
target_link_libraries(smoke PRIVATE dawn::webgpu_dawn)
# The library, and on Windows DXC, beside the executable; on iOS, the framework in the app.
dawn_copy_runtime(smoke)
