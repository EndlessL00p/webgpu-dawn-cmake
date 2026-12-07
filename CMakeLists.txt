# webgpu-dawn-cmake: Dawn (Google's WebGPU implementation) as one shared library with its C API.
#
# Two ways in, with the same targets:
#   - a release archive: find_package(Dawn CONFIG) on the unpacked archive (see README.md);
#   - from source: add this project with FetchContent or add_subdirectory, which builds Dawn here.
# Either way, link dawn::webgpu_dawn and call dawn_copy_runtime(<executable>).
#
# scripts/build.ps1 builds this project standalone and packages the install tree as an archive.

# 3.22: Dawn's own minimum.
cmake_minimum_required(VERSION 3.22)

# The Dawn release this project builds: a tag of https://github.com/google/dawn/releases.
# Archive tags are <DAWN_TAG>-<packaging revision>, such as v20261027.184652-1.
set(DAWN_TAG "v20261027.184652" CACHE STRING "Dawn release tag to build")

project(webgpu-dawn-cmake LANGUAGES C CXX)

get_property(_WebGpuDawnMultiConfig GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(NOT _WebGpuDawnMultiConfig AND NOT CMAKE_BUILD_TYPE)
	set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

include(cmake/DawnOptions.cmake)

if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
	# The platform the framework's Info.plist names, set before Dawn's directories are added so they
	# see it: the plist is written in the directory that defines the library.
	if(CMAKE_OSX_SYSROOT MATCHES "[Ss]imulator")
		set(WEBGPU_DAWN_BUNDLE_PLATFORM iPhoneSimulator)
	else()
		set(WEBGPU_DAWN_BUNDLE_PLATFORM iPhoneOS)
	endif()
endif()

include(FetchContent)
FetchContent_Declare(dawn
	GIT_REPOSITORY https://github.com/google/dawn.git
	GIT_TAG ${DAWN_TAG}
	GIT_SHALLOW TRUE
	GIT_PROGRESS TRUE
	# Dawn fetches its own dependencies at configure time (DAWN_FETCH_DEPENDENCIES); no submodules.
	GIT_SUBMODULES ""
)
FetchContent_MakeAvailable(dawn)

#--------------------------------------------------------------------------------------------------
# Exported interface. The same in source mode (here) and archive mode (cmake/DawnConfig.cmake),
# so a consumer writes one path:
#
#   dawn::webgpu_dawn     - the library, with webgpu.h, Dawn's headers and WGPU_SHARED_LIBRARY
#   dawn_copy_runtime(T)  - copies the library, and on Windows dxcompiler.dll, beside target T; on
#                           iOS, embeds webgpu_dawn.framework in app T (cmake/DawnRuntime.cmake)
#--------------------------------------------------------------------------------------------------

# Dawn defines dawn::webgpu_dawn itself, as an alias of webgpu_dawn.

if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
	# On iOS a shared library ships as a framework embedded in the app: Apple does not accept a loose
	# .dylib. Dawn's install rule, which names no FRAMEWORK destination, then installs the whole
	# webgpu_dawn.framework folder in lib/, and the exported target points into it.
	string(REGEX REPLACE "^v" "" _WebGpuDawnBundleVersion "${DAWN_TAG}")
	set_target_properties(webgpu_dawn PROPERTIES
		FRAMEWORK TRUE
		MACOSX_FRAMEWORK_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/cmake/FrameworkInfo.plist.in"
		MACOSX_FRAMEWORK_IDENTIFIER "com.github.endlessl00p.webgpu-dawn"
		MACOSX_FRAMEWORK_BUNDLE_VERSION "${_WebGpuDawnBundleVersion}"
		MACOSX_FRAMEWORK_SHORT_VERSION_STRING "${_WebGpuDawnBundleVersion}"
		# The app finds it through its @executable_path/Frameworks run path.
		INSTALL_NAME_DIR "@rpath"
	)
	set(DAWN_FRAMEWORK "$<TARGET_BUNDLE_DIR:webgpu_dawn>")
endif()

set(DAWN_RUNTIME_FILES "$<TARGET_FILE:webgpu_dawn>")
if(DAWN_USE_BUILT_DXC)
	list(APPEND DAWN_RUNTIME_FILES "$<TARGET_FILE:dxcompiler>")
endif()
set(DAWN_RUNTIME_FILES "${DAWN_RUNTIME_FILES}" CACHE INTERNAL "Files to ship beside an executable using Dawn")
set(DAWN_FRAMEWORK "${DAWN_FRAMEWORK}" CACHE INTERNAL "On iOS, the webgpu_dawn.framework folder to embed in an app")

include(cmake/DawnRuntime.cmake)

# Packaging, for standalone builds only: `cmake --install` assembles the archive's layout.
if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
	include(cmake/Package.cmake)
endif()
