#!/bin/bash
# Khua — reproducible static iOS dependencies (dav1d, speex, ffmpeg, libsmb2)
# Output: ThirdParty/ios/Frameworks/{FFmpeg,LibSMB2}.xcframework
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/build_common.sh
source "$SCRIPT_DIR/lib/build_common.sh"
sp_reset_build_env

IOS_LOCK="$SP_THIRDPARTY/deps.ios.lock.json"
IOS_MIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["target"]["ios_min"])' "$IOS_LOCK")"
IOS_ROOT="$SP_THIRDPARTY/ios"
SLICES_DIR="$IOS_ROOT/slices"
FRAMEWORKS_DIR="$IOS_ROOT/Frameworks"
STAMP="$IOS_ROOT/.build-stamp.json"

MESON="$(sp_find_tool meson /opt/homebrew/bin/meson)"
NINJA="$(sp_find_tool ninja /opt/homebrew/bin/ninja)"
CMAKE="$(sp_find_tool cmake /opt/homebrew/bin/cmake)"
MAKE="$(sp_find_tool make /usr/bin/make)"
NM_TOOL="$(sp_find_tool nm /usr/bin/nm)"
PKG_CONFIG_BIN="$(sp_find_tool pkg-config /opt/homebrew/bin/pkg-config)"
LIBTOOL_BIN="/usr/bin/libtool"
JOBS="$(sysctl -n hw.ncpu)"

ios_lock_get() {
  python3 "$SP_DEPS_HELPER" --lock "$IOS_LOCK" get "$@"
}

DAV1D_VER="$(sp_lock_get dav1d version)"
SPEEX_VER="$(sp_lock_get speex version)"
FFMPEG_VER="$(sp_lock_get ffmpeg version)"
SMB2_VER="$(ios_lock_get libsmb2 version)"

IOS_SDK_VER="$(xcrun --sdk iphoneos --show-sdk-version)"
SIM_SDK_VER="$(xcrun --sdk iphonesimulator --show-sdk-version)"

RECIPE_ARGS=(
  --dependency dav1d
  --dependency speex
  --dependency ffmpeg
  --input "$SP_ROOT/Scripts/build_ios_deps.sh"
  --input "$SP_ROOT/Scripts/lib/build_common.sh"
  --input "$SP_ROOT/Scripts/lib/deps_lock.py"
  --input "$IOS_LOCK"
  --input "$SP_ROOT/Scripts/lib/sp_dovi_rpu.c"
  --input "$SP_ROOT/Scripts/lib/sp_dovi_rpu.h"
  --input "$SP_ROOT/$(sp_lock_get ffmpeg patches 0 path)"
  --input "$SP_ROOT/$(sp_lock_get ffmpeg patches 1 path)"
  --input "$SP_ROOT/$(sp_lock_get ffmpeg patches 2 path)"
  --input "$SP_ROOT/$(sp_lock_get ffmpeg patches 3 path)"
  --input "$SP_ROOT/$(sp_lock_get ffmpeg patches 4 path)"
  --tool "cmake=$CMAKE"
  --tool "make=$MAKE"
  --tool "meson=$MESON"
  --tool "ninja=$NINJA"
  --tool "pkg-config=$PKG_CONFIG_BIN"
  --tool "xcodebuild=/usr/bin/xcodebuild"
  --parameter "ios_min=$IOS_MIN"
  --parameter "iphoneos_sdk=$IOS_SDK_VER"
  --parameter "iphonesimulator_sdk=$SIM_SDK_VER"
)

REQUIRED_OUTPUTS=(
  "$FRAMEWORKS_DIR/FFmpeg.xcframework/Info.plist"
  "$FRAMEWORKS_DIR/FFmpeg.xcframework/ios-arm64/libFFmpeg.a"
  "$FRAMEWORKS_DIR/FFmpeg.xcframework/ios-arm64_x86_64-simulator/libFFmpeg.a"
  "$FRAMEWORKS_DIR/LibSMB2.xcframework/Info.plist"
  "$FRAMEWORKS_DIR/LibSMB2.xcframework/ios-arm64/libsmb2.a"
  "$FRAMEWORKS_DIR/LibSMB2.xcframework/ios-arm64_x86_64-simulator/libsmb2.a"
)
# Normalize simulator slice dir name check using wildcard-free Info.plist + actual slice check.
check_ios_outputs() {
  [ -f "$FRAMEWORKS_DIR/FFmpeg.xcframework/Info.plist" ] &&
  [ -f "$FRAMEWORKS_DIR/FFmpeg.xcframework/ios-arm64/libFFmpeg.a" ] &&
  [ -f "$FRAMEWORKS_DIR/FFmpeg.xcframework/ios-arm64-simulator/libFFmpeg.a" ] &&
  [ -f "$FRAMEWORKS_DIR/LibSMB2.xcframework/Info.plist" ] &&
  [ -f "$FRAMEWORKS_DIR/LibSMB2.xcframework/ios-arm64/libsmb2.a" ] &&
  [ -f "$FRAMEWORKS_DIR/LibSMB2.xcframework/ios-arm64-simulator/libsmb2.a" ]
}

RECIPE_HASH="$(sp_recipe_hash "${RECIPE_ARGS[@]}")"
if check_ios_outputs && sp_stamp_matches "$STAMP" "$RECIPE_HASH"; then
  echo "==> iOS dependencies already match the current recipe ($RECIPE_HASH)"
  exit 0
fi

mkdir -p "$SP_DOWNLOADS"
sp_verified_download "$(sp_lock_get dav1d url)" "$(sp_lock_get dav1d sha256)" "$SP_DOWNLOADS/$(sp_lock_get dav1d archive)"
sp_verified_download "$(sp_lock_get speex url)" "$(sp_lock_get speex sha256)" "$SP_DOWNLOADS/$(sp_lock_get speex archive)"
sp_verified_download "$(sp_lock_get ffmpeg url)" "$(sp_lock_get ffmpeg sha256)" "$SP_DOWNLOADS/$(sp_lock_get ffmpeg archive)"
sp_verified_download "$(ios_lock_get libsmb2 url)" "$(ios_lock_get libsmb2 sha256)" "$SP_DOWNLOADS/$(ios_lock_get libsmb2 archive)"

WORK="$(mktemp -d "$SP_THIRDPARTY/.ios-deps-build.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

STAGED_ROOT="$WORK/staged"
mkdir -p "$STAGED_ROOT/slices" "$STAGED_ROOT/Frameworks"

build_slice() {
  local sdk="$1"
  local min_flag="$2"
  local expected_platform="$3"

  echo "============================================================"
  echo "==> Building iOS slice: $sdk (arm64 / iOS $IOS_MIN)"
  echo "============================================================"

  local sdkroot cc cxx ar ld ranlib strip_bin
  sdkroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  cc="$(xcrun --sdk "$sdk" --find clang)"
  cxx="$(xcrun --sdk "$sdk" --find clang++)"
  ar="$(xcrun --sdk "$sdk" --find ar)"
  ld="$(xcrun --sdk "$sdk" --find ld)"
  ranlib="$(xcrun --sdk "$sdk" --find ranlib)"
  strip_bin="$(xcrun --sdk "$sdk" --find strip)"

  local slice_work="$WORK/$sdk"
  local slice_prefix="$SLICES_DIR/$sdk"
  local dest="$slice_work/dest"
  local staged_prefix="$dest$slice_prefix"
  mkdir -p "$slice_work/src" "$dest" "$staged_prefix/lib/pkgconfig"

  local cflags="-isysroot $sdkroot -arch arm64 $min_flag -O2 -fPIC"
  local ldflags="-isysroot $sdkroot -arch arm64 $min_flag"

  # 1. dav1d
  echo "==> [$sdk] 1/4 dav1d $DAV1D_VER"
  sp_extract_archive "$SP_DOWNLOADS/$(sp_lock_get dav1d archive)" "$slice_work/src"
  local dav1d_src="$slice_work/src/$(sp_lock_get dav1d source_dir)"
  local dav1d_prefix="$slice_prefix/dav1d"
  local dav1d_staged="$dest$dav1d_prefix"

  cat > "$slice_work/meson-cross.txt" <<EOF
[binaries]
c = '$cc'
ar = '$ar'
strip = '$strip_bin'
pkg-config = '$PKG_CONFIG_BIN'

[built-in options]
c_args = ['-isysroot', '$sdkroot', '-arch', 'arm64', '$min_flag', '-O2']
c_link_args = ['-isysroot', '$sdkroot', '-arch', 'arm64', '$min_flag']

[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
EOF

  PKG_CONFIG_PATH="" PKG_CONFIG_LIBDIR="" PKG_CONFIG_SYSROOT_DIR="" \
    "$MESON" setup "$slice_work/dav1d-build" "$dav1d_src" \
      --cross-file "$slice_work/meson-cross.txt" \
      --prefix="$dav1d_prefix" \
      --wrap-mode=nofallback \
      --default-library=static \
      --buildtype=release \
      -Denable_tools=false \
      -Denable_tests=false \
      -Denable_examples=false \
      >"$slice_work/dav1d-meson.log" 2>&1 || { tail -40 "$slice_work/dav1d-meson.log" >&2; exit 1; }
  "$NINJA" -C "$slice_work/dav1d-build" -j"$JOBS" >"$slice_work/dav1d-ninja.log" 2>&1 || { tail -40 "$slice_work/dav1d-ninja.log" >&2; exit 1; }
  "$MESON" install -C "$slice_work/dav1d-build" --destdir "$dest" >"$slice_work/dav1d-install.log" 2>&1 || { tail -40 "$slice_work/dav1d-install.log" >&2; exit 1; }
  [ -s "$dav1d_staged/lib/libdav1d.a" ] || sp_die "[$sdk] libdav1d.a missing"

  # 2. speex
  echo "==> [$sdk] 2/4 speex $SPEEX_VER"
  sp_extract_archive "$SP_DOWNLOADS/$(sp_lock_get speex archive)" "$slice_work/src"
  local speex_src="$slice_work/src/$(sp_lock_get speex source_dir)"
  local speex_prefix="$slice_prefix/speex"
  local speex_staged="$dest$speex_prefix"
  (
    cd "$speex_src"
    export CC="$cc" CXX="$cxx" AR="$ar" LD="$ld" RANLIB="$ranlib" STRIP="$strip_bin"
    export CFLAGS="$cflags" LDFLAGS="$ldflags" PKG_CONFIG=/usr/bin/false
    ./configure --host=aarch64-apple-darwin --prefix="$speex_prefix" \
      --disable-shared --enable-static --disable-binaries --disable-examples \
      --disable-sse --disable-neon \
      >"$slice_work/speex-cfg.log" 2>&1 || { tail -40 "$slice_work/speex-cfg.log" >&2; exit 1; }
    "$MAKE" -j"$JOBS" >"$slice_work/speex-make.log" 2>&1 || { tail -40 "$slice_work/speex-make.log" >&2; exit 1; }
    "$MAKE" DESTDIR="$dest" install >"$slice_work/speex-install.log" 2>&1 || { tail -40 "$slice_work/speex-install.log" >&2; exit 1; }
  )
  [ -s "$speex_staged/lib/libspeex.a" ] || sp_die "[$sdk] libspeex.a missing"

  # 3. ffmpeg
  echo "==> [$sdk] 3/4 ffmpeg $FFMPEG_VER"
  sp_extract_archive "$SP_DOWNLOADS/$(sp_lock_get ffmpeg archive)" "$slice_work/src"
  local ff_src="$slice_work/src/$(sp_lock_get ffmpeg source_dir)"
  local ff_prefix="$slice_prefix/ffmpeg"
  local ff_staged="$dest$ff_prefix"

  for idx in 0 1 2 3 4; do
    local patch_file="$SP_ROOT/$(sp_lock_get ffmpeg patches "$idx" path)"
    (cd "$ff_src" && patch --batch -F 0 -p1 < "$patch_file") >"$slice_work/ff-patch-$idx.log" 2>&1
  done
  printf '%s\n' "$FFMPEG_VER" > "$ff_src/VERSION"

  local DEMUXERS=mov,matroska,mpegts,mpegps,avi,asf,flv,ogg,wav,mp3,flac,aac,ac3,eac3,dts,m4v,h264,hevc,ivf,mpegvideo,srt,ass,webvtt,rm,wv,ape,tta,aiff,amr,mxf,av1,obu,dv,vvc,cavsvideo,dnxhd
  local VDEC=h264,hevc,mpeg2video,mpeg4,msmpeg4v1,msmpeg4v2,msmpeg4v3,wmv1,wmv2,wmv3,vc1,vp8,vp9,prores,mjpeg,theora,flv,h263,rawvideo,libdav1d,rv30,rv40,mpeg1video,vp6,vp6f,vp6a,rv10,rv20,svq1,svq3,dvvideo,huffyuv,utvideo,vvc,cavs,dnxhd,jpeg2000,ffv1
  local ADEC=aac,aac_latm,ac3,eac3,mp3,mp2,mp1,opus,vorbis,flac,alac,dca,truehd,mlp,wmav1,wmav2,wmapro,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_f32le,pcm_f64le,pcm_u8,pcm_alaw,pcm_mulaw,adpcm_ima_wav,adpcm_ms,cook,sipr,ra_144,ra_288,pcm_bluray,pcm_dvd,wavpack,ape,tta,amrnb,amrwb,libspeex,wmalossless
  local SDEC=subrip,ass,ssa,webvtt,mov_text,text
  local PARSERS=h264,hevc,mpeg4video,mpegvideo,mjpeg,prores,vp8,vp9,av1,aac,aac_latm,ac3,mpegaudio,opus,vorbis,flac,dca,mlp,vvc,cavsvideo,dnxhd,jpeg2000,ffv1
  local BSFS=extract_extradata,av1_frame_merge

  (
    cd "$ff_src"
    export PKG_CONFIG="$PKG_CONFIG_BIN"
    export PKG_CONFIG_LIBDIR="$dav1d_staged/lib/pkgconfig:$speex_staged/lib/pkgconfig"
    export PKG_CONFIG_PATH=""
    export PKG_CONFIG_SYSROOT_DIR="$dest"
    ./configure \
      --prefix="$ff_prefix" \
      --enable-cross-compile --target-os=darwin --arch=arm64 \
      --cc="$cc" --ar="$ar" --ranlib="$ranlib" --strip="$strip_bin" \
      --pkg-config="$PKG_CONFIG_BIN" \
      --extra-cflags="$cflags -I$dav1d_staged/include -I$speex_staged/include" \
      --extra-ldflags="$ldflags -L$dav1d_staged/lib -L$speex_staged/lib" \
      --enable-static --disable-shared \
      --disable-programs --disable-doc \
      --disable-avdevice --disable-avfilter \
      --disable-network --disable-autodetect \
      --disable-everything \
      --enable-bzlib --enable-zlib \
      --enable-libdav1d --enable-libspeex \
      --enable-demuxer="$DEMUXERS" \
      --enable-decoder="$VDEC,$ADEC,$SDEC" \
      --enable-parser="$PARSERS" \
      --enable-bsf="$BSFS" \
      --enable-protocol=file \
      --disable-iconv --disable-lzma --disable-securetransport \
      --disable-audiotoolbox --disable-videotoolbox --disable-coreimage \
      --disable-hwaccels --disable-xlib --disable-vulkan \
      --disable-debug \
      >"$slice_work/ff-cfg.log" 2>&1 || { tail -50 "$slice_work/ff-cfg.log" >&2; exit 1; }

    "$MAKE" -j"$JOBS" >"$slice_work/ff-make.log" 2>&1 || { tail -50 "$slice_work/ff-make.log" >&2; exit 1; }
    "$cc" -std=c11 -O2 -isysroot "$sdkroot" -arch arm64 "$min_flag" \
      -I "$ff_src" -I "$SP_ROOT/Scripts/lib" \
      -c "$SP_ROOT/Scripts/lib/sp_dovi_rpu.c" -o "$slice_work/sp_dovi_rpu.o"
    "$ar" r libavcodec/libavcodec.a "$slice_work/sp_dovi_rpu.o"
    "$ranlib" libavcodec/libavcodec.a
    "$MAKE" DESTDIR="$dest" install >"$slice_work/ff-install.log" 2>&1 || { tail -50 "$slice_work/ff-install.log" >&2; exit 1; }
  )
  cp "$SP_ROOT/Scripts/lib/sp_dovi_rpu.h" "$ff_staged/include/libavcodec/sp_dovi_rpu.h"

  # 4. libsmb2
  echo "==> [$sdk] 4/4 libsmb2 $SMB2_VER"
  sp_extract_archive "$SP_DOWNLOADS/$(ios_lock_get libsmb2 archive)" "$slice_work/src"
  local smb_src="$slice_work/src/$(ios_lock_get libsmb2 source_dir)"
  local smb_prefix="$slice_prefix/libsmb2"
  local smb_staged="$dest$smb_prefix"
  "$CMAKE" \
    -S "$smb_src" \
    -B "$slice_work/smb2-build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DENABLE_EXAMPLES=OFF \
    -DENABLE_LIBKRB5=OFF \
    -DENABLE_GSSAPI=OFF \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_INSTALL_PREFIX="$smb_prefix" \
    -DCMAKE_C_COMPILER="$cc" \
    -DCMAKE_OSX_SYSROOT="$sdkroot" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="" \
    -DCMAKE_C_FLAGS="-isysroot $sdkroot -arch arm64 $min_flag -O2" \
    -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local;/opt/X11" \
    >"$slice_work/smb2-cmake.log" 2>&1 || { tail -40 "$slice_work/smb2-cmake.log" >&2; exit 1; }
  "$CMAKE" --build "$slice_work/smb2-build" -j"$JOBS" >"$slice_work/smb2-build.log" 2>&1 || { tail -40 "$slice_work/smb2-build.log" >&2; exit 1; }
  DESTDIR="$dest" "$CMAKE" --install "$slice_work/smb2-build" >"$slice_work/smb2-install.log" 2>&1 || { tail -40 "$slice_work/smb2-install.log" >&2; exit 1; }
  [ -s "$smb_staged/lib/libsmb2.a" ] || sp_die "[$sdk] libsmb2.a missing"

  # Merge FFmpeg + dav1d + speex into a single archive & unified include dir.
  local merged_dir="$STAGED_ROOT/slices/$sdk"
  mkdir -p "$merged_dir/ffmpeg-bundle/lib" "$merged_dir/ffmpeg-bundle/include" "$merged_dir/libsmb2/lib" "$merged_dir/libsmb2/include"
  "$LIBTOOL_BIN" -static -o "$merged_dir/ffmpeg-bundle/lib/libFFmpeg.a" \
    "$ff_staged/lib/libavformat.a" \
    "$ff_staged/lib/libavcodec.a" \
    "$ff_staged/lib/libavutil.a" \
    "$ff_staged/lib/libswscale.a" \
    "$ff_staged/lib/libswresample.a" \
    "$dav1d_staged/lib/libdav1d.a" \
    "$speex_staged/lib/libspeex.a"
  cp -R "$ff_staged/include/." "$merged_dir/ffmpeg-bundle/include/"
  cp -R "$dav1d_staged/include/." "$merged_dir/ffmpeg-bundle/include/"
  cp -R "$speex_staged/include/." "$merged_dir/ffmpeg-bundle/include/"

  cp "$smb_staged/lib/libsmb2.a" "$merged_dir/libsmb2/lib/libsmb2.a"
  cp -R "$smb_staged/include/." "$merged_dir/libsmb2/include/"

  # Copy libsmb2 LGPL-2.1 license verbatim to ThirdParty/ios/Licenses.
  mkdir -p "$STAGED_ROOT/Licenses/libsmb2"
  cp "$smb_src/LICENCE-LGPL-2.1.txt" "$STAGED_ROOT/Licenses/libsmb2/LICENCE-LGPL-2.1.txt"

  # Verify platform, minos, and required symbols on both archives.
  local expected_plat_num="2"
  if [ "$expected_platform" != "IOS" ]; then
    expected_plat_num="7"
  fi
  for lib in "$merged_dir/ffmpeg-bundle/lib/libFFmpeg.a" "$merged_dir/libsmb2/lib/libsmb2.a"; do
    local archs
    archs="$(lipo -archs "$lib")"
    [ "$archs" = "arm64" ] || sp_die "[$sdk] unexpected arch $archs in $lib"
    otool -l "$lib" > "$slice_work/load-commands.txt"
    awk -v pnum="$expected_plat_num" -v pname="$expected_platform" \
      '$1 == "platform" && ($2 == pnum || $2 == pname) { found++ } END { if (!found) exit 1 }' \
      "$slice_work/load-commands.txt" || sp_die "[$sdk] $lib missing platform $expected_platform"
    awk -v expected="$IOS_MIN" \
      '$1 == "minos" { found++; if ($2 != expected) exit 1 } END { if (!found) exit 1 }' \
      "$slice_work/load-commands.txt" || sp_die "[$sdk] $lib missing minos $IOS_MIN"
  done

  "$NM_TOOL" -g --defined-only "$merged_dir/ffmpeg-bundle/lib/libFFmpeg.a" > "$slice_work/ff-syms.txt"
  for sym in _avformat_open_input _avcodec_send_packet _dav1d_open _speex_decode_int _sp_dovi_parser_parse; do
    grep -q " $sym\$" "$slice_work/ff-syms.txt" || sp_die "[$sdk] missing symbol $sym in libFFmpeg.a"
  done
  "$NM_TOOL" -g --defined-only "$merged_dir/libsmb2/lib/libsmb2.a" > "$slice_work/smb-syms.txt"
  for sym in _smb2_init_context _smb2_pread _smb2_opendir _smb2_share_enum_async; do
    grep -q " $sym\$" "$slice_work/smb-syms.txt" || sp_die "[$sdk] missing symbol $sym in libsmb2.a"
  done
}

build_slice iphoneos "-miphoneos-version-min=$IOS_MIN" "IOS"
build_slice iphonesimulator "-mios-simulator-version-min=$IOS_MIN" "IOSSIMULATOR"

echo "==> Creating FFmpeg.xcframework & LibSMB2.xcframework"
xcodebuild -create-xcframework \
  -library "$STAGED_ROOT/slices/iphoneos/ffmpeg-bundle/lib/libFFmpeg.a" \
  -headers "$STAGED_ROOT/slices/iphoneos/ffmpeg-bundle/include" \
  -library "$STAGED_ROOT/slices/iphonesimulator/ffmpeg-bundle/lib/libFFmpeg.a" \
  -headers "$STAGED_ROOT/slices/iphonesimulator/ffmpeg-bundle/include" \
  -output "$STAGED_ROOT/Frameworks/FFmpeg.xcframework" >/dev/null

xcodebuild -create-xcframework \
  -library "$STAGED_ROOT/slices/iphoneos/libsmb2/lib/libsmb2.a" \
  -headers "$STAGED_ROOT/slices/iphoneos/libsmb2/include" \
  -library "$STAGED_ROOT/slices/iphonesimulator/libsmb2/lib/libsmb2.a" \
  -headers "$STAGED_ROOT/slices/iphonesimulator/libsmb2/include" \
  -output "$STAGED_ROOT/Frameworks/LibSMB2.xcframework" >/dev/null

sp_write_stamp "$STAGED_ROOT/.build-stamp.json" "${RECIPE_ARGS[@]}"
sp_atomic_replace_directory "$STAGED_ROOT" "$IOS_ROOT"

echo "==> Complete: $FRAMEWORKS_DIR (recipe ${RECIPE_HASH:0:12})"
