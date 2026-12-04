#!/bin/sh
# IPACM v4 modem-UL re-trigger experiment (see docs): remove eth0's v4 addr, re-seat eth0 in bridge0
# (fresh IPACM LAN instance; gre_up restores QmapID=1), then re-add the v4 addr -> v4 UL install with mux 1.
exec > /tmp/retrig.log 2>&1
A=169.254.51.1
log() { echo "$(date '+%T') $*"; }
ip -4 addr show dev eth0 | grep -q "$A/24" || { log "ABORT: $A/24 not on eth0"; exit 1; }
log "del $A"; ip addr del $A/24 dev eth0
sleep 1
log "re-seat eth0 in bridge0"; ip link set eth0 nomaster; ip link set eth0 master bridge0; bridge link set dev eth0 isolated on
sleep 15
log "add $A"; ip addr add $A/24 brd 169.254.51.255 dev eth0
sleep 6
ip -4 addr show dev eth0 | grep inet
log "master=$(basename $(readlink /sys/class/net/eth0/master)) done"
