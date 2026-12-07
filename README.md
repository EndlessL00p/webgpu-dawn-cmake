# webgpu-dawn-cmake

Prebuilt [Dawn](https://dawn.googlesource.com/dawn), Google's implementation of WebGPU, as one
**shared library** with its C API (`webgpu.h`), published as hash-verified release archives for
CMake projects.

| Platform | Backends | Runs on |
| --- | --- | --- |
| `windows-x64` | Direct3D 12 (with DXC), Direct3D 11, Vulkan | Windows 10 and later |
| `linux-x64` | Vulkan, with X11 and Wayland surfaces | glibc 2.28 and later |
| `macos-arm64` | Metal | macOS 14 and later |
| `ios-arm64` | Metal | iPhones and iPads, iOS 17 and later |
| `iossimulator-arm64` | Metal | the iOS simulator on Apple silicon Macs, iOS 17 and later |
| `android-arm64` | Vulkan | Android 10 (API 29) and later, `arm64-v8a` |
| `android-x64` | Vulkan | Android 10 (API 29) and later, `x86_64`: emulators on x64 machines |

## Why does this exist?

Dawn's own [releases](https://github.com/google/dawn/releases) are static libraries. On Windows
they must be linked by a Visual Studio at least as new as the one that built them, Debug builds
need a separate 1.5 GB Debug library, and DXC is left out. Building Dawn yourself needs Python and
a long compile.

A shared library with a C API avoids all of that. One Release build serves every configuration of
a consumer (Debug, Release, sanitizer builds), whichever compiler and C++ runtime the consumer
uses, and the Windows build carries DXC and links the static C runtime, so it runs with any Visual
C++ runtime.

You can use this project in two ways, with the same targets:
- a prebuilt archive;
- the full source build, through FetchContent.

## Archive contents

```
include/                       webgpu/webgpu.h, dawn/... (and Dawn's C++ headers, webgpu_cpp.h)
bin/                           webgpu_dawn.dll, dxcompiler.dll                (Windows)
lib/                           webgpu_dawn.lib | libwebgpu_dawn.so | libwebgpu_dawn.dylib
                               | webgpu_dawn.framework/                       (iOS)
lib/cmake/Dawn/                the CMake package: find_package(Dawn)
LICENSES/                      Dawn's licence, and those of everything built into it and of DXC
VERSIONS                       the exact Dawn release and commit, compiler and platform
```

## Using an archive

```cmake
include(FetchContent)
FetchContent_Declare(dawn-prebuilt
	URL https://github.com/EndlessL00p/webgpu-dawn-cmake/releases/download/v20261204.172925-1/webgpu-dawn-v20261204.172925-1-linux-x64.zip
	URL_HASH SHA256=<from the release's SHA256SUMS>)
FetchContent_MakeAvailable(dawn-prebuilt)
find_package(Dawn CONFIG REQUIRED PATHS "${dawn-prebuilt_SOURCE_DIR}" NO_DEFAULT_PATH)

target_link_libraries(your_app PRIVATE dawn::webgpu_dawn)
dawn_copy_runtime(your_app)   # the library, and on Windows dxcompiler.dll, beside your_app
```

- `dawn::webgpu_dawn` carries the include folder and `WGPU_SHARED_LIBRARY`, so `webgpu.h` imports
  its functions from the library.
- `dawn_copy_runtime(<target>)` copies the files a program needs at run time beside it after each
  build. `DAWN_RUNTIME_FILES` lists them, for your own install rules.
- Verify every download against the `SHA256SUMS` file attached to each release.

### iOS

Apple does not accept a loose `.dylib` in an app, so on iOS the library is `webgpu_dawn.framework`,
a dynamic framework found through `@rpath`. `dawn_copy_runtime(<app>)` embeds it in the app's
`Frameworks` folder and adds the `@executable_path/Frameworks` run path: with the Xcode generator,
Xcode embeds and signs it (`XCODE_EMBED_FRAMEWORKS`); with any other, it is copied, and signing the
app must sign it too. `DAWN_FRAMEWORK` names the folder. Use `ios-arm64` for devices and
`iossimulator-arm64` for the simulator.

### Android

`libwebgpu_dawn.so` links the C++ library statically (`c++_static`), so an app need not ship
`libc++_shared.so` for it, and nothing C++ crosses its C API. Its segments are aligned for 16 KB
pages. Package it in the APK's `lib/<ABI>/` folder (`jniLibs/<ABI>` in Gradle): `arm64-v8a` from
`android-arm64`, and `x86_64` from `android-x64` for an emulator on an x64 machine.
`dawn_copy_runtime()` copies it beside an executable, as on Linux.

When cross-compiling, point `find_package` at the archive with
`Dawn_DIR=<archive>/lib/cmake/Dawn`: the NDK's toolchain looks for packages only in its own sysroot.

## Building from source instead

The same targets, built locally from Dawn's sources:

```cmake
include(FetchContent)
FetchContent_Declare(webgpu-dawn-cmake
	GIT_REPOSITORY https://github.com/EndlessL00p/webgpu-dawn-cmake.git
	GIT_TAG v20261204.172925-1)
FetchContent_MakeAvailable(webgpu-dawn-cmake)
# dawn::webgpu_dawn and dawn_copy_runtime() now exist, as with an archive.
```

You need CMake 3.22 or newer, a C++20 compiler, Python 3, Git and network access: Dawn fetches its
own dependencies when it is configured. The Dawn options this project sets are in
[`cmake/DawnOptions.cmake`](cmake/DawnOptions.cmake).

## Reproducing an archive

```sh
./scripts/build.ps1                                          # build, check and zip into dist/
./scripts/build.ps1 -Platform ios-arm64                      # or another platform (below)
./scripts/smoke.ps1 -Archive dist/webgpu-dawn-dev-<platform>.zip
```

The scripts need PowerShell 7. On Windows, `build.ps1` enters a Visual Studio developer
environment itself; pass `-BuildDir C:/b` to keep Dawn's deeply nested paths under Windows' limit.
`-Platform` defaults to the machine's own; the iOS archives are built on a Mac with Xcode, and the
Android ones on Linux or a Mac with the NDK in `ANDROID_NDK_ROOT` (CI uses r28c, 28.2.13676358).

`build.ps1` checks what it built:
- on Windows, that the library and DXC link the static C runtime;
- on Linux, with `-MaxGlibc 2.28`, the newest glibc the library needs;
- on iOS, that the framework is arm64 only, for the device or the simulator as named, needs no
  newer iOS than 17, and is found through `@rpath/webgpu_dawn.framework/webgpu_dawn`;
- on Android, the library's ABI, that it does not need `libc++_shared.so`, that it is aligned for
  16 KB pages, and that it exports the C API.

`smoke.ps1` unpacks an archive, builds [`tests/smoke`](tests/smoke) against it with no Dawn sources
present, and runs it. The test creates a device on the platform's adapter (WARP or Mesa's software
Vulkan driver on machines without a GPU), compiles a compute pipeline, and on Windows checks that
Dawn compiled it with DXC. For iOS and Android it is built with the archive's preset:
- `iossimulator-arm64` runs as an app in an iOS simulator the script boots;
- `android-x64` and `android-arm64` run on the device or emulator `adb` is connected to;
- `ios-arm64` is built and linked but not run, as it needs a signed app on an iPhone. `-BuildOnly`
  does the same for any platform.

CI runs exactly these scripts. Release archives are only built by CI from a tag:
- Windows on Windows Server 2025;
- Linux in the manylinux 2.28 container that Dawn's own releases use;
- macOS and iOS on macOS 15, in one job that builds the three in turn, since GitHub runs few
  macOS jobs at a time;
- Android on Ubuntu 24.04 with the NDK.

Each is smoke-tested on a clean machine before the release is published. The iOS simulator archive
runs in the simulator, and the Android x64 one in an x86_64 emulator with SwiftShader's Vulkan;
the device archives, iOS and Android arm64, are built against, since CI has no device for them.

## Versioning

Tags are `<Dawn release>-<packaging revision>`: `v20261204.172925-1` builds Dawn's release
[`v20261204.172925`](https://github.com/google/dawn/releases/tag/v20261204.172925). A `-2` would
change only the packaging. The browser side of WebGPU, Dawn's emdawnwebgpu port, is published by
Google with each Dawn release (`emdawnwebgpu_pkg-<release>.zip`), so a project can pin both to the
same Dawn release.

## Licence

The build scripts and CMake files in this repository: [MIT](LICENSE). The archives contain Dawn
(BSD 3-Clause) and the libraries built into it, and on Windows DXC; every archive includes their
licences under `LICENSES/`.
