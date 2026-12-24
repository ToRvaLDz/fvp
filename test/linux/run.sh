#!/bin/sh
# Opt-in test of the queued (iOS) Dart path against the real libmdk, on Linux:
#   sh test/linux/run.sh
# Needs flutter, c++, ffmpeg and the MDK SDK: linux/mdk-sdk (downloaded by a
# Linux build of an app using this plugin) or MDK_SDK=<dir>.
set -e
root=$(cd "$(dirname "$0")/../.." && pwd)
sdk=${MDK_SDK:-$root/linux/mdk-sdk}
case $(uname -m) in
    x86_64) arch=amd64 ;;
    aarch64) arch=arm64 ;;
    *) arch=$(uname -m) ;;
esac
if [ ! -d "$sdk/include" ] || [ ! -d "$sdk/lib/$arch" ]; then
    echo "MDK SDK not found in $sdk: set MDK_SDK" >&2
    exit 1
fi
out=$(mktemp -d)
# pub get rewrites it: put it back on the way out.
cp "$root/analysis_options.yaml" "$out/analysis_options.yaml"
trap 'cp "$out/analysis_options.yaml" "$root/analysis_options.yaml"; rm -rf "$out"' EXIT
"${CXX:-c++}" -std=c++20 -shared -fPIC -pthread -fno-rtti -fno-exceptions -fvisibility=hidden \
    -DDART_SHARED_LIB -I"$sdk/include" "$root/lib/src/callbacks.cpp" \
    -L"$sdk/lib/$arch" -lmdk -o "$out/libfvp.so"
ffmpeg -loglevel error -f lavfi -i testsrc=size=320x240:rate=25 -f lavfi -i anullsrc=r=48000:cl=stereo \
    -t 60 -c:v libx264 -pix_fmt yuv420p -c:a aac "$out/silent.mp4"
cd "$root"
flutter pub get --no-example
FVP_LINUX_TEST=1 FVP_TEST_MEDIA="$out/silent.mp4" LD_LIBRARY_PATH="$out:$sdk/lib/$arch" \
    flutter test --no-pub --concurrency=1 test/linux
