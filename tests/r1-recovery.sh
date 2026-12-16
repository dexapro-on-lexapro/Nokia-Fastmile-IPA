#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
sed -n '/^recover_clients() {/,/^auto() {/p' legacy/r1-upload-auto.sh | sed '$d' > "$temp/functions"
. "$temp/functions"
R=$temp
LAN_IF=bridge0
mock_time=1000
mock_routes=
mock_pairs='aa:bb:cc:dd:ee:ff 192.168.0.9'
mock_port=eth0
log() { :; }
ul_ready() { return 0; }
ipacm_routes() { [ "${unreadable:-0}" = 0 ] || return 1; printf '%s\n' "$mock_routes"; }
clients() { printf '%s\n' "$mock_pairs"; }
uptime_s() { echo "$mock_time"; }
bridge() {
  case "$1" in
    fdb) case "$2" in
      show) echo "aa:bb:cc:dd:ee:ff dev $mock_port master bridge0";;
      del) echo fdb >> "$temp/actions";;
    esac;;
  esac
}
ip() { echo neigh >> "$temp/actions"; }
ping() { echo ping >> "$temp/actions"; }
recover_clients
[ "$(cat "$temp/actions" | tr '\n' ' ')" = "fdb neigh ping " ]
recover_clients
[ "$(wc -l < "$temp/actions")" -eq 3 ]
mock_time=1061; mock_pairs='aa:bb:cc:dd:ee:ff 192.168.0.9
aa:bb:cc:dd:ee:ff 192.168.0.10'
recover_clients
[ "$(wc -l < "$temp/actions")" -eq 3 ]
mock_pairs='aa:bb:cc:dd:ee:ff 192.168.0.9'
mock_port=eth0.1999
recover_clients
[ "$(wc -l < "$temp/actions")" -eq 3 ]
mock_port=eth0; mock_routes=192.168.0.9
recover_clients
[ "$(wc -l < "$temp/actions")" -eq 3 ]
mock_routes=; unreadable=1
recover_clients
[ "$(wc -l < "$temp/actions")" -eq 3 ]
unreadable=0
recover_clients
mock_time=1122; recover_clients
mock_time=1183; recover_clients
[ "$(wc -l < "$temp/actions")" -eq 12 ]
mock_time=1244; recover_clients
[ "$(wc -l < "$temp/actions")" -eq 12 ]
mock_time=1662; recover_clients
[ "$(wc -l < "$temp/actions")" -eq 15 ]
echo "Recovery limits, route presence, unreadable state and tagged or ambiguous clients passed"
