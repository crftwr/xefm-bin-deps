#!/bin/bash
# Build libarchive for Android as a single self-contained libarchive.so, for
# XeFM Pocket.
#
#   bash android/build-libarchive.sh [--clean] [abi ...]   (default: arm64-v8a x86_64)
#
# XeFM reads .7z, .rar, .iso, .cab, .cpio and .rpm through libarchive, reached
# from Python by the pure-ctypes `libarchive-c` binding. That binding carries no
# binary of its own and Android has no libarchive to find, so XeFM Pocket ships
# this one in its APK's jniLibs.
#
# The output is ONE shared library per ABI: zlib, bzip2, liblzma and libzstd are
# built static and linked in. bionic's libc stays dynamic -- it is the only libc
# an Android process can have, so the C runtime trap (CLAUDE.md) cannot happen
# here: libarchive's setlocale(LC_CTYPE, NULL) reads the process's own locale.
#
# What is deliberately in and out:
#
#   zlib bzip2 liblzma libzstd   Required, statically linked: see the Windows
#                                build's header for what each one buys. libzstd
#                                matters more here than there -- Android has no
#                                zstd program for libarchive to fall back on.
#                                zlib is built from the pin even though the NDK
#                                has a libz.so: this repository exists so a zlib
#                                CVE is answered by a re-release, and the
#                                platform's copy is whatever the device has.
#   iconv                        ON -- bionic has iconv(3) from API 28, and the
#                                minimum below is 29. It is what converts a
#                                header charset that is not UTF-8.
#   OpenSSL mbedTLS Nettle       OFF. Crypto would buy AES zip, which XeFM reads
#                                through Python's zipfile anyway, and digests
#                                for formats XeFM does not write. 7z and RAR5
#                                encryption are unsupported in libarchive with
#                                any crypto (see CLAUDE.md).
#   libxml2 expat                OFF -- xar only, which XeFM does not offer.
#   lz4 lzo libb2 pcre           OFF -- no format XeFM offers needs them.
#   ACL                          OFF -- bionic has no sys/acl.h.
#   tar cpio cat unzip tests     OFF -- this build is the library, nothing else.
#
# Upstream versions and hashes are NOT in this file: they live in ../sources.json,
# which every platform's build reads.
#
# Needs the Android NDK (ANDROID_NDK_HOME, or the newest under $ANDROID_HOME/ndk)
# and CMake with Ninja (the SDK's cmake package has both: sdkmanager "cmake;4.1.2";
# or cmake and ninja on PATH). Output: android/build/<abi>/ holds the zip and its
# .sha256.
set -euo pipefail

API=29   # XeFM Pocket's minSdk; also the first level with iconv(3) in bionic

CLEAN=0
ABIS=()
for arg in "$@"; do
    case "$arg" in
        --clean) CLEAN=1 ;;
        arm64-v8a|x86_64) ABIS+=("$arg") ;;
        *) echo "usage: build-libarchive.sh [--clean] [arm64-v8a|x86_64 ...]" >&2; exit 2 ;;
    esac
done
[ ${#ABIS[@]} -gt 0 ] || ABIS=(arm64-v8a x86_64)

# --- layout -------------------------------------------------------------------

REPO="$(cd "$(dirname "$0")/.." && pwd)"
DL="$REPO/.cache/src"
mkdir -p "$DL"

step() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# --- toolchain ----------------------------------------------------------------

step "Locating the build toolchain"
NDK="${ANDROID_NDK_HOME:-}"
if [ -z "$NDK" ] && [ -n "${ANDROID_HOME:-}" ] && [ -d "$ANDROID_HOME/ndk" ]; then
    NDK="$(ls -d "$ANDROID_HOME"/ndk/*/ 2>/dev/null | sort -V | tail -1)"
    NDK="${NDK%/}"
fi
[ -n "$NDK" ] && [ -f "$NDK/build/cmake/android.toolchain.cmake" ] \
    || die "no Android NDK: set ANDROID_NDK_HOME, or ANDROID_HOME with an ndk/ inside"
NDK_VERSION="$(sed -n 's/^Pkg.Revision *= *//p' "$NDK/source.properties")"
case "$(uname -s)" in
    Darwin) HOST_TAG=darwin-x86_64 ;;   # the NDK's macOS tools are universal
    Linux) HOST_TAG=linux-x86_64 ;;
    *) die "unsupported build host: $(uname -s)" ;;
esac
LLVM="$NDK/toolchains/llvm/prebuilt/$HOST_TAG/bin"
info "NDK $NDK_VERSION: $NDK"

if ! command -v cmake > /dev/null || ! command -v ninja > /dev/null; then
    SDK_CMAKE="$(ls -d "${ANDROID_HOME:-/nonexistent}"/cmake/*/bin 2>/dev/null | sort -V | tail -1)"
    [ -n "$SDK_CMAKE" ] || die "cmake and ninja are not on PATH and the SDK has no cmake package (sdkmanager \"cmake;4.1.2\")"
    PATH="$SDK_CMAKE:$PATH"
fi
info "$(cmake --version | head -1), ninja $(ninja --version)"

# --- pinned upstream sources --------------------------------------------------

# name<TAB>version<TAB>url<TAB>sha256, one line per source, in build order.
SOURCES="$(python3 -I - "$REPO/sources.json" <<'EOF'
import json, sys
for s in json.load(open(sys.argv[1]))["sources"]:
    print("\t".join((s["name"], s["version"], s["url"], s["sha256"])))
EOF
)"
src_field() {  # src_field <name> <field 2..4>
    awk -F'\t' -v n="$1" -v f="$2" '$1 == n { print $f }' <<<"$SOURCES"
}
src_dir() { echo "$DL/$1-$(src_field "$1" 2)"; }  # the extracted tree
for required in zlib bzip2 xz zstd libarchive; do
    [ -n "$(src_field "$required" 2)" ] || die "no pinned source named '$required' in sources.json"
done
LIBARCHIVE_VERSION="$(src_field libarchive 2)"

step "Fetching pinned sources"
while IFS=$'\t' read -r name version url sha; do
    file="$DL/$(basename "$url")"
    if [ -f "$file" ] && [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" = "$sha" ]; then
        info "$name $version: cached"
    else
        info "$name $version: downloading"
        rm -f "$file"
        curl -fsSL -o "$file" "$url"
        have="$(shasum -a 256 "$file" | cut -d' ' -f1)"
        if [ "$have" != "$sha" ]; then
            rm -f "$file"
            die "$name $version: SHA-256 mismatch
  expected $sha
  got      $have"
        fi
    fi
    dir="$DL/$name-$version"
    if [ ! -d "$dir" ]; then
        tar -xf "$file" -C "$DL"
        [ -d "$dir" ] || die "$file did not extract to the expected $dir"
    fi
done <<<"$SOURCES"

# --- building -----------------------------------------------------------------

for abi in "${ABIS[@]}"; do
    BUILD="$REPO/android/build/$abi"
    PREFIX="$BUILD/deps"
    STAGE="$BUILD/stage"
    PACKAGE="libarchive-$LIBARCHIVE_VERSION-android-$abi"
    [ "$CLEAN" = 1 ] && rm -rf "$BUILD"
    mkdir -p "$PREFIX"

    # 16 KB pages: Google Play requires native libraries aligned for them
    # (NDK r28+ does this by default on arm64; stated so an older NDK fails the
    # check below instead of shipping a library Play rejects). PIC because the
    # static dependencies end up inside a shared library.
    COMMON=(
        -G Ninja
        -DCMAKE_BUILD_TYPE=Release
        "-DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake"
        "-DANDROID_ABI=$abi"
        "-DANDROID_PLATFORM=android-$API"
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON
        "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384"
        "-DCMAKE_INSTALL_PREFIX=$PREFIX"
    )
    cmake_build() {  # cmake_build <name> <source dir> [cmake args...]
        local name="$1" src="$2"
        shift 2
        step "$abi: building $name"
        cmake -S "$src" -B "$BUILD/$name" "${COMMON[@]}" "$@" > "$BUILD/$name.configure.log" \
            || { tail -30 "$BUILD/$name.configure.log"; die "cmake configure failed for $name ($abi)"; }
        cmake --build "$BUILD/$name" --target install > "$BUILD/$name.build.log" \
            || { tail -30 "$BUILD/$name.build.log"; die "cmake build failed for $name ($abi)"; }
    }

    mkdir -p "$BUILD"
    cmake_build zlib "$(src_dir zlib)" \
        -DZLIB_BUILD_SHARED=OFF -DZLIB_BUILD_STATIC=ON -DZLIB_BUILD_TESTING=OFF -DZLIB_INSTALL=ON
    cmake_build bzip2 "$REPO/cmake/bzip2" "-DBZIP2_SOURCE_DIR=$(src_dir bzip2)"
    cmake_build xz "$(src_dir xz)" \
        -DBUILD_SHARED_LIBS=OFF -DXZ_NLS=OFF -DXZ_DOC=OFF -DXZ_TOOL_XZ=OFF -DXZ_TOOL_XZDEC=OFF \
        -DXZ_TOOL_LZMADEC=OFF -DXZ_TOOL_LZMAINFO=OFF -DXZ_TOOL_SCRIPTS=OFF
    cmake_build zstd "$(src_dir zstd)/build/cmake" \
        -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=OFF \
        -DZSTD_BUILD_TESTS=OFF -DZSTD_BUILD_CONTRIB=OFF -DZSTD_LEGACY_SUPPORT=OFF

    # The NDK's toolchain file confines find_library() to its sysroot, which has
    # a libz.so of its own. So every dependency is named by file: a finder that
    # quietly took the sysroot's zlib would link the device's copy instead of
    # the pinned one, and nothing below would notice it but the NEEDED check.
    lib() {  # lib <candidate name...>: the first one installed into $PREFIX/lib
        local n
        for n in "$@"; do [ -f "$PREFIX/lib/$n" ] && { echo "$PREFIX/lib/$n"; return; }; done
        die "none of $* was installed into $PREFIX/lib"
    }
    INC="$PREFIX/include"
    cmake_build libarchive "$(src_dir libarchive)" \
        -DBUILD_SHARED_LIBS=ON \
        -DENABLE_ZLIB=ON "-DZLIB_LIBRARY=$(lib libz.a libzs.a)" "-DZLIB_INCLUDE_DIR=$INC" \
        -DENABLE_BZip2=ON "-DBZIP2_LIBRARIES=$(lib libbz2.a)" "-DBZIP2_INCLUDE_DIR=$INC" \
        -DENABLE_LZMA=ON "-DLIBLZMA_LIBRARY=$(lib liblzma.a)" "-DLIBLZMA_INCLUDE_DIR=$INC" \
        -DENABLE_ZSTD=ON "-DZSTD_LIBRARY=$(lib libzstd.a)" "-DZSTD_INCLUDE_DIR=$INC" \
        -DENABLE_ICONV=ON \
        -DENABLE_OPENSSL=OFF -DENABLE_MBEDTLS=OFF -DENABLE_NETTLE=OFF \
        -DENABLE_LIBXML2=OFF -DENABLE_EXPAT=OFF \
        -DENABLE_LZ4=OFF -DENABLE_LZO=OFF -DENABLE_LIBB2=OFF \
        -DENABLE_PCREPOSIX=OFF -DENABLE_PCRE2POSIX=OFF -DENABLE_ACL=OFF \
        -DENABLE_TAR=OFF -DENABLE_CPIO=OFF -DENABLE_CAT=OFF -DENABLE_UNZIP=OFF \
        -DENABLE_TEST=OFF -DENABLE_INSTALL=ON

    # --- verify ---------------------------------------------------------------
    #
    # A cross build cannot be loaded here, so the codec check reads the
    # literals archive_version_details() concatenates (" zlib/", ...) out of
    # the binary -- the same fallback the Windows build uses for a cross build.
    SO="$PREFIX/lib/libarchive.so"
    [ -f "$SO" ] || die "libarchive.so was not produced at $SO"
    step "$abi: verifying the built library"
    missing=()
    for codec in zlib liblzma bz2lib libzstd; do
        LC_ALL=C grep -aq " $codec/" "$SO" || missing+=("$codec")
    done
    [ ${#missing[@]} -eq 0 ] || die "the build is missing codecs XeFM needs: ${missing[*]}"
    info "all required codecs present: zlib liblzma bz2lib libzstd"

    # Only bionic's own libraries may be NEEDED; a compression library here
    # means a dependency escaped static linking (or the sysroot's libz won).
    needed="$("$LLVM/llvm-readelf" -d "$SO" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | tr '\n' ' ')"
    info "NEEDED: $needed"
    for n in $needed; do
        case "$n" in
            libc.so|libdl.so|libm.so|liblog.so) ;;
            *) die "libarchive.so needs $n, which is not part of Android" ;;
        esac
    done
    align="$("$LLVM/llvm-readelf" -lW "$SO" | awk '$1 == "LOAD" { print $NF }' | sort -u | tr '\n' ' ')"
    info "LOAD alignment: $align"
    for a in $align; do
        [ $((a)) -ge 16384 ] || die "a LOAD segment is aligned to $a, not 16 KB: Google Play will reject it"
    done

    # --- stage ----------------------------------------------------------------
    step "$abi: staging $PACKAGE"
    rm -rf "$STAGE"
    PKG="$STAGE/$PACKAGE"
    mkdir -p "$PKG/bin" "$PKG/licenses"
    "$LLVM/llvm-strip" --strip-unneeded -o "$PKG/bin/libarchive.so" "$SO"

    # The license text of everything statically linked travels with it, because
    # a consumer bundling the library has to redistribute these too.
    for spec in libarchive:COPYING zlib:LICENSE bzip2:LICENSE xz:COPYING xz:COPYING.0BSD \
                zstd:LICENSE zstd:COPYING; do
        name="${spec%%:*}" f="${spec#*:}"
        [ -f "$(src_dir "$name")/$f" ] && cp "$(src_dir "$name")/$f" "$PKG/licenses/$name-$f.txt"
    done

    {
        echo "libarchive for Android $abi (API $API and later), built for XeFM Pocket"
        echo
        echo "Built with NDK $NDK_VERSION. Statically linked, from these pinned upstream releases:"
        while IFS=$'\t' read -r name version url sha; do
            printf '  %-12s %-8s sha256 %s\n' "$name" "$version" "$sha"
        done <<<"$SOURCES"
        echo
        echo "No crypto library (so no AES zip) and no XML library (so no xar). It"
        echo "needs only bionic: $needed"
        echo
        echo "License text for every component is under licenses/."
    } > "$PKG/MANIFEST.txt"

    ZIP="$BUILD/$PACKAGE.zip"
    rm -f "$ZIP"
    (cd "$STAGE" && zip -qrX "$ZIP" "$PACKAGE")
    hash="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
    echo "$hash *$PACKAGE.zip" > "$ZIP.sha256"

    step "$abi: done"
    echo "  $ZIP"
    echo "  sha256 $hash"
done
