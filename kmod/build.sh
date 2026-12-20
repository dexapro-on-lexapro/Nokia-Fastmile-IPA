#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Build AOD311NK modules in a throwaway Docker container.
#   usage: kmod/build.sh r1 /path/to/linux-5.4.265.tar.xz     (verify it against kernel.org sha256sums first)
# Output: kmod/<revision>/aod_ipaseq.ko. The installer never uses a pump on R7.
#
# - kernel config: kmod/<revision>/config-<kernel> from the corresponding device. The device kernel is built
#   with clang 10; a GCC cross build is fine for this module (no MODVERSIONS, signature not enforced).
#   MODULE_SIG is turned off here only so modules_prepare doesn't look for Qualcomm's signing key;
#   vermagic does not include it.
# - struct module: R4's own r8168_ioss.ko has the same layout as R1 (size 0x240, init@0xf4, exit@0x200),
#   so fix_this_module.sh is used unchanged.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
case "${1:-}" in
  r1) KV=5.4.265 ;;
  r3) KV=5.4.268 ;;
  r4) KV=5.4.281 ;;
  r7) KV=5.4.289 ;;
  *) echo "usage: $0 r1|r3|r4|r7 linux-5.4.x.tar.xz" >&2; exit 2 ;;
esac
REV=$1
TAR=${2:?path to kernel tarball}
TAR=$(cd "$(dirname "$TAR")" && pwd)/$(basename "$TAR")
[ -f "$TAR" ] && [ "${TAR##*/}" = "linux-$KV.tar.xz" ] || { echo "expected linux-$KV.tar.xz" >&2; exit 1; }
CFG=$REV/config-$KV
# No vendor R7 config in this checkout. Use the closest SDX65 config as a
# seed for 5.4.289, subject to the installer's stock module ABI check.
if [ "$REV" = r7 ] && [ ! -f "$HERE/$CFG" ]; then
  CFG=r4/config-5.4.281
  echo "R7: using R4 configuration seed; verify stock module layout on the unit" >&2
fi
[ -f "$HERE/$CFG" ] || { echo "missing kmod/$CFG" >&2; exit 1; }
mkdir -p "$HERE/$REV"

docker run --rm -e CFG="$CFG" -e REV="$REV" -e KV="$KV" -v "$HERE":/kmod -v "$TAR":/src/linux.tar.xz:ro debian:bookworm sh -euc '
  apt-get update -qq >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    gcc-arm-linux-gnueabihf make bc bison flex libssl-dev libelf-dev xz-utils gcc libc6-dev >/dev/null
  mkdir /k && tar -xf /src/linux.tar.xz -C /k --strip-components=1
  cp /kmod/$CFG /k/.config
  cd /k
  export ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-
  scripts/config --disable MODULE_SIG --disable MODULE_SIG_ALL --set-str MODULE_SIG_KEY "" \
                 --set-str SYSTEM_TRUSTED_KEYS "" --disable LOCALVERSION_AUTO
  make olddefconfig >/dev/null
  make -s modules_prepare
  [ "$(make -s kernelrelease)" = "$KV" ] || { echo "wrong kernel release"; exit 1; }
  mkdir /w && cp /kmod/aod_dbpump.c /kmod/aod_ipaseq.c /kmod/Kbuild /kmod/fix_this_module.sh /w/
  # aod_ipaseq uses ipa3_{inc,dec}_client_* (exported by the built-in IPA driver, not in vanilla)
  KBUILD_MODPOST_WARN=1 make -s M=/w modules
  for m in aod_dbpump aod_ipaseq; do
    if [ "$REV" = r7 ] && [ "$m" = aod_dbpump ]; then continue; fi
    KBUILD_TREE=/k sh /w/fix_this_module.sh /w $m
    arm-linux-gnueabihf-strip --strip-debug /w/$m.ko
    cp /w/$m.ko /kmod/$REV/$m.ko
  done
'
ls -l "$HERE/$REV/aod_ipaseq.ko"
