#!/bin/bash
set -euo pipefail

FFMPEG_VERSION="${FFMPEG_VERSION:-8.1.2}"
# The lowest iOS the libraries load on, which must be no higher than the lowest
# that the app embedding them runs on.
MIN_IOS="16.0"

# An iOS app loads a library of its own only from a framework in its bundle, so
# each library ships as a framework of its name.
LIBRARIES=(libavcodec libavformat libavutil libswresample)

echo "Building FFmpeg $FFMPEG_VERSION for iOS (device + simulator)"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORKDIR="$SCRIPT_DIR/build"
DIST="$SCRIPT_DIR/dist"

mkdir -p "$WORKDIR" "$DIST"
cd "$WORKDIR"

# Download the FFmpeg source tarball. Kept as the immutable archive; each target
# extracts its own pristine copy from it (below), so no build state can leak
# between the device and simulator builds.
SRC_TARBALL="$WORKDIR/ffmpeg-$FFMPEG_VERSION.tar.xz"
if [[ ! -f "$SRC_TARBALL" ]]; then
    curl -L "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" -o "$SRC_TARBALL"
fi

# Audio-only FFmpeg with minimal footprint.
# bae is an audio app -- no video codecs, filters, or devices needed.
# iOS builds are libraries only (no CLI binary, no test fixture support), and
# shared ones, so that a person can put their own build of FFmpeg in an app, as
# the LGPL asks.
COMMON_FLAGS=(
    --disable-programs                # no CLI binaries on iOS
    --disable-doc

    --disable-swscale                 # video scaling -- audio only
    --disable-avdevice                # bae links neither of these two
    --disable-avfilter
    --disable-network                 # no streaming support needed
    --disable-everything              # start from zero, enable only what we need
    # Link no library the build host happens to have: configure otherwise
    # probes the SDK and the host for every autodetected library. Only threads,
    # and zlib from iOS itself.
    --disable-autodetect
    --enable-pthreads
    --enable-zlib

    --enable-protocol=file
    --enable-demuxer=mp3,flac,ape,wav,mov,ipod,ogg,aiff,wv,dsf,iff
    --enable-decoder=mp3,mp3float,flac,ape,alac,aac,opus,vorbis,wavpack,dsd_lsbf,dsd_msbf,dsd_lsbf_planar,dsd_msbf_planar,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le,pcm_f64le,pcm_alaw,pcm_mulaw,pcm_u8,pcm_s16be,pcm_s24be,pcm_s32be
    --enable-parser=mpegaudio,flac,aac,opus,vorbis
    --enable-encoder=flac,pcm_s16le,pcm_s24le
    --enable-muxer=flac,wav

    --enable-shared
    --disable-static
    --enable-pic
    --enable-cross-compile
    --arch=arm64
    --target-os=darwin
)

# Writes the framework of one installed library into <prefix>/lib.
make_framework() {
    local prefix="$1" name="$2" platform="$3"
    local framework="$prefix/lib/$name.framework"
    local binary="$framework/$name"

    mkdir -p "$framework"
    # The installed <name>.dylib is a link to the file with the full version.
    cp -L "$prefix/lib/$name.dylib" "$binary"

    # FFmpeg names each library, and its loads of the others, by their paths in
    # the install prefix. In the app each one is in its framework.
    install_name_tool -id "@rpath/$name.framework/$name" "$binary"
    local load sibling
    for load in $(otool -L "$binary" | tail -n +2 | awk '{print $1}' | grep "^$prefix/lib/" || true); do
        sibling="$(basename "$load")"
        sibling="${sibling%%.*}"
        install_name_tool -change "$load" "@rpath/$sibling.framework/$sibling" "$binary"
    done

    cat >"$framework/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$name</string>
    <key>CFBundleIdentifier</key>
    <string>fm.bae.ffmpeg.$name</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$name</string>
    <key>CFBundlePackageType</key>
    <string>FMWK</string>
    <key>CFBundleShortVersionString</key>
    <string>$FFMPEG_VERSION</string>
    <key>CFBundleSupportedPlatforms</key>
    <array>
        <string>$platform</string>
    </array>
    <key>CFBundleVersion</key>
    <string>$FFMPEG_VERSION</string>
    <key>MinimumOSVersion</key>
    <string>$MIN_IOS</string>
</dict>
</plist>
PLIST
    plutil -lint "$framework/Info.plist"
}

build_target() {
    local sdk="$1"
    local label="$2"
    local triple="$3"
    local platform="$4"

    local sysroot
    sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"

    local prefix="$WORKDIR/install-$label"
    rm -rf "$prefix"
    # A pristine source per target, extracted fresh from the immutable tarball.
    # Device and simulator build in the same in-tree layout (FFmpeg's configure
    # has no clean out-of-tree build), and `make distclean` leaves some generated
    # objects behind (e.g. alac_data.o), so a shared or copied-from-built tree
    # would link stale objects into the wrong library, which the linker rejects
    # ("built for 'iOS'"). Extracting per target guarantees no build state leaks
    # between device and simulator.
    local src="$WORKDIR/ffmpeg-$FFMPEG_VERSION-$label"
    rm -rf "$src"
    mkdir -p "$src"
    tar xJf "$SRC_TARBALL" -C "$src" --strip-components=1

    echo ""
    echo "=== Building for $label (sdk=$sdk) ==="
    echo ""

    cd "$src"

    ./configure \
        --prefix="$prefix" \
        "${COMMON_FLAGS[@]}" \
        --cc="xcrun -sdk $sdk clang" \
        --sysroot="$sysroot" \
        --extra-cflags="-O2 -target $triple" \
        --extra-ldflags="-target $triple"

    make -j"$(sysctl -n hw.ncpu)"
    make install

    # The archive gets the headers and the frameworks. Each library's files go
    # into its framework, so the dylibs and links that make installed are
    # removed: verify-dist.sh then sees only what the archive gets. The .pc
    # files stay out, since their -L and -l flags find no file in a framework.
    local name frameworks=()
    for name in "${LIBRARIES[@]}"; do
        make_framework "$prefix" "$name" "$platform"
        frameworks+=("lib/$name.framework")
    done
    rm "$prefix"/lib/*.dylib

    "$SCRIPT_DIR/verify-dist.sh" ios "$prefix"

    local tarball="$DIST/ffmpeg-$label.tar.gz"
    tar czf "$tarball" -C "$prefix" include "${frameworks[@]}"

    echo "Built: $tarball"
    ls -lh "$tarball"
}

# Device: arm64 for iphoneos
build_target iphoneos ios-arm64 "arm64-apple-ios$MIN_IOS" iPhoneOS

# Simulator: arm64, told apart from the device by its target triple
build_target iphonesimulator ios-sim-arm64 "arm64-apple-ios$MIN_IOS-simulator" iPhoneSimulator

echo ""
echo "Done. Artifacts in $DIST/"
ls -lh "$DIST"/ffmpeg-ios*.tar.gz
