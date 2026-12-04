#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Return the AOD311NK (R4) to its stock LAN state. Idempotent; safe from any state:
#   pump off + unloaded, switch regs stock, isolation off, eth0 back in br_gre,
#   eth0.1999 in bridge0, ip_forward back to its stock value, NAT reply rule removed.
# Stock values come from /run/offload/*.stock (saved by apply-offload.sh before it changed them);
# without them the LAN-port bits are flipped back (see apply-offload.sh step 4) and ip_forward -> 0.
R=/run/offload
log() { echo "$(date '+%F %T') revert: $*"; }
master() { m=$(readlink /sys/class/net/$1/master 2>/dev/null); echo "${m##*/}"; }
reg() { timeout 10 /usr/sbin/switch reg r $1 2>/dev/null | tail -1 | grep -oE "0x[0-9a-f]+$"; }

D=/systemrw/offload
LAN_PORTS=$(cat $D/LAN_PORTS 2>/dev/null); LAN_PORTS=${LAN_PORTS:-1 2}
mkdir -p $R; exec 9> $R/lock; flock -w 60 9 || { log "ABORT: lock busy"; exit 1; }
[ -d /sys/module/aod_dbpump ] && echo N > /sys/module/aod_dbpump/parameters/enable
# uplink first: rmmod restores ep 8's stock (EoGRE) sequencer, i.e. uplink goes back to the CPU path
grep -q "^aod_ipaseq " /proc/modules && rmmod aod_ipaseq

# switch: restore every register apply-offload.sh saved; without saved values, flip the bits back
if ls $R/sw-*.stock >/dev/null 2>&1; then
  for f in $R/sw-*.stock; do a=${f##*/sw-}; a=${a%.stock}; /usr/sbin/switch reg w $a $(($(cat $f))) >/dev/null 2>&1; done
else
  m=0; for p in $LAN_PORTS; do m=$((m | (1 << (2 * p)))); done
  r=$(reg 1962); [ -n "$r" ] && /usr/sbin/switch reg w 1962 $((r | m)) >/dev/null 2>&1
  for p in $LAN_PORTS; do
    a=$((0x0e + 0x20 * p)); r=$(reg $a); [ -n "$r" ] && /usr/sbin/switch reg w $a $((r & ~0x10)) >/dev/null 2>&1
  done
fi

bridge link set dev eth0 isolated off 2>/dev/null
bridge link set dev eth0.1999 isolated off 2>/dev/null
if [ "$(master eth0)" != br_gre ]; then
  ip link set eth0 nomaster 2>/dev/null
  ip link set eth0 master br_gre
fi
[ "$(master eth0.1999)" = bridge0 ] || ip link set eth0.1999 master bridge0
ip link set eth0 up; ip link set eth0.1999 up
[ -n "$CLIENT_MAC" ] && bridge fdb del "$CLIENT_MAC" dev eth0 master 2>/dev/null
grep -q "^aod_dbpump " /proc/modules && rmmod aod_dbpump
while ebtables -t nat -D PREROUTING -i eth0 -j OFFLOAD_UNTAG 2>/dev/null; do :; done
ebtables -t nat -F OFFLOAD_UNTAG 2>/dev/null; ebtables -t nat -X OFFLOAD_UNTAG 2>/dev/null
for W in $(cat $R/wan 2>/dev/null) rmnet_data0; do
  while iptables -w -D FORWARD -i $W -o bridge0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
  while iptables -w -D FORWARD -s 192.168.0.0/24 -i bridge0 -o $W -j ACCEPT 2>/dev/null; do :; done
  while iptables -w -t nat -D POSTROUTING -s 192.168.0.0/24 -o $W -j MASQUERADE --random 2>/dev/null; do :; done
done
rm -f $R/wan
F=0; [ -f $R/ip_forward.stock ] && F=$(cat $R/ip_forward.stock)
echo $F > /proc/sys/net/ipv4/ip_forward
rm -f $R/sw-*.stock $R/ip_forward.stock
log "done: eth0=$(master eth0) eth0.1999=$(master eth0.1999) fwd=$(cat /proc/sys/net/ipv4/ip_forward) 0x7AA=$(reg 1962) p1=$(reg 46) p2=$(reg 78) module=$(grep -c '^aod_dbpump ' /proc/modules)"
