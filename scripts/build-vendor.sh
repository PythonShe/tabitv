#!/bin/bash
# Builds the C libraries the engine embeds into Packages/TabiCore/Vendor/FFmpeg.xcframework.
#
# FFmpeg is built LGPL-only and linked as one dylib, so the app can ship it
# without taking on the GPL. Homebrew's build is GPL and is never linked.
set -euo pipefail

FFMPEG_VERSION=9.1
FFMPEG_SHA=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
ARIB_VERSION=1.1.2
ARIB_SHA=649b50bde99272b97c66af2a8400163e2f84eae072d252daa26baaaf0866a1c2
MIN_MACOS=26.0

root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/Packages/TabiCore/Vendor"
work="${TABI_VENDOR_WORK:-$HOME/Library/Caches/tabitv-vendor}"
stamp="$out/.stamp"
want="$FFMPEG_VERSION-$ARIB_VERSION-$(shasum -a 256 "$0" | cut -c1-16)"
if [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ]; then
  echo "vendor libraries are up to date"
  exit 0
fi

mkdir -p "$work" "$out"
fetch() { # url sha file
  if ! echo "$2  $work/$3" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl -fsSL "$1" -o "$work/$3"
    echo "$2  $work/$3" | shasum -a 256 -c -
  fi
}
fetch "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz" "$FFMPEG_SHA" "ffmpeg-$FFMPEG_VERSION.tar.xz"
fetch "https://github.com/xqq/libaribcaption/archive/refs/tags/v$ARIB_VERSION.tar.gz" "$ARIB_SHA" "aribcaption-$ARIB_VERSION.tar.gz"

prefix="$work/prefix"
rm -rf "$prefix" "$work/src"
mkdir -p "$prefix" "$work/src"
tar xf "$work/ffmpeg-$FFMPEG_VERSION.tar.xz" -C "$work/src"
tar xf "$work/aribcaption-$ARIB_VERSION.tar.gz" -C "$work/src"

export MACOSX_DEPLOYMENT_TARGET=$MIN_MACOS
jobs=$(sysctl -n hw.ncpu)

# Its static build hides every symbol, and ours is re-exported from a dylib.
sed -i '' 's/VISIBILITY_PRESET hidden/VISIBILITY_PRESET default/' "$work/src/libaribcaption-$ARIB_VERSION/CMakeLists.txt"
cmake -S "$work/src/libaribcaption-$ARIB_VERSION" -B "$work/src/arib-build" \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=$MIN_MACOS -DCMAKE_INSTALL_PREFIX="$prefix" >"$work/arib.log"
cmake --build "$work/src/arib-build" -j "$jobs" --target install >>"$work/arib.log" 2>&1

cd "$work/src/ffmpeg-$FFMPEG_VERSION"
list() { tr -s ' \n' ',' <<<"$1" | sed 's/^,//;s/,$//'; }
demuxers=$(list "mpegts hls mov matroska flv live_flv mpegps mpegvideo avi ogg wav
  aac ac3 eac3 mp3 flac h264 hevc webvtt srt ass rtsp rtp sdp asf")
decoders=$(list "h264 hevc av1 vp8 vp9 mpeg1video mpeg2video mpeg4 msmpeg4v3 vc1 wmv3
  aac aac_latm ac3 eac3 dca truehd mp1float mp2float mp3float opus vorbis flac alac
  wmav2 wmapro pcm_s16le pcm_s16be pcm_s24le pcm_s24be pcm_s32le pcm_f32le pcm_bluray pcm_alaw pcm_mulaw
  dvbsub dvdsub pgssub subrip webvtt ass ssa movtext text ccaption")
hwaccels=$(list "h264_videotoolbox hevc_videotoolbox av1_videotoolbox vp9_videotoolbox")
# https is never used for traffic (the app's own reader does that), but the
# HLS demuxer refuses https URLs unless the protocol exists.
./configure --prefix="$prefix" --arch=arm64 --cc=clang \
  --extra-cflags="-mmacosx-version-min=$MIN_MACOS" --extra-ldflags="-mmacosx-version-min=$MIN_MACOS" \
  --disable-autodetect --disable-everything --disable-programs --disable-doc --disable-debug \
  --disable-avdevice --disable-avfilter --enable-static --disable-shared --enable-pic --enable-pthreads \
  --enable-network --enable-videotoolbox --enable-audiotoolbox --enable-securetransport --enable-zlib \
  --enable-demuxer="$demuxers" --enable-decoder="$decoders" --enable-hwaccel="$hwaccels" \
  --enable-parsers --enable-bsfs \
  --enable-protocol=file,http,https,tcp,tls,crypto,data,udp,rtp,rtmp >"$work/ffmpeg.log"
grep -E '^License:' "$work/ffmpeg.log"
make -j "$jobs" >>"$work/ffmpeg.log" 2>&1
make install >>"$work/ffmpeg.log" 2>&1

fw="$work/FFmpeg.build"
rm -rf "$fw" "$out/FFmpeg.xcframework"
mkdir -p "$fw/Headers"
cp -R "$prefix/include/"* "$fw/Headers/"
# Headers for APIs this build does not have; a module map would choke on them.
rm -f "$fw"/Headers/libavutil/hwcontext_{amf,cuda,d3d11va,d3d12va,drm,dxva2,mediacodec,oh,opencl,qsv,vaapi,vdpau,vulkan}.h
rm -f "$fw"/Headers/libavcodec/{d3d11va,dxva2,jni,mediacodec,qsv,vdpau}.h

force=()
for lib in avcodec avformat avutil swresample swscale aribcaption; do
  force+=("-Wl,-force_load,$prefix/lib/lib$lib.a")
done
clang -dynamiclib -arch arm64 -mmacosx-version-min=$MIN_MACOS -o "$fw/libTabiFFmpeg.dylib" \
  -install_name @rpath/libTabiFFmpeg.dylib "${force[@]}" -lc++ -lz -liconv \
  -framework CoreFoundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox \
  -framework AudioToolbox -framework Security -framework CoreText -framework CoreGraphics -framework QuartzCore
strip -x "$fw/libTabiFFmpeg.dylib"
xcodebuild -create-xcframework -library "$fw/libTabiFFmpeg.dylib" -headers "$fw/Headers" \
  -output "$out/FFmpeg.xcframework" >/dev/null
echo "$want" >"$stamp"
du -sh "$out/FFmpeg.xcframework"
