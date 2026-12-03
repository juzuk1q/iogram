#!/bin/bash

set -e

ARCH="$1"

BUILD_DIR="$2"

MESON_OPTIONS="--buildtype=release --default-library=static -Denable_tools=false -Denable_tests=false"
CROSSFILE=""

if [ "$ARCH" = "arm64" ] || [ "$ARCH" = "sim_arm64" ]; then
    if [ "$ARCH" = "arm64" ]; then
        PLATFORM="iPhoneOS"
        SDK="iphoneos"
        TEMPLATE="$BUILD_DIR/dav1d/package/crossfiles/arm64-iPhoneOS.meson"
    else
        PLATFORM="iPhoneSimulator"
        SDK="iphonesimulator"
        TEMPLATE="$BUILD_DIR/arm64-iPhoneSimulator.meson"
    fi
    SDK_PATH="$(xcrun --sdk "$SDK" --show-sdk-path)"
    if [ ! -d "$SDK_PATH" ]; then
        printf 'dav1d: %s SDK directory does not exist: %s\n' "$PLATFORM" "$SDK_PATH" >&2
        exit 1
    fi
    PLATFORM_DEVELOPER="$(dirname "$(dirname "$SDK_PATH")")"
    CROSSFILE="../package/crossfiles/arm64-${PLATFORM}-custom.meson"
    LEGACY_PLATFORM="/Applications/Xcode.app/Contents/Developer/Platforms/${PLATFORM}.platform/Developer"
    sed -e "s|$LEGACY_PLATFORM/SDKs/${PLATFORM}.sdk|$SDK_PATH|g" \
        -e "s|$LEGACY_PLATFORM|$PLATFORM_DEVELOPER|g" \
        "$TEMPLATE" > "$BUILD_DIR/dav1d/${CROSSFILE#../}"
elif [ "$ARCH" = "macos_arm64" ]; then
    TARGET_CROSSFILE="$BUILD_DIR/dav1d/package/crossfiles/arm64-MacOSX-custom.meson"
    custom_xcode_path="$(xcode-select -p)"
    MACOS_SYSROOT="$custom_xcode_path/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
    cat > "$TARGET_CROSSFILE" << MESONEOF
[binaries]
c = ['clang', '-arch', 'arm64', '-isysroot', '$MACOS_SYSROOT']
cpp = ['clang++', '-arch', 'arm64', '-isysroot', '$MACOS_SYSROOT']
objc = ['clang', '-arch', 'arm64', '-isysroot', '$MACOS_SYSROOT']
objcpp = ['clang++', '-arch', 'arm64', '-isysroot', '$MACOS_SYSROOT']
ar = 'ar'
strip = 'strip'

[built-in options]
c_args = ['-mmacosx-version-min=14.0']
cpp_args = ['-mmacosx-version-min=14.0']
c_link_args = ['-mmacosx-version-min=14.0']
cpp_link_args = ['-mmacosx-version-min=14.0']
objc_args = ['-mmacosx-version-min=14.0']
objcpp_args = ['-mmacosx-version-min=14.0']

[properties]
root = '$custom_xcode_path/Platforms/MacOSX.platform/Developer'
needs_exe_wrapper = false

[host_machine]
system = 'darwin'
subsystem = 'macos'
kernel = 'xnu'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
MESONEOF
    CROSSFILE="../package/crossfiles/arm64-MacOSX-custom.meson"
elif [ "$ARCH" = "linux_arm64" ] || [ "$ARCH" = "linux_x86_64" ]; then
    # Native Linux build - no cross file needed
    CROSSFILE=""
else
    echo "Unsupported architecture $ARCH"
    exit 1
fi

pushd "$BUILD_DIR/dav1d"
# Bazel copies the sources into its output tree, where the submodule's Git
# pointer is unusable. Generate the version header from the project version.
patch -p1 < ../use-project-version.patch
rm -rf build
mkdir build
pushd build

MESON_CMD=$(command -v meson.py 2>/dev/null || command -v meson 2>/dev/null || echo meson.py)

if [ -n "$CROSSFILE" ]; then
    $MESON_CMD setup .. --cross-file="$CROSSFILE" $MESON_OPTIONS
else
    $MESON_CMD setup .. $MESON_OPTIONS
fi
ninja

popd
popd

