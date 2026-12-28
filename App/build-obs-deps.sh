#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$PWD"
PREFIX="$ROOT/deps/install"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
mkdir -p deps build/licenses
fetch() {
  local name="$1" url="$2" revision="$3"
  if [[ ! -d "deps/$name/.git" ]]; then git init "deps/$name"; fi
  git -C "deps/$name" fetch --depth 1 "$url" "$revision"
  git -C "deps/$name" checkout --detach FETCH_HEAD
  [[ "$(git -C "deps/$name" rev-parse HEAD)" == "$revision" ]]
}
fetch openssl https://github.com/openssl/openssl.git c1eeb9406b6142148f267594197d853403d10208
(cd deps/openssl; ./Configure ios64-xcrun no-shared no-tests --prefix="$PREFIX" -miphoneos-version-min=16.0; make -j3; make install_sw)
fetch srt https://github.com/Haivision/srt.git a8c6b65520f814c5bd8f801be48c33ceece7c4a6
cmake -S deps/srt -B deps/srt-build -DCMAKE_POLICY_VERSION_MINIMUM=3.5 -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$SDK" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
  -DENABLE_APPS=OFF -DENABLE_ENCRYPTION=ON -DUSE_ENCLIB=openssl -DOPENSSL_ROOT_DIR="$PREFIX" -DOPENSSL_USE_STATIC_LIBS=TRUE \
  -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_VISIBILITY_PRESET=hidden -DCMAKE_C_VISIBILITY_PRESET=hidden
cmake --build deps/srt-build -j 3
cmake --install deps/srt-build
cp deps/srt/LICENSE build/licenses/SRT-LICENSE
fetch ffmpeg https://github.com/FFmpeg/FFmpeg.git f46e514491172d15bd74b4abb1814cd2f05a763e
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig"
(cd deps/ffmpeg; ./configure --prefix="$PREFIX" --enable-cross-compile --target-os=darwin --arch=aarch64 \
 --cc="$(xcrun --sdk iphoneos --find clang)" --sysroot="$SDK" \
 --extra-cflags="-arch arm64 -miphoneos-version-min=16.0 -fvisibility=hidden -I$PREFIX/include" \
 --extra-ldflags="-arch arm64 -miphoneos-version-min=16.0 -L$PREFIX/lib" \
 --extra-libs="-lc++ -framework Security -framework CoreFoundation" --pkg-config-flags=--static \
 --disable-everything --disable-programs --disable-doc --disable-shared --enable-static \
 --disable-avdevice --disable-avfilter --disable-swscale --enable-network --enable-libsrt \
 --enable-protocol=libsrt --enable-demuxer=mpegts --enable-parser=h264,aac \
 --enable-decoder=h264,aac --enable-hwaccel=h264_videotoolbox --enable-videotoolbox \
 --enable-swresample; make -j3; make install)
cp deps/ffmpeg/COPYING.LGPLv2.1 build/licenses/FFmpeg-LICENSE
cp deps/openssl/LICENSE.txt build/licenses/OpenSSL-LICENSE
cp deps/ffmpeg/ffbuild/config.log build/ffmpeg-config.log
printf '%s\n' 'SRT a8c6b65520f814c5bd8f801be48c33ceece7c4a6' 'FFmpeg f46e514491172d15bd74b4abb1814cd2f05a763e' 'OpenSSL c1eeb9406b6142148f267594197d853403d10208' > build/dependencies.txt
