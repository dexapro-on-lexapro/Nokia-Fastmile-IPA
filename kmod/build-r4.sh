#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Build aod_dbpump.ko for the AOD311NK R4 (Linux 5.4.281) in a throwaway Docker container.
#   usage: kmod/build-r4.sh /path/to/linux-5.4.281.tar.xz     (verify it against kernel.org sha256sums first)
# Output: kmod/r4/aod_dbpump.ko  (copy it to router/aod_dbpump.ko to ship it)
#
# - kernel config: kmod/r4/config-5.4.281 (= /proc/config.gz of the R4 unit). The device kernel is built
#   with clang 10; a GCC cross build is fine for this module (no MODVERSIONS, signature not enforced).
#   MODULE_SIG is turned off here only so modules_prepare doesn't look for Qualcomm's signing key;
#   vermagic does not include it.
# - struct module: R4's own r8168_ioss.ko has the same layout as R1 (size 0x240, init@0xf4, exit@0x200),
#   so fix_this_module.sh is used unchanged.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
TAR=${1:?path to linux-5.4.281.tar.xz}
TAR=$(cd "$(dirname "$TAR")" && pwd)/$(basename "$TAR")
mkdir -p "$HERE/r4"
docker run --rm -v "$HERE":/kmod -v "$TAR":/src/linux.tar.xz:ro debian:bookworm sh -euc '
  apt-get update -qq >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    gcc-arm-linux-gnueabihf make bc bison flex libssl-dev libelf-dev xz-utils gcc libc6-dev >/dev/null
  mkdir /k && tar -xf /src/linux.tar.xz -C /k --strip-components=1
  cp /kmod/r4/config-5.4.281 /k/.config
  cd /k
  export ARCH=arm CROSS_COMPILE=arm-linux-gnueabihf-
  scripts/config --disable MODULE_SIG --disable MODULE_SIG_ALL --set-str MODULE_SIG_KEY "" \
                 --set-str SYSTEM_TRUSTED_KEYS "" --disable LOCALVERSION_AUTO
  make olddefconfig >/dev/null
  make -s modules_prepare
  echo "kernelrelease: $(make -s kernelrelease)"
  mkdir /w && cp /kmod/aod_dbpump.c /kmod/Kbuild /kmod/fix_this_module.sh /w/
  make -s M=/w modules
  KBUILD_TREE=/k sh /w/fix_this_module.sh /w aod_dbpump
  cp /w/aod_dbpump.ko /kmod/r4/aod_dbpump.ko
'
ls -l "$HERE/r4/aod_dbpump.ko"
