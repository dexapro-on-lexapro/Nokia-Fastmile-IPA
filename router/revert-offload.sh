#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Return the AOD311NK (R4) to its stock LAN state. Idempotent; safe from any state:
#   pump off + unloaded, switch regs stock, isolation off, eth0 back in br_gre,
#   eth0.1999 in bridge0, ip_forward back to its stock value, NAT reply rule removed.
# Stock values come from /run/offload/*.stock (saved by apply-offload.sh before it changed them);
# without them the register bits are flipped back (0x7AA |= 0x04, 0x2E &= ~0x10) and ip_forward -> 0.
R=/run/offload
log() { echo "$(date '+%F %T') revert: $*"; }
master() { m=$(readlink /sys/class/net/$1/master 2>/dev/null); echo "${m##*/}"; }
reg() { timeout 10 /usr/sbin/switch reg r $1 2>/dev/null | tail -1 | grep -oE "0x[0-9a-f]+$"; }

echo N > /sys/module/aod_dbpump/parameters/enable 2>/dev/null

if [ -f $R/0x2E.stock ]; then v=$(cat $R/0x2E.stock); else r=$(reg 46); [ -n "$r" ] && v=$((r & ~0x10)); fi
[ -n "$v" ] && /usr/sbin/switch reg w 46 $((v)) >/dev/null 2>&1; v=
if [ -f $R/0x7AA.stock ]; then v=$(cat $R/0x7AA.stock); else r=$(reg 1962); [ -n "$r" ] && v=$((r | 0x04)); fi
[ -n "$v" ] && /usr/sbin/switch reg w 1962 $((v)) >/dev/null 2>&1; v=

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
while iptables -w -D FORWARD -i rmnet_data0 -o bridge0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
F=0; [ -f $R/ip_forward.stock ] && F=$(cat $R/ip_forward.stock)
echo $F > /proc/sys/net/ipv4/ip_forward
rm -f $R/0x2E.stock $R/0x7AA.stock $R/ip_forward.stock
log "done: eth0=$(master eth0) eth0.1999=$(master eth0.1999) fwd=$(cat /proc/sys/net/ipv4/ip_forward) 0x7AA=$(reg 1962) 0x2E=$(reg 46) module=$(grep -c '^aod_dbpump ' /proc/modules)"
