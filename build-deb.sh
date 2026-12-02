#!/usr/bin/env bash
# =============================================================================
# build-deb.sh - build a Debian package (.deb) of the davs2 AVS2 decoder
#
# Target  : Orange Pi 6 Plus - CIX P1 CD8180 (Cortex-A720 + Cortex-A520,
#           Armv9.2-A), Ubuntu 26.04 LTS arm64, kernel 7.x
# Works   : natively on the board (recommended) or cross-compiled from an
#           x86_64 Ubuntu/Debian host (g++-aarch64-linux-gnu).
#
# Usage   : ./build-deb.sh [options]
#   -a, --arch ARCH       Debian host architecture        (default: native, e.g. arm64)
#   -c, --cpu CPU         -mcpu value, "native" or "generic" (default: cortex-a720)
#   -o, --output DIR      where to write the .deb          (default: ./dist)
#   -r, --revision N      Debian revision                  (default: 1)
#   -j, --jobs N          parallel make jobs               (default: nproc)
#       --no-lto          do not use link-time optimisation
#       --no-test         skip the bit-exactness regression test
#       --keep            keep the temporary build directory
#   -h, --help
#
# Environment: CXX (C++ compiler), DEBFULLNAME / DEBEMAIL (maintainer field),
#              SOURCE_DATE_EPOCH (reproducible builds).
#
# Result  : dist/davs2_<version>_<arch>.deb containing
#           /usr/bin/davs2, /usr/lib/<multiarch>/libdavs2.so.16 (+ .so, .a),
#           /usr/include/davs2.h, davs2_config.h, the pkg-config file and the
#           documentation. It replaces the distribution packages libdavs2-16 /
#           libdavs2-dev (same SONAME and API), so FFmpeg built with
#           --enable-libdavs2 uses this library.
# Install : sudo apt install ./dist/davs2_<version>_arm64.deb
# =============================================================================
set -euo pipefail

# ----------------------------------------------------------------------------
# defaults & arguments
# ----------------------------------------------------------------------------
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST_ARCH=""
CPU="cortex-a720"
OUT_DIR="$SRC_DIR/dist"
DEB_REVISION="1"
JOBS="$(nproc 2>/dev/null || echo 4)"
USE_LTO=1
RUN_TEST=1
KEEP=0

usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die()   { echo "build-deb.sh: error: $*" >&2; exit 1; }
info()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        -a|--arch)      HOST_ARCH="${2:?}"; shift 2 ;;
        -c|--cpu)       CPU="${2:?}"; shift 2 ;;
        -o|--output)    OUT_DIR="${2:?}"; shift 2 ;;
        -r|--revision)  DEB_REVISION="${2:?}"; shift 2 ;;
        -j|--jobs)      JOBS="${2:?}"; shift 2 ;;
        --no-lto)       USE_LTO=0; shift ;;
        --no-test)      RUN_TEST=0; shift ;;
        --keep)         KEEP=1; shift ;;
        -h|--help)      usage 0 ;;
        *)              echo "unknown option: $1" >&2; usage 1 ;;
    esac
done

# ----------------------------------------------------------------------------
# tools & architecture
# ----------------------------------------------------------------------------
for t in dpkg-deb dpkg-architecture dpkg-buildflags make gzip md5sum find install; do
    command -v "$t" >/dev/null 2>&1 || die "'$t' not found (sudo apt install build-essential dpkg-dev)"
done

BUILD_ARCH="$(dpkg-architecture -qDEB_BUILD_ARCH)"
[ -n "$HOST_ARCH" ] || HOST_ARCH="$BUILD_ARCH"
MULTIARCH="$(dpkg-architecture -a"$HOST_ARCH" -qDEB_HOST_MULTIARCH 2>/dev/null)"
GNU_TYPE="$(dpkg-architecture -a"$HOST_ARCH" -qDEB_HOST_GNU_TYPE 2>/dev/null)"
[ -n "$MULTIARCH" ] || die "unknown Debian architecture '$HOST_ARCH'"

# davs2 is C++ (.cc sources): the configure script calls the compiler "CC"
CROSS=0
if [ "$HOST_ARCH" != "$BUILD_ARCH" ]; then
    CROSS=1
    CXX="${CXX:-${GNU_TYPE}-g++}"
    PKG_HINT="g++-$GNU_TYPE"
else
    CXX="${CXX:-g++}"
    PKG_HINT="build-essential"
fi
command -v "$CXX" >/dev/null 2>&1 || die "compiler '$CXX' not found (sudo apt install $PKG_HINT)"

# LTO-aware archiver matching the compiler (aarch64-linux-gnu-g++-14 -> ...-gcc-ar-14)
CXX_DIR="$(dirname "$(command -v "$CXX")")"
CXX_BASE="$(basename "$CXX")"
if [[ "$CXX_BASE" == *g++* ]]; then
    GCC_AR="${CXX_BASE/g++/gcc-ar}"
    GCC_RANLIB="${CXX_BASE/g++/gcc-ranlib}"
    command -v "$GCC_AR"     >/dev/null 2>&1 && export AR="$CXX_DIR/$GCC_AR"
    command -v "$GCC_RANLIB" >/dev/null 2>&1 && export RANLIB="$CXX_DIR/$GCC_RANLIB"
fi
if [ "$CROSS" = 1 ]; then
    export STRIP="${STRIP:-${GNU_TYPE}-strip}"
    OBJDUMP="${GNU_TYPE}-objdump"
    READELF="${GNU_TYPE}-readelf"
else
    export STRIP="${STRIP:-strip}"
    OBJDUMP="objdump"
    READELF="readelf"
fi
command -v "$STRIP" >/dev/null 2>&1 || die "'$STRIP' not found (install binutils for $GNU_TYPE)"

# ----------------------------------------------------------------------------
# CPU tuning (Armv9.2 Cortex-A720/A520 big.LITTLE on the CIX CD8180)
# ----------------------------------------------------------------------------
cxx_accepts() { echo 'int main(void){return 0;}' | "$CXX" -x c++ - -o /dev/null "$@" >/dev/null 2>&1; }

CPU_FLAGS=""
case "$HOST_ARCH" in
    arm64)
        case "$CPU" in
            generic) CPU_FLAGS="-march=armv8-a -mtune=generic" ;;
            native)  [ "$CROSS" = 0 ] || die "--cpu native is only possible for native builds"
                     CPU_FLAGS="-mcpu=native" ;;
            *)       CPU_FLAGS="-mcpu=$CPU" ;;
        esac
        # GCC 13 does not know cortex-a720 (GCC >= 14 / clang >= 18 do)
        if ! cxx_accepts $CPU_FLAGS; then
            info "compiler does not support '$CPU_FLAGS', trying Armv9-A"
            CPU_FLAGS="-march=armv9-a -mtune=cortex-a710"
            if ! cxx_accepts $CPU_FLAGS; then
                info "falling back to Armv8.2-A"
                CPU_FLAGS="-march=armv8.2-a+fp16+dotprod -mtune=cortex-a76"
                cxx_accepts $CPU_FLAGS || CPU_FLAGS=""
            fi
        fi
        ;;
    armhf)
        # 32-bit userland on the same SoC (Armv8-A AArch32 + NEON)
        [ "$CPU" = "cortex-a720" ] && CPU="generic"
        [ "$CPU" = "generic" ] && CPU_FLAGS="" || CPU_FLAGS="-mcpu=$CPU"
        ;;
    *)
        [ "$CPU" = "cortex-a720" ] && CPU="generic"
        [ "$CPU" = "generic" ] && CPU_FLAGS="" || CPU_FLAGS="-mcpu=$CPU"
        ;;
esac

# ----------------------------------------------------------------------------
# Debian hardening flags (minus optimisation/frame-pointer options: the
# decoder is built at -O3 by its configure script). On arm64 they include
# -mbranch-protection=standard (BTI + PAC on the Armv9.2 cores).
# ----------------------------------------------------------------------------
if [ "$USE_LTO" = 1 ]; then
    export DEB_BUILD_MAINT_OPTIONS="hardening=+all"
else
    export DEB_BUILD_MAINT_OPTIONS="hardening=+all optimize=-lto"
fi
filter_flags() {
    local out="" f
    for f in $1; do
        case "$f" in
            -O0|-O1|-O2|-O3|-Os|-g|-fno-omit-frame-pointer|-mno-omit-leaf-frame-pointer) ;;
            *) out="$out $f" ;;
        esac
    done
    echo "$out"
}
DEB_CXXFLAGS="$(DEB_HOST_ARCH="$HOST_ARCH" dpkg-buildflags --get CXXFLAGS)"
DEB_CPPFLAGS="$(DEB_HOST_ARCH="$HOST_ARCH" dpkg-buildflags --get CPPFLAGS)"
DEB_LDFLAGS="$(DEB_HOST_ARCH="$HOST_ARCH" dpkg-buildflags --get LDFLAGS)"
EXTRA_CFLAGS="$(filter_flags "$DEB_CPPFLAGS $DEB_CXXFLAGS") $CPU_FLAGS"
EXTRA_LDFLAGS="$(filter_flags "$DEB_LDFLAGS")"
# LTO needs the optimisation level and the CPU flags at link time as well
if [[ "$EXTRA_CFLAGS" == *-flto* ]]; then
    EXTRA_LDFLAGS="$EXTRA_LDFLAGS -O3 $CPU_FLAGS"
fi

# ----------------------------------------------------------------------------
# version
# ----------------------------------------------------------------------------
API="$(grep '#define DAVS2_BUILD' "$SRC_DIR/source/davs2.h" | sed 's/^.* \([1-9][0-9]*\).*$/\1/')"
[ -n "$API" ] || die "cannot read DAVS2_BUILD from source/davs2.h"
VER_BUILD=0; VER_SHA=""
if command -v git >/dev/null 2>&1 && git -C "$SRC_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    VER_BUILD="$(git -C "$SRC_DIR" rev-list --count HEAD 2>/dev/null || echo 0)"
    VER_SHA="$(git -C "$SRC_DIR" rev-parse --short=8 HEAD 2>/dev/null || true)"
    : "${SOURCE_DATE_EPOCH:=$(git -C "$SRC_DIR" log -1 --format=%ct 2>/dev/null || date +%s)}"
fi
: "${SOURCE_DATE_EPOCH:=$(date +%s)}"
export SOURCE_DATE_EPOCH
export DAVS2_VER_BUILD="$VER_BUILD"                  # read by version.sh
export DAVS2_VER_SHA="${VER_SHA:-not-in-git-tree}"
UPSTREAM_VERSION="$((API / 10)).$((API % 10)).${VER_BUILD}${VER_SHA:++git$VER_SHA}"
PKG_VERSION="${UPSTREAM_VERSION}-${DEB_REVISION}"
PKG_NAME="davs2"
MAINTAINER="${DEBFULLNAME:-davs2 packager} <${DEBEMAIL:-root@localhost}>"

info "davs2 $PKG_VERSION for $HOST_ARCH ($MULTIARCH)  CXX=$CXX  CPU='$CPU_FLAGS'  cross=$CROSS"

# ----------------------------------------------------------------------------
# build in a private copy of the tree (configure builds in-tree)
# ----------------------------------------------------------------------------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/davs2-deb.XXXXXX")"
cleanup() { if [ "$KEEP" = 1 ]; then echo "build dir kept: $WORK"; else rm -rf "$WORK"; fi; }
trap cleanup EXIT

mkdir -p "$WORK/src"
( cd "$SRC_DIR" && tar --exclude=./.git --exclude=./dist -cf - . ) | tar -C "$WORK/src" -xf -
# start from a clean configuration even if the tree was configured before
rm -f "$WORK"/src/build/linux/{config.h,config.mak,config.log,davs2_config.h,davs2.pc,.depend}
rm -f "$WORK"/src/source/version.h

# reproducible builds: __FILE__ (log messages) must not embed the random
# temporary build directory
EXTRA_CFLAGS="$EXTRA_CFLAGS -ffile-prefix-map=$WORK/src=."

CONF_ARGS=(
    --prefix=/usr
    --libdir="/usr/lib/$MULTIARCH"
    --enable-shared
    --enable-pic
    "--extra-cflags=$EXTRA_CFLAGS"
    "--extra-ldflags=$EXTRA_LDFLAGS"
)
[ "$CROSS" = 1 ] && CONF_ARGS+=(--host="$GNU_TYPE" --cross-prefix="${GNU_TYPE}-")

info "configure ${CONF_ARGS[*]}"
( cd "$WORK/src/build/linux" && CC="$CXX" ./configure "${CONF_ARGS[@]}" ) | tee "$WORK/configure.out"
grep -q '^thread: *posix' "$WORK/configure.out" || die "POSIX threads not detected, see $WORK/src/build/linux/config.log"

info "make -j$JOBS"
make -C "$WORK/src/build/linux" -j"$JOBS"

# ----------------------------------------------------------------------------
# regression test: bit-exact decoding of the reference streams with 1..12
# threads (native, or through qemu-user for cross builds)
# ----------------------------------------------------------------------------
RUNNER=""
if [ "$RUN_TEST" = 1 ] && [ "$CROSS" = 1 ]; then
    QEMU="qemu-$(dpkg-architecture -a"$HOST_ARCH" -qDEB_HOST_GNU_CPU 2>/dev/null)-static"
    if command -v "$QEMU" >/dev/null 2>&1 && [ -d "/usr/$GNU_TYPE" ]; then
        RUNNER="$QEMU -L /usr/$GNU_TYPE -cpu max"
    else
        RUN_TEST=0; info "no $QEMU: regression test skipped"
    fi
fi
if [ "$RUN_TEST" = 1 ]; then
    info "regression test (bit-exactness, 1 to 12 threads)"
    RUNNER="$RUNNER" "$WORK/src/tests/run-tests.sh" "$WORK/src/build/linux/davs2" 2 \
        || die "regression test failed: the decoder output is not bit-exact"
fi

# ----------------------------------------------------------------------------
# staging tree
# ----------------------------------------------------------------------------
PKG="$WORK/pkg"
LIBDIR="$PKG/usr/lib/$MULTIARCH"
make -C "$WORK/src/build/linux" install DESTDIR="$PKG" >/dev/null
[ -f "$LIBDIR/libdavs2.so.$API" ] || die "libdavs2.so.$API was not installed"

# strip (keep the dynamic symbol table of the library and the
# .note.gnu.property section that carries the BTI/PAC marking on arm64)
"$STRIP" --strip-unneeded --remove-section=.comment "$PKG/usr/bin/davs2"
"$STRIP" --strip-unneeded --remove-section=.comment "$LIBDIR/libdavs2.so.$API"
# static library: drop debug info and the compiler-specific LTO byte-code
"$STRIP" --strip-debug --wildcard --remove-section='.gnu.lto_*' --remove-section='.gnu.debuglto_*' \
    "$LIBDIR/libdavs2.a"
chmod 0644 "$LIBDIR/libdavs2.so.$API" "$LIBDIR/libdavs2.a"
chmod 0755 "$PKG/usr/bin/davs2"

# documentation
DOC="$PKG/usr/share/doc/$PKG_NAME"
install -d "$DOC"
install -m 0644 "$SRC_DIR/README.md" "$DOC/README.md"
[ -f "$SRC_DIR/README.zh.md" ] && install -m 0644 "$SRC_DIR/README.zh.md" "$DOC/README.zh.md"

cat > "$DOC/copyright" <<EOF
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: davs2
Source: https://github.com/pkuvcl/davs2

Files: *
Copyright: 2018~ VCL, NELVT, Peking University
License: GPL-2+
 This program is free software; you can redistribute it and/or modify
 it under the terms of the GNU General Public License as published by
 the Free Software Foundation; either version 2 of the License, or
 (at your option) any later version.
 .
 On Debian systems, the complete text of the GNU General Public License
 version 2 can be found in "/usr/share/common-licenses/GPL-2".
EOF

CHANGE_DATE="$(LC_ALL=C date -u -R -d "@$SOURCE_DATE_EPOCH")"
cat > "$WORK/changelog" <<EOF
$PKG_NAME ($PKG_VERSION) unstable; urgency=medium

  * Build for $HOST_ARCH (CPU flags: ${CPU_FLAGS:-default}).
  * AArch64/ARM: build fixed (no phantom NEON assembly), auto-vectorization
    enabled (Advanced SIMD / SVE2), CPU count fixed on ARMv7.
  * Thread safety: AEC context tables and primitive tables initialized
    once before use, release/acquire publication of the decoding progress
    (weakly-ordered ARM CPUs), stale row progress of re-used frames,
    thread-pool and DPB data races fixed.
  * Robustness: corrupted streams no longer crash, hang or abort the host
    process (wild IDCT pointer, ALF heap overflow, unbounded Exp-Golomb
    codes, out-of-range QP, lost pictures, release builds with NDEBUG).

 -- $MAINTAINER  $CHANGE_DATE
EOF
gzip -9n < "$WORK/changelog" > "$DOC/changelog.Debian.gz"
chmod 0644 "$DOC"/*

# ----------------------------------------------------------------------------
# dependencies
# ----------------------------------------------------------------------------
DEPENDS=""
if [ "$CROSS" = 0 ] && command -v dpkg-shlibdeps >/dev/null 2>&1; then
    mkdir -p "$WORK/shlib/debian"
    printf 'Source: %s\n\nPackage: %s\nArchitecture: any\n' "$PKG_NAME" "$PKG_NAME" > "$WORK/shlib/debian/control"
    DEPENDS="$(cd "$WORK/shlib" && dpkg-shlibdeps -O -l"$LIBDIR" \
               "$PKG/usr/bin/davs2" "$LIBDIR/libdavs2.so.$API" 2>/dev/null \
               | sed -n 's/^shlibs:Depends=//p')" || DEPENDS=""
fi
if [ -z "$DEPENDS" ]; then
    # fallback (cross build): libraries from DT_NEEDED, glibc version from
    # the highest GLIBC symbol version referenced
    GLIBC_MIN="$("$OBJDUMP" -T "$PKG/usr/bin/davs2" "$LIBDIR/libdavs2.so.$API" 2>/dev/null \
                 | grep -o 'GLIBC_[0-9][0-9.]*' | sed 's/GLIBC_//' | sort -Vu | tail -1)"
    DEPENDS="libc6 (>= ${GLIBC_MIN:-2.34})"
    NEEDED="$("$READELF" -d "$PKG/usr/bin/davs2" "$LIBDIR/libdavs2.so.$API" 2>/dev/null | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | sort -u)"
    echo "$NEEDED" | grep -q '^libstdc++\.so\.6$' && DEPENDS="$DEPENDS, libstdc++6"
    echo "$NEEDED" | grep -q '^libgcc_s\.so\.1$'   && DEPENDS="$DEPENDS, libgcc-s1"
fi

# ----------------------------------------------------------------------------
# DEBIAN control area
# ----------------------------------------------------------------------------
install -d -m 0755 "$PKG/DEBIAN"
INSTALLED_SIZE="$(du -sk --exclude=DEBIAN "$PKG" | cut -f1)"
cat > "$PKG/DEBIAN/control" <<EOF
Package: $PKG_NAME
Version: $PKG_VERSION
Architecture: $HOST_ARCH
Maintainer: $MAINTAINER
Installed-Size: $INSTALLED_SIZE
Depends: $DEPENDS
Provides: libdavs2-$API (= $PKG_VERSION), libdavs2-dev (= $PKG_VERSION)
Conflicts: libdavs2-$API, libdavs2-dev
Replaces: libdavs2-$API, libdavs2-dev
Section: video
Priority: optional
Homepage: https://github.com/pkuvcl/davs2
Description: AVS2 (IEEE 1857.4) video decoder - tool, library and headers
 davs2 is an open-source decoder of the AVS2-P2/IEEE 1857.4 video coding
 standard. This package contains the command-line decoder, the shared and
 static libdavs2 library, the development headers and the pkg-config file.
 .
 Built for $HOST_ARCH with "${CPU_FLAGS:-default}" (CIX P1 CD8180 /
 Orange Pi 6 Plus: Cortex-A720 + Cortex-A520, Armv9.2-A).
EOF
# run ldconfig after (un)installation of the shared library
echo "activate-noawait ldconfig" > "$PKG/DEBIAN/triggers"
# shared library dependency information for packages linking with libdavs2
echo "libdavs2 $API $PKG_NAME (>= $UPSTREAM_VERSION)" > "$PKG/DEBIAN/shlibs"
( cd "$PKG" && find . -path ./DEBIAN -prune -o -type f -print0 | sort -z \
    | xargs -0 md5sum | sed 's| \./| |' > DEBIAN/md5sums )
chmod 0644 "$PKG/DEBIAN/control" "$PKG/DEBIAN/triggers" "$PKG/DEBIAN/shlibs" "$PKG/DEBIAN/md5sums"

# normalise permissions and timestamps (reproducible)
find "$PKG" -type d -exec chmod 0755 {} +
find "$PKG" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +

# ----------------------------------------------------------------------------
# build the .deb
# ----------------------------------------------------------------------------
mkdir -p "$OUT_DIR"
DEB="$OUT_DIR/${PKG_NAME}_${PKG_VERSION}_${HOST_ARCH}.deb"
dpkg-deb --root-owner-group -Zxz --build "$PKG" "$DEB" >/dev/null
info "package: $DEB"
dpkg-deb --info "$DEB" | sed -n '/Package:/,/Description:/p'
dpkg-deb --contents "$DEB" | awk '{print $1, $6, $7, $8}'
echo
echo "Install with:   sudo apt install $DEB"
echo "Keep it (no replacement by the distribution libdavs2): sudo apt-mark hold $PKG_NAME"
echo "Remove with:    sudo apt remove $PKG_NAME"
