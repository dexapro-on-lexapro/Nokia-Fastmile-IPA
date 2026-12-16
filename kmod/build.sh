#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Build aod_dbpump.ko and aod_ipaseq.ko for the AOD311NK R1 or R4 in a throwaway Docker container.
#   usage: kmod/build.sh r1 /path/to/linux-5.4.265.tar.xz     (verify it against kernel.org sha256sums first)
# Output: kmod/<revision>/{aod_dbpump,aod_ipaseq}.ko. Pack R1 with python3 kmod/pack-r1.py.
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
  r4) KV=5.4.281 ;;
  *) echo "usage: $0 r1|r4 linux-5.4.x.tar.xz" >&2; exit 2 ;;
esac
REV=$1
TAR=${2:?path to kernel tarball}
TAR=$(cd "$(dirname "$TAR")" && pwd)/$(basename "$TAR")

docker run --rm -e REV="$REV" -e KV="$KV" -v "$HERE":/kmod -v "$TAR":/src/linux.tar.xz:ro debian:bookworm sh -euc '
  apt-get update -qq >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    gcc-arm-linux-gnueabihf make bc bison flex libssl-dev libelf-dev xz-utils gcc libc6-dev >/dev/null
  mkdir /k && tar -xf /src/linux.tar.xz -C /k --strip-components=1
  cp /kmod/$REV/config-$KV /k/.config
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
    KBUILD_TREE=/k sh /w/fix_this_module.sh /w $m
    if [ "$REV" = r1 ]; then arm-linux-gnueabihf-strip --strip-debug /w/$m.ko; fi
    cp /w/$m.ko /kmod/$REV/$m.ko
  done
'
ls -l "$HERE/$REV/aod_dbpump.ko" "$HERE/$REV/aod_ipaseq.ko"
