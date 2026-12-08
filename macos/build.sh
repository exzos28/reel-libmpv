#!/usr/bin/env bash
# libmpv for macOS (arm64 and x86_64, macOS 14+), built from source: mpv, FFmpeg and libplacebo.
# libass with its font libraries, uchardet, lcms2, libdovi and dav1d come prebuilt from MPVKit's
# LGPL build (https://github.com/mpvkit/MPVKit, product "MPVKit", not "MPVKit-GPL"), its static
# macOS slices. Everything is linked into one dynamic libmpv.2.dylib that exports only libmpv's API
# (mpv_*), so an app keeps libmpv (LGPL) replaceable.
#
# mpv: -Dgpl=false, drawing through the render API's "opengl" (reel's player), audio through
# CoreAudio and AVFoundation; no Vulkan, Lua, JavaScript or command line player. Its Cocoa part,
# which VideoToolbox's OpenGL interop needs, is partly Swift (the Swift runtime is macOS's own).
# FFmpeg: without --enable-gpl, --enable-version3 (LGPL-3.0), VideoToolbox, AudioToolbox, dav1d,
# libxml2 (DASH), Secure Transport (TLS).
# MPVKit's own libmpv and FFmpeg are not used: MPVKit 1.1.0 is mpv 0.41, whose CoreAudio output
# leaves its device listener behind when it fails to start (fixed in mpv 0.42), its libplacebo is
# older than mpv 0.42 needs, and its FFmpeg is linked against that libplacebo.
#
#   macos/build.sh build    # downloads MPVKit's XCFrameworks and the sources once, builds
#                           # $CACHE/libmpv.2.dylib
#
# Needs Xcode's command line tools, git, python3 and pkg-config; meson, ninja and nasm (FFmpeg's
# x86_64 assembly) are installed into the work directory.
set -euo pipefail

TAG="1.1.0-n9.0.2"
# The same mpv as the Android build: master after v0.42.0, which builds the Swift view without
# Vulkan (v0.42.0 itself does not).
MPV_COMMIT="3d73d07e6cecde18ac026f0d92ac666856c57172"   # v0.42.0-93-g3d73d07e6c
FFMPEG="n9.0.2"
FFMPEG_COMMIT="946fcce07b6dcd0331c8cc609192aeff5e1924f8"
PLACEBO="v7.387.0"
PLACEBO_COMMIT="275f7dea27924cdd34ab2e6c20e448b6bc4fab65"
MESON="1.9.1"
NINJA="1.13.0"
NASM="2.16.03"
NASM_SHA="1412a1c760bbd05db026b6c0d1657affd6631cd0a63cddb6f73cc6d4aa616148"
MIN_MACOS="14.0"
CACHE="${REEL_LIBMPV_CACHE:-$HOME/Library/Caches/reel/libmpv-$TAG}"
OUT="$CACHE/libmpv.2.dylib"
# The sources, tools and builds: outside the home directory, as the library keeps some of their
# paths (mpv's configure options name the cross file; asserts name source files). The build fails
# if the library carries the home directory or the user's name.
W="${REEL_LIBMPV_WORK:-/tmp/reel-libmpv-macos}"

# MPVKit's libraries that are linked in.
USE=(Libass Libfreetype Libfribidi Libharfbuzz Libunibreak Libuchardet lcms2 Libdovi Libdav1d)
FRAMEWORKS=(AVFoundation AudioToolbox CoreAudio CoreFoundation CoreGraphics CoreMedia CoreText
  CoreVideo VideoToolbox Metal IOSurface OpenGL QuartzCore IOKit Cocoa Security)
SYSLIBS=(-lbz2 -liconv -lxml2 -lz -lc++)
JOBS="$(sysctl -n hw.ncpu)"

# Downloads the MPVKit XCFrameworks in USE (checksums from its Package.swift) into $CACHE/xc.
mpvkit() {
  mkdir -p "$CACHE/zips" "$CACHE/xc"
  [ -f "$CACHE/Package.swift" ] ||
    curl -fsSL "https://raw.githubusercontent.com/mpvkit/MPVKit/$TAG/Package.swift" -o "$CACHE/Package.swift"
  python3 -I - "$CACHE/Package.swift" > "$CACHE/targets.tsv" <<'EOF'
import re, sys
text = open(sys.argv[1]).read()
for name, url, checksum in re.findall(r'\.binaryTarget\(\s*name:\s*"([^"]+)",\s*url:\s*"([^"]+)",\s*checksum:\s*"([^"]+)"', text):
    print(f"{name}\t{url}\t{checksum}")
EOF
  local name url checksum
  for name in "${USE[@]}"; do
    read -r url checksum < <(awk -F'\t' -v n="$name" '$1 == n { print $2, $3 }' "$CACHE/targets.tsv")
    [ -n "$url" ] || { echo "MPVKit $TAG has no $name" >&2; exit 1; }
    local zip="$CACHE/zips/$name.zip"
    [ -f "$zip" ] || curl -fsSL "$url" -o "$zip"
    echo "$checksum  $zip" | shasum -a 256 -c - >/dev/null
    [ -d "$CACHE/xc/$name" ] || unzip -q "$zip" -d "$CACHE/xc/$name"
  done
}

# The static library of an MPVKit framework's macOS slice: a .a, or a framework whose binary is a
# static archive at <Name>.framework/Versions/A/<Name>.
archive() {
  local lib
  lib="$(find "$CACHE/xc/$1" -path '*macos-*' -type f \( -name '*.a' -o -path '*.framework/Versions/A/*' \) \
    ! -path '*/Headers/*' ! -path '*/Modules/*' ! -path '*/Resources/*' ! -name '*.plist' | head -1)"
  [ -n "$lib" ] || { echo "no macOS library in $1" >&2; exit 1; }
  echo "$lib"
}

# The headers of an MPVKit framework's macOS slice.
headers() {
  local dir; dir="$(find "$CACHE/xc/$1" -path '*macos-*' -type d -name Headers | head -1)"
  [ -n "$dir" ] || { echo "no macOS headers in $1" >&2; exit 1; }
  echo "$dir"
}

# A git checkout of <url> at tag <tag> (or, with no tag, at <commit>), checked to be <commit>.
checkout() {
  local url="$1" tag="$2" commit="$3" dir="$4"
  if [ ! -d "$dir/.git" ]; then
    git init -q "$dir"
    git -C "$dir" fetch -q --depth 1 "$url" "$([ -n "$tag" ] && echo "refs/tags/$tag" || echo "$commit")"
    git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
    git -C "$dir" submodule -q update --init --recursive --depth 1
  fi
  [ "$(git -C "$dir" rev-parse HEAD)" = "$commit" ] || { echo "$dir is not $commit" >&2; exit 1; }
}

# meson and ninja in a venv; nasm built from its release.
tools() {
  [ -x "$W/tools/bin/meson" ] || {
    python3 -m venv "$W/tools"
    "$W/tools/bin/pip" install -q --disable-pip-version-check "meson==$MESON" "ninja==$NINJA"
  }
  [ -x "$W/tools/bin/nasm" ] || {
    local src="$W/src/nasm-$NASM"
    curl -fsSL "https://www.nasm.us/pub/nasm/releasebuilds/$NASM/nasm-$NASM.tar.xz" -o "$W/src/nasm.tar.xz"
    echo "$NASM_SHA  $W/src/nasm.tar.xz" | shasum -a 256 -c - >/dev/null
    rm -rf "$src" && tar -xJf "$W/src/nasm.tar.xz" -C "$W/src"
    (cd "$src" && ./configure -q --prefix="$W/tools" && make -s -j"$JOBS" nasm && cp nasm "$W/tools/bin/")
  }
}

# MPVKit's libraries as a prefix that pkg-config finds: include/ in the usual layout and a .pc for
# each one FFmpeg, libplacebo or mpv asks for.
deps() {
  local d="$W/deps" sys="" f
  rm -rf "$d" && mkdir -p "$d/include" "$d/pkgconfig"
  for f in "${FRAMEWORKS[@]}"; do sys+=" -framework $f"; done
  sys+=" ${SYSLIBS[*]}"
  pc() { # <name> <version> <cflags> <MPVKit libraries...>
    local name="$1" version="$2" cflags="$3" libs="" lib
    shift 3
    for lib in "$@"; do libs+=" $(archive "$lib")"; done
    printf 'includedir=%s\n\nName: %s\nDescription: %s\nVersion: %s\nCflags: %s\nLibs:%s%s\n' \
      "$d/include" "$name" "$name" "$version" "$cflags" "$libs" "$sys" > "$d/pkgconfig/$name.pc"
  }
  ln -s "$(headers Libass)/ass" "$d/include/ass"
  pc libass 0.17.5 "-I$d/include" Libass Libfreetype Libfribidi Libharfbuzz Libunibreak
  ln -s "$(headers Libuchardet)/uchardet" "$d/include/uchardet"
  pc uchardet 0.0.8 "-I$d/include/uchardet" Libuchardet
  local h; h="$(headers lcms2)"
  ln -s "$h/lcms2.h" "$h/lcms2_plugin.h" "$d/include/"
  pc lcms2 2.17.0 "-I$d/include" lcms2
  ln -s "$(headers Libdovi)" "$d/include/libdovi"
  pc dovi 3.3.2 "-I$d/include" Libdovi
  ln -s "$(headers Libdav1d)/dav1d" "$d/include/dav1d"
  pc dav1d 1.5.2 "-I$d/include" Libdav1d
  # The SDK's libxml2 (its headers are found as <libxml2/libxml/...>).
  local xml; xml="$(sed -n 's/^#define LIBXML_DOTTED_VERSION "\(.*\)"/\1/p' \
    "$(xcrun --sdk macosx --show-sdk-path)/usr/include/libxml2/libxml/xmlversion.h")"
  printf 'Name: libxml-2.0\nDescription: libxml2 of the macOS SDK\nVersion: %s\nCflags:\nLibs: -lxml2\n' \
    "$xml" > "$d/pkgconfig/libxml-2.0.pc"
}

# A meson cross file for <arch> (x86_64 is built on Apple silicon too: its configure checks run
# under Rosetta).
cross() {
  local arch="$1" family="$1" file="$W/build/$1/cross.ini"
  [ "$arch" = arm64 ] && family=aarch64
  mkdir -p "$(dirname "$file")"
  cat > "$file" <<EOF
[binaries]
c = ['clang', '-arch', '$arch', '-mmacosx-version-min=$MIN_MACOS']
cpp = ['clang++', '-arch', '$arch', '-mmacosx-version-min=$MIN_MACOS']
objc = ['clang', '-arch', '$arch', '-mmacosx-version-min=$MIN_MACOS']
ar = 'ar'
strip = 'strip'
pkg-config = 'pkg-config'

[properties]
needs_exe_wrapper = false

[host_machine]
system = 'darwin'
subsystem = 'macos'
kernel = 'xnu'
cpu_family = '$family'
cpu = '$arch'
endian = 'little'
EOF
  echo "$file"
}

ffmpeg() {
  local arch="$1" b="$W/build/$1" ffarch="$1" flags="-arch $1 -mmacosx-version-min=$MIN_MACOS"
  [ "$arch" = arm64 ] && ffarch=aarch64
  rm -rf "$b/ffmpeg" && mkdir -p "$b/ffmpeg"
  (cd "$b/ffmpeg" && "$W/src/ffmpeg/configure" --prefix="$b/prefix" \
    --enable-cross-compile --target-os=darwin --arch="$ffarch" --cc=clang --cxx=clang++ \
    --extra-cflags="$flags" --extra-ldflags="$flags" --x86asmexe="$W/tools/bin/nasm" \
    --pkg-config=pkg-config --pkg-config-flags=--static \
    --enable-static --disable-shared --enable-pic --enable-version3 \
    --disable-programs --disable-doc --disable-debug --disable-indevs --disable-outdevs \
    --disable-autodetect --enable-pthreads --enable-videotoolbox --enable-audiotoolbox \
    --enable-securetransport --enable-zlib --enable-bzlib --enable-iconv \
    --enable-libdav1d --enable-libxml2 > configure.log)
  if grep -q -- '--enable-gpl' "$b/ffmpeg/ffbuild/config.mak"; then echo "FFmpeg is GPL" >&2; exit 1; fi
  make -C "$b/ffmpeg" -s -j"$JOBS" install
}

placebo() {
  local arch="$1" b="$W/build/$1"
  rm -rf "$b/placebo"
  meson setup "$b/placebo" "$W/src/libplacebo" --cross-file "$(cross "$arch")" --prefix "$b/prefix" \
    --libdir lib -Dbuildtype=release -Ddefault_library=static \
    -Dopengl=enabled -Dvulkan=disabled -Dd3d11=disabled -Dglslang=disabled -Dshaderc=disabled \
    -Dlcms=enabled -Ddovi=enabled -Dlibdovi=enabled \
    -Ddemos=false -Dtests=false -Dbench=false -Dfuzz=false -Dunwind=disabled -Dxxhash=disabled
  ninja -C "$b/placebo" install
}

mpv() {
  local arch="$1" b="$W/build/$1" sdk; sdk="$(xcrun --sdk macosx --show-sdk-path)"
  rm -rf "$b/mpv"
  meson setup "$b/mpv" "$W/src/mpv" --cross-file "$(cross "$arch")" \
    -Dbuildtype=release -Ddefault_library=static \
    -Dlibmpv=true -Dcplayer=false -Dgpl=false -Dtests=false \
    -Dcocoa=enabled -Dswift-build=enabled -Dswift-flags="-sdk $sdk -target $arch-apple-macos$MIN_MACOS" \
    -Dgl=enabled -Dplain-gl=enabled -Dgl-cocoa=enabled -Dvideotoolbox-gl=enabled \
    -Dvulkan=disabled -Dvideotoolbox-pl=disabled \
    -Dcoreaudio=enabled -Davfoundation=enabled -Daudiounit=disabled \
    -Diconv=enabled -Duchardet=enabled -Dzlib=enabled -Dlcms2=enabled -Dlibavdevice=enabled \
    -Dlua=disabled -Djavascript=disabled -Dlibbluray=disabled -Dlibarchive=disabled \
    -Dlibcurl=disabled -Dcdda=disabled -Ddvdnav=disabled -Drubberband=disabled -Dzimg=disabled \
    -Djpeg=disabled -Dvapoursynth=disabled -Dsdl2-audio=disabled -Dsdl2-video=disabled \
    -Dsdl2-gamepad=disabled -Dopenal=disabled -Djack=disabled -Dshaderc=disabled \
    -Dspirv-cross=disabled -Dmanpage-build=disabled -Dhtml-build=disabled -Dpdf-build=disabled
  ninja -C "$b/mpv"
}

# Links mpv's objects, not its libmpv.a: its Swift part is itself a static archive
# (osdep/mac/swift.o), which ar cannot put into another one.
link() {
  local arch="$1" b="$W/build/$1" sdk; sdk="$(xcrun --sdk macosx --show-sdk-path)"
  local libs=() f
  for f in placebo avfilter avformat avcodec avdevice swresample swscale avutil; do
    libs+=("$b/prefix/lib/lib$f.a")
  done
  for f in "${USE[@]}"; do libs+=("$(archive "$f")"); done
  for f in "${FRAMEWORKS[@]}"; do libs+=(-framework "$f"); done
  xcrun clang -dynamiclib -arch "$arch" -mmacosx-version-min="$MIN_MACOS" \
    -install_name @rpath/libmpv.2.dylib -o "$b/libmpv.2.dylib" \
    "$b"/mpv/libmpv.a.p/*.o -Wl,-force_load,"$b/mpv/osdep/mac/swift.o" "${libs[@]}" "${SYSLIBS[@]}" \
    -L"$sdk/usr/lib/swift" -L"$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx" \
    -Wl,-exported_symbol,'_mpv_*' -Wl,-dead_strip
}

build() {
  mkdir -p "$W/src"
  mpvkit
  tools
  export PATH="$W/tools/bin:$PATH"
  checkout https://github.com/mpv-player/mpv.git "" "$MPV_COMMIT" "$W/src/mpv"
  checkout https://github.com/FFmpeg/FFmpeg.git "$FFMPEG" "$FFMPEG_COMMIT" "$W/src/ffmpeg"
  checkout https://code.videolan.org/videolan/libplacebo.git "$PLACEBO" "$PLACEBO_COMMIT" "$W/src/libplacebo"
  deps
  local arch
  for arch in arm64 x86_64; do
    # Only the .pc files made here: nothing from Homebrew or the system gets in.
    export PKG_CONFIG_LIBDIR="$W/deps/pkgconfig:$W/build/$arch/prefix/lib/pkgconfig"
    unset PKG_CONFIG_PATH
    rm -rf "$W/build/$arch/prefix"
    ffmpeg "$arch"
    placebo "$arch"
    mpv "$arch"
    link "$arch"
  done
  lipo -create "$W/build/arm64/libmpv.2.dylib" "$W/build/x86_64/libmpv.2.dylib" -output "$OUT"
  if strings -a "$OUT" | grep -q -F -e "$HOME" -e "$(id -un)"; then
    echo "$OUT carries the home directory or the user's name (strings -a | grep)" >&2
    rm -f "$OUT"
    exit 1
  fi
  codesign --force --sign - "$OUT"
  echo "$OUT ($(du -h "$OUT" | cut -f1))"
}

case "${1:-}" in
  build) build ;;
  *) echo "usage: $0 build" >&2; exit 2 ;;
esac
