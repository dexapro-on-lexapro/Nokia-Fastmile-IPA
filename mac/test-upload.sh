#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Run on an untagged LAN client. Use an HTTPS endpoint accepting 8 MiB POSTs.
set -eu
[ "$#" = 3 ] || { echo "usage: $0 <ssh-destination> <LAN IPv4> <https-upload-url>" >&2; exit 2; }
router=$1
lan=$2
url=$3
case "$router" in -*|'') exit 2 ;; esac
case "$lan" in *[!0-9.]*|'') exit 2 ;; esac
case "$url" in https://*) ;; *) echo "expected an HTTPS URL" >&2; exit 2 ;; esac

remote() {
  ssh -4 -T -b "$lan" -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
    "$router" sh /systemrw/offload/offload.sh upload "$@"
}

post() {
  # Require the full body, HTTP success and the expected source address.
  result=$(dd if=/dev/zero bs=1048576 count=8 2>/dev/null |
    curl -q -4 --interface "$lan" --noproxy '*' -fsS --max-time 60 \
      -o /dev/null -w '%{http_code} %{size_upload} %{local_ip} %{speed_upload}' \
      --data-binary @- "$url") || return 1
  echo "$result" | awk -v ip="$lan" '
    $1 ~ /^2[0-9][0-9]$/ && $2==8388608 && $3==ip {
      printf "8 MiB delivered at %.2f Mbit/s\n", $4*8/1e6; ok=1
    } END {exit !ok}'
}

echo "Measuring normal forwarding from $lan"
before=$(remote bytes)
post || { echo "Baseline POST failed, leaving the router unchanged." >&2; exit 1; }
after=$(remote bytes)
awk -v a="$before" -v b="$after" 'BEGIN {
  exit !(a~/^[0-9]+$/ && b~/^[0-9]+$/ && b-a>=8388608)
}' || { echo "Baseline did not traverse the router CPU. Check the client route." >&2; exit 1; }

remote trial "$lan"
trap 'remote off || echo "Could not contact the router. An unconfirmed trial expires in 120 seconds." >&2' EXIT
trap 'exit 1' HUP INT TERM
post || { echo "Trial POST failed, restoring CPU uploads." >&2; exit 1; }
remote confirm "$lan" 8388608
trap - EXIT HUP INT TERM
