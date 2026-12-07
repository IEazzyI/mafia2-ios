#!/bin/sh
# Builds the Apple dependencies of the port into ~/mafia2-re-data/<platform> (macos | ios | iossim):
#   SDL2 (static), DXVK d3d9 native (author's fork + apple/patches/dxvk-apple.patch, static), MoltenVK (release
#   xcframework), glslang (host tool for DXVK's shaders) and the build tools (meson, ninja, cmake in a venv).
# No game files are involved. Usage: apple/build-deps.sh [macos] [ios] [iossim]   (default: macos ios)
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DATA=${MAFIA2RE_DATA:-$HOME/mafia2-re-data}
SRC=$DATA/src
SDL_TAG=${SDL_TAG:-release-2.32.10}
MVK_TAG=${MVK_TAG:-v1.4.2}
DXVK_REPO=${DXVK_REPO:-https://github.com/VinTeRuS/dxvk.git}
DXVK_REV=${DXVK_REV:-2f5eb89}
PLATFORMS=${*:-macos ios}
mkdir -p "$SRC"

# ---- host tools ----
if [ ! -x "$DATA/venv/bin/meson" ]; then
    python3 -m venv "$DATA/venv"
    "$DATA/venv/bin/pip" -q install meson ninja cmake capstone pefile pkgconf
fi
export PATH="$DATA/venv/bin:$DATA/host/bin:$PATH"
if [ ! -x "$DATA/host/bin/glslang" ]; then
    [ -d "$SRC/glslang" ] || git clone -q --depth 1 https://github.com/KhronosGroup/glslang.git "$SRC/glslang"
    cmake -S "$SRC/glslang" -B "$SRC/build-glslang" -G Ninja -DCMAKE_BUILD_TYPE=Release -DENABLE_OPT=OFF \
        -DGLSLANG_TESTS=OFF -DCMAKE_INSTALL_PREFIX="$DATA/host" >/dev/null
    ninja -C "$SRC/build-glslang" install >/dev/null
fi

# ---- sources ----
if [ ! -d "$SRC/SDL2" ]; then
    git clone -q --depth 1 -b "$SDL_TAG" https://github.com/libsdl-org/SDL.git "$SRC/SDL2"
    (cd "$SRC/SDL2" && git apply "$ROOT/apple/patches/sdl2-uikit-scenes.patch")  # iOS 27 scene lifecycle
fi
if [ ! -d "$SRC/MoltenVK/MoltenVK" ]; then
    (cd "$SRC" && curl -sSLO "https://github.com/KhronosGroup/MoltenVK/releases/download/$MVK_TAG/MoltenVK-all.tar" &&
        tar xf MoltenVK-all.tar && rm MoltenVK-all.tar)
fi
if [ ! -d "$SRC/dxvk" ]; then
    git clone -q "$DXVK_REPO" "$SRC/dxvk"
    (cd "$SRC/dxvk" && git checkout -q "$DXVK_REV" && git checkout -q -b apple &&
        git submodule update --init --depth 1 include/native/directx include/vulkan include/spirv subprojects/libdisplay-info &&
        git -c user.name=port -c user.email=port@localhost am -q "$ROOT/apple/patches/dxvk-apple.patch")
fi

cross_file() {  # meson cross file for an iOS SDK
    sdk=$1; min=$2; out=$3; target_prefix=$4
    cc=$(xcrun --sdk "$sdk" -f clang); cxx=$(xcrun --sdk "$sdk" -f clang++); ar=$(xcrun --sdk "$sdk" -f ar)
    sysroot=$(xcrun --sdk "$sdk" --show-sdk-path)
    cat > "$out" <<EOF
[binaries]
c = ['$cc', '-arch', 'arm64', '-isysroot', '$sysroot', '$min']
cpp = ['$cxx', '-arch', 'arm64', '-isysroot', '$sysroot', '$min']
objc = ['$cc', '-arch', 'arm64', '-isysroot', '$sysroot', '$min']
ar = '$ar'
strip = 'strip'
pkg-config = '$DATA/venv/bin/pkg-config'
[built-in options]
pkg_config_path = '$DATA/$target_prefix/lib/pkgconfig'
pkg_config_libdir = '$DATA/$target_prefix/lib/pkgconfig'
[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
[properties]
needs_exe_wrapper = true
EOF
}

for p in $PLATFORMS; do
    PREFIX=$DATA/$p
    case $p in
        macos) SDK=macosx; MIN=-mmacosx-version-min=13.0; CMAKE_SYS="-DCMAKE_OSX_DEPLOYMENT_TARGET=13.0" ;;
        ios) SDK=iphoneos; MIN=-miphoneos-version-min=17.0
             CMAKE_SYS="-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0" ;;
        iossim) SDK=iphonesimulator; MIN=-mios-simulator-version-min=17.0
             CMAKE_SYS="-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphonesimulator -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0" ;;
        *) echo "unknown platform $p"; exit 1 ;;
    esac
    echo "== $p"
    # SDL2, static
    if [ ! -f "$PREFIX/lib/libSDL2.a" ]; then
        cmake -S "$SRC/SDL2" -B "$SRC/build-sdl2-$p" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
            $CMAKE_SYS -DSDL_SHARED=OFF -DSDL_STATIC=ON -DSDL_TEST=OFF -DCMAKE_INSTALL_PREFIX="$PREFIX" >/dev/null
        ninja -C "$SRC/build-sdl2-$p" install >/dev/null
    fi
    # DXVK d3d9, static (SDL2 found through its CMake config)
    if [ ! -f "$PREFIX/dxvk/src/d3d9/libdxvk_d3d9_static.a" ]; then
        bd="$SRC/dxvk/build-$p"
        if [ ! -d "$bd" ]; then
            extra=""
            sdl3_opt=""
            if [ "$p" != macos ]; then
                cross_file "$SDK" "$MIN" "$SRC/cross-$p.txt" "$p"
                extra="--cross-file $SRC/cross-$p.txt"
                if [ -f "$SRC/dxvk/meson_options.txt" ] && grep -qE "option\(['\"]sdl3['\"]" "$SRC/dxvk/meson_options.txt"; then
                    sdl3_opt="-Dsdl3=disabled"
                fi
            fi
            (
                cd "$SRC/dxvk"
                export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"
                export PKG_CONFIG_LIBDIR="$PREFIX/lib/pkgconfig"
                CMAKE_PREFIX_PATH="$PREFIX" meson setup "$bd" $extra --buildtype=release \
                    -Denable_dxgi=false -Denable_d3d8=false -Denable_d3d10=false -Denable_d3d11=false \
                    -Ddefault_library=static -Dcmake_prefix_path="$PREFIX" $sdl3_opt >/dev/null
            )
        fi
        ninja -C "$bd" src/d3d9/libdxvk_d3d9_static.a src/dxso/libdxso.a src/dxvk/libdxvk.a src/spirv/libspirv.a \
            src/vulkan/libvkcommon.a src/wsi/libwsi.a src/util/libutil.a subprojects/libdisplay-info/libdisplay-info.a >/dev/null
        ln -sfn "$bd" "$PREFIX/dxvk"
    fi
    echo "   SDL2: $PREFIX/lib/libSDL2.a"
    echo "   DXVK: $PREFIX/dxvk/src/d3d9/libdxvk_d3d9_static.a"
done
echo "MoltenVK: $SRC/MoltenVK/MoltenVK (static/MoltenVK.xcframework, dylib/macOS/libMoltenVK.dylib)"
