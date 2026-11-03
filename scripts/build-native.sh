#!/usr/bin/env bash
# Builds OpenSSL and libssh2 from pinned, hash-verified source archives into static
# XCFrameworks under Vendor/artifacts/.
#
#   scripts/build-native.sh           build what is missing; reuse finished slices
#   scripts/build-native.sh --clean   discard Vendor/build and Vendor/artifacts first
#
# Slices: macOS (arm64, x86_64), iOS device arm64, iOS simulator arm64.
#
# Outputs:
#   Vendor/artifacts/COpenSSL.xcframework   libcrypto and libssl merged, module COpenSSL
#   Vendor/artifacts/CLibSSH2.xcframework   libssh2, module CLibSSH2, links system zlib
#
# Headers live in a per-module subdirectory of the XCFramework `Headers` directory. Clang finds
# <dir>/<Module>/module.modulemap for an explicit import, and the subdirectory stops Xcode's
# "multiple commands produce include/module.modulemap" collision between two XCFrameworks.
set -euo pipefail

OPENSSL_VERSION=3.5.9 # LTS branch
OPENSSL_SHA256=603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
OPENSSL_URL="https://github.com/openssl/openssl/releases/download/openssl-${OPENSSL_VERSION}/openssl-${OPENSSL_VERSION}.tar.gz"

LIBSSH2_VERSION=1.11.1
LIBSSH2_SHA256=d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7
LIBSSH2_URL="https://libssh2.org/download/libssh2-${LIBSSH2_VERSION}.tar.gz"
# Security backports for 1.11.1, the newest upstream release. See "Native dependencies" in
# docs/ARCHITECTURE.md. Applied in name order; SHA256SUMS pins their content.
LIBSSH2_PATCHES="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Vendor/patches/libssh2-${LIBSSH2_VERSION}"

MACOS_MIN=14.0
IOS_MIN=18.0

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$ROOT/Vendor/build"
ART="$ROOT/Vendor/artifacts"
JOBS="$(sysctl -n hw.ncpu)"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

if [[ "${1:-}" == "--clean" ]]; then
    rm -rf "$WORK" "$ART"
fi
mkdir -p "$WORK/src" "$ART"

for tool in cmake perl xcrun xcodebuild libtool lipo shasum curl patch; do
    command -v "$tool" >/dev/null || die "missing tool: $tool"
done

fetch() { # url sha256 dest
    local url="$1" sha="$2" dest="$3" tmp
    if [[ ! -f "$dest" ]]; then
        log "download $url"
        tmp="$dest.partial"
        curl --fail --location --silent --show-error --retry 3 -o "$tmp" "$url"
        mv "$tmp" "$dest"
    fi
    if ! echo "$sha  $dest" | shasum -a 256 -c --status -; then
        rm -f "$dest"
        die "SHA-256 mismatch for $(basename "$dest"), expected $sha"
    fi
    log "verified $(basename "$dest")"
}

# slice name -> OpenSSL target, SDK, CMake system, min-version flag, architecture
openssl_target() {
    case "$1" in
        macos-arm64) echo darwin64-arm64-cc ;;
        macos-x86_64) echo darwin64-x86_64-cc ;;
        ios-arm64) echo ios64-xcrun ;;
        iossim-arm64) echo iossimulator-arm64-xcrun ;;
        *) die "unknown slice $1" ;;
    esac
}
slice_sdk() { case "$1" in macos-*) echo macosx ;; ios-*) echo iphoneos ;; iossim-*) echo iphonesimulator ;; esac; }
slice_arch() { echo "${1##*-}"; }
slice_system() { case "$1" in macos-*) echo Darwin ;; *) echo iOS ;; esac; }
slice_min() { case "$1" in macos-*) echo "$MACOS_MIN" ;; *) echo "$IOS_MIN" ;; esac; }
slice_min_flag() {
    case "$1" in
        macos-*) echo "-mmacosx-version-min=$MACOS_MIN" ;;
        ios-*) echo "-miphoneos-version-min=$IOS_MIN" ;;
        iossim-*) echo "-mios-simulator-version-min=$IOS_MIN" ;;
    esac
}

build_openssl() { # slice
    local slice="$1" prefix="$WORK/openssl/$slice/prefix" dir="$WORK/openssl/$slice/src"
    [[ -f "$prefix/lib/libcrypto.a" && -f "$prefix/lib/libssl.a" ]] && { log "openssl $slice: cached"; return; }
    log "openssl $slice: build"
    rm -rf "$WORK/openssl/$slice"
    mkdir -p "$dir" "$prefix"
    tar xzf "$WORK/src/openssl-$OPENSSL_VERSION.tar.gz" -C "$dir" --strip-components=1
    (
        cd "$dir"
        # no-async: iOS has no usable ucontext. no-module/no-dso: everything is static.
        # no-engine/no-legacy: removed attack surface nothing here needs.
        env -u CFLAGS -u LDFLAGS SDKROOT="$(xcrun --sdk "$(slice_sdk "$slice")" --show-sdk-path)" \
            perl ./Configure "$(openssl_target "$slice")" \
            --prefix="$prefix" --libdir=lib \
            no-shared no-module no-dso no-engine no-legacy no-async no-comp \
            no-tests no-apps no-docs no-ui-console \
            "$(slice_min_flag "$slice")"
        make -j"$JOBS" build_libs
        make install_dev
    ) >"$WORK/openssl/$slice/build.log" 2>&1 || die "openssl $slice failed, see $WORK/openssl/$slice/build.log"
}

build_libssh2() { # slice
    local slice="$1" ossl="$WORK/openssl/$slice/prefix" prefix="$WORK/libssh2/$slice/prefix" bdir="$WORK/libssh2/$slice/build"
    local stamp="$prefix/patches.sha256" want
    want="$(shasum -a 256 "$LIBSSH2_PATCHES/SHA256SUMS" | cut -d' ' -f1)"
    [[ -f "$prefix/lib/libssh2.a" && "$(cat "$stamp" 2>/dev/null)" == "$want" ]] && { log "libssh2 $slice: cached"; return; }
    log "libssh2 $slice: build"
    rm -rf "$WORK/libssh2/$slice"
    mkdir -p "$bdir" "$prefix"
    {
        cmake -S "$WORK/src/libssh2-$LIBSSH2_VERSION" -B "$bdir" \
            -DCMAKE_SYSTEM_NAME="$(slice_system "$slice")" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_INSTALL_PREFIX="$prefix" \
            -DCMAKE_INSTALL_LIBDIR=lib \
            -DCMAKE_OSX_SYSROOT="$(xcrun --sdk "$(slice_sdk "$slice")" --show-sdk-path)" \
            -DCMAKE_OSX_ARCHITECTURES="$(slice_arch "$slice")" \
            -DCMAKE_OSX_DEPLOYMENT_TARGET="$(slice_min "$slice")" \
            -DCMAKE_C_FLAGS="$(slice_min_flag "$slice")" \
            -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC_LIBS=ON \
            -DBUILD_EXAMPLES=OFF -DBUILD_TESTING=OFF \
            -DCRYPTO_BACKEND=OpenSSL \
            -DOPENSSL_INCLUDE_DIR="$ossl/include" \
            -DOPENSSL_CRYPTO_LIBRARY="$ossl/lib/libcrypto.a" \
            -DOPENSSL_SSL_LIBRARY="$ossl/lib/libssl.a" \
            -DENABLE_ZLIB_COMPRESSION=ON \
            -DENABLE_DEBUG_LOGGING=OFF
        cmake --build "$bdir" --parallel "$JOBS"
        cmake --install "$bdir"
    } >"$WORK/libssh2/$slice/build.log" 2>&1 || die "libssh2 $slice failed, see $WORK/libssh2/$slice/build.log"
    grep -q 'Found ZLIB' "$WORK/libssh2/$slice/build.log" || die "libssh2 $slice did not find zlib"
    echo "$want" >"$stamp"
}

write_openssl_headers() { # dest
    local dest="$1" src="$WORK/openssl/macos-arm64/prefix/include"
    rm -rf "$dest"; mkdir -p "$dest/COpenSSL"
    cp -R "$src/openssl" "$dest/openssl"
    cat >"$dest/COpenSSL/shim.h" <<'H'
#pragma once
#include <openssl/opensslv.h>
#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/bio.h>
#include <openssl/rand.h>
#include <openssl/sha.h>
#include <openssl/kdf.h>
#include <openssl/core_names.h>
#include <openssl/bn.h>
#include <openssl/ec.h>
#include <openssl/obj_mac.h>
H
    cat >"$dest/COpenSSL/module.modulemap" <<'M'
module COpenSSL {
    header "shim.h"
    export *
}
M
}

write_libssh2_headers() { # dest
    local dest="$1" src="$WORK/libssh2/macos-arm64/prefix/include"
    rm -rf "$dest"; mkdir -p "$dest/CLibSSH2"
    cp "$src"/libssh2*.h "$dest/CLibSSH2/"
    cat >"$dest/CLibSSH2/module.modulemap" <<'M'
module CLibSSH2 {
    header "libssh2.h"
    header "libssh2_sftp.h"
    header "libssh2_publickey.h"
    link "z"
    export *
}
M
}

# The two macOS slices have to become one fat library before xcodebuild will take them.
assemble() {
    local lib="$WORK/lib"
    rm -rf "$lib"; mkdir -p "$lib"
    local slice
    for slice in macos-arm64 macos-x86_64 ios-arm64 iossim-arm64; do
        mkdir -p "$lib/$slice"
        libtool -static -no_warning_for_no_symbols -o "$lib/$slice/libCOpenSSL.a" \
            "$WORK/openssl/$slice/prefix/lib/libcrypto.a" "$WORK/openssl/$slice/prefix/lib/libssl.a"
        cp "$WORK/libssh2/$slice/prefix/lib/libssh2.a" "$lib/$slice/libCLibSSH2.a"
    done
    mkdir -p "$lib/macos"
    local name
    for name in libCOpenSSL.a libCLibSSH2.a; do
        lipo -create "$lib/macos-arm64/$name" "$lib/macos-x86_64/$name" -output "$lib/macos/$name"
    done

    write_openssl_headers "$WORK/headers/openssl"
    write_libssh2_headers "$WORK/headers/libssh2"

    rm -rf "$ART/COpenSSL.xcframework" "$ART/CLibSSH2.xcframework"
    xcodebuild -create-xcframework \
        -library "$lib/macos/libCOpenSSL.a" -headers "$WORK/headers/openssl" \
        -library "$lib/ios-arm64/libCOpenSSL.a" -headers "$WORK/headers/openssl" \
        -library "$lib/iossim-arm64/libCOpenSSL.a" -headers "$WORK/headers/openssl" \
        -output "$ART/COpenSSL.xcframework" >/dev/null
    xcodebuild -create-xcframework \
        -library "$lib/macos/libCLibSSH2.a" -headers "$WORK/headers/libssh2" \
        -library "$lib/ios-arm64/libCLibSSH2.a" -headers "$WORK/headers/libssh2" \
        -library "$lib/iossim-arm64/libCLibSSH2.a" -headers "$WORK/headers/libssh2" \
        -output "$ART/CLibSSH2.xcframework" >/dev/null
}

# Fails the build if a required capability is missing from any slice. Symbol tables are captured
# into variables because `nm | grep -q` trips pipefail when grep exits early.
verify() {
    local lib defined undefined sym
    log "verify artifacts"
    while IFS= read -r lib; do
        lipo -info "$lib"
        defined="$(nm -gU "$lib" 2>/dev/null)"
        undefined="$(nm -u "$lib" 2>/dev/null)"
        for sym in libssh2_channel_direct_streamlocal_ex libssh2_userauth_publickey_frommemory \
            libssh2_session_handshake libssh2_sftp_init; do
            grep -q "_$sym\$" <<<"$defined" || die "$lib lacks $sym"
        done
        grep -q '_EVP_DigestSign$' <<<"$undefined" || die "$lib has no EVP_DigestSign reference (no ed25519)"
        grep -q '_deflateInit' <<<"$undefined" || die "$lib was built without zlib"
    done < <(find "$ART/CLibSSH2.xcframework" -name 'libCLibSSH2.a')
    while IFS= read -r lib; do
        lipo -info "$lib"
        defined="$(nm -gU "$lib" 2>/dev/null)"
        grep -q '_EVP_PKEY_new_raw_private_key$' <<<"$defined" || die "$lib lacks ed25519 raw key support"
    done < <(find "$ART/COpenSSL.xcframework" -name 'libCOpenSSL.a')
}

fetch "$OPENSSL_URL" "$OPENSSL_SHA256" "$WORK/src/openssl-$OPENSSL_VERSION.tar.gz"
fetch "$LIBSSH2_URL" "$LIBSSH2_SHA256" "$WORK/src/libssh2-$LIBSSH2_VERSION.tar.gz"
rm -rf "$WORK/src/libssh2-$LIBSSH2_VERSION"
tar xzf "$WORK/src/libssh2-$LIBSSH2_VERSION.tar.gz" -C "$WORK/src"
(cd "$LIBSSH2_PATCHES" && shasum -a 256 -c --status SHA256SUMS) || die "libssh2 patch checksum mismatch"
for patch_file in "$LIBSSH2_PATCHES"/*.patch; do
    patch -d "$WORK/src/libssh2-$LIBSSH2_VERSION" -p1 -s --no-backup-if-mismatch <"$patch_file" \
        || die "cannot apply $(basename "$patch_file")"
done
log "applied $(find "$LIBSSH2_PATCHES" -name '*.patch' | wc -l | tr -d ' ') libssh2 security patches"

for slice in macos-arm64 macos-x86_64 ios-arm64 iossim-arm64; do
    build_openssl "$slice"
    build_libssh2 "$slice"
done
assemble
verify
{
    echo "openssl $OPENSSL_VERSION sha256:$OPENSSL_SHA256"
    echo "libssh2 $LIBSSH2_VERSION sha256:$LIBSSH2_SHA256"
    echo "macos-min $MACOS_MIN ios-min $IOS_MIN"
} >"$ART/VERSIONS.txt"
log "done: $ART"
