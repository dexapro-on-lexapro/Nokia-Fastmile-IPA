#!/bin/sh
# Run the module code on a simulated endpoint, without kernel headers or privileges.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^#include <linux\//d' kmod/aod_ipaseq.c > "$tmp/module.inc"
cc -std=gnu11 -I"$tmp" tests/ipaseq.c -o "$tmp/ipaseq"
"$tmp/ipaseq"
