#!/bin/bash
# Husk: build everything from a clean checkout to the IPA, in order.
#
# Runs on macOS with Xcode. Usage: ./scripts/ci_build.sh [output.ipa]
set -euo pipefail

HUSK_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$HUSK_ROOT/build/Husk.ipa}"
cd "$HUSK_ROOT"

step() { printf '\n\033[1;34m##### %s\033[0m\n' "$*"; }

# Newer Xcode ships without the Metal compiler; ANGLE and the app both need it, cached or not.
if [ -n "${CI:-}" ]; then xcodebuild -downloadComponent MetalToolchain; fi

# Android's C++ runtime, carried inside the app for APKs that lack it (see husk-tl-ld.c).
if [ -n "${CI:-}" ]; then
    NDK="${ANDROID_NDK_LATEST_HOME:-${ANDROID_NDK_HOME:-}}"
    if [ ! -d "$NDK" ]; then
        brew install --cask android-ndk
        NDK="$(brew --prefix)/share/android-ndk"
    fi
    CXX="$(find -L "$NDK" -path '*aarch64-linux-android/libc++_shared.so' -print -quit)"
    [ -n "$CXX" ] || { echo "libc++_shared.so not found in $NDK"; exit 1; }
    cp "$CXX" src/app/Husk/Resources/libc++_shared.so
fi

step "fetch sources"
./scripts/fetch_sources.sh

step "dependencies: libffi glib pixman libucontext libslirp"
./scripts/build_ios.sh libffi glib pixman libucontext libslirp

if [ ! -f build/ios-arm64/sysroot/lib/libANGLE-shared.dylib ]; then
    step "ANGLE (EGL/GLES over Metal)"
    ./scripts/build_angle_ios.sh
fi

if [ ! -f build/ios-arm64/sysroot/lib/libvirglrenderer.a ]; then
    step "libepoxy + virglrenderer"
    # build_ios.sh's cross environment, which the GPU script assumes is set.
    PKG_CONFIG_LIBDIR="$HUSK_ROOT/build/ios-arm64/sysroot/lib/pkgconfig:$HUSK_ROOT/build/ios-arm64/sysroot/share/pkgconfig" \
        ./scripts/build_gpu_ios.sh
fi

step "QEMU"
./scripts/build_ios.sh qemu

step "integrate Husk sources into QEMU, then rebuild it"
./scripts/integrate_husk.sh
./scripts/build_ios.sh qemurebuild

step "guest kernel + firmware"
./scripts/fetch_phase0_guest.sh

if [ ! -d build/ios-arm64/lib/MoltenVK.xcframework ]; then
    step "MoltenVK (Vulkan over Metal, for Unreal Engine games)"
    ./scripts/build_moltenvk_ios.sh
fi

step "on-device pairing (Rust)"
./scripts/build_rppairing_ios.sh

# Android 17's runtime adds about 170 MB to the IPA, so it is asked for. iOS loads only code signed with the app, so unlike
# the Android 17 system, which Husk downloads, it cannot be fetched later.
if [ "${HUSK_KERNARIUM:-0}" = 1 ]; then
    step "Kernarium runtime (Android 17)"
    ./scripts/fetch_kernarium_frameworks.sh
else
    rm -rf src/app/Frameworks/Kernarium
fi

if [ -n "${CI:-}" ]; then
    # StikJIT was built by a newer Swift: rewrite its "Module::Type" syntax so this Xcode can read it.
    find src/app/Frameworks/StikJIT.xcframework -name '*.swiftinterface' -exec perl -pi -e 's/StikJIT::StikJIT\.StikJIT::/StikJIT./g; s/StikJIT:://g; s/(\w+)::/$1./g' {} +
    # No PS4 library in this build: take it out of the project and the bundle check.
    if [ ! -f build/ios-arm64/lib/libhuskps4.dylib ]; then
        perl -ni -e 'if (/framework: .*libhuskps4\.dylib/) { $skip = 3; next } if ($skip) { $skip--; next } print' src/app/project.yml
        perl -pi -e 's/ libhuskps4\.dylib; do/; do/' scripts/package_ipa.sh
    fi
fi

step "app + IPA"
mkdir -p "$(dirname "$OUT")"
./scripts/package_ipa.sh "$OUT"
./scripts/package_ipa.sh --trollstore "${OUT%.ipa}.tipa"
