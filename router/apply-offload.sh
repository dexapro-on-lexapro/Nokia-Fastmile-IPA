#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Apply (idempotently) the full offload configuration on the AOD311NK:
#   1. aod_dbpump.ko loaded (inert)        4. RTL8367C LAN ports: accept-any + egress KEEP
#   2. eth0 joined to bridge0               5. pump enabled
#   3. bridge port isolation on eth0 + eth0.1999 (stops broadcast reflection)
# The tagged door (eth0.1999 in bridge0, VLAN 1999) is never touched.
# Safe to run repeatedly (the watcher calls it every 20 s); logs only what it changes.
#   usage: apply-offload.sh [quiet]
#
# R4 differences (vs R1):
#   - stock R4 has net.ipv4.ip_forward=0, so LAN clients get no internet at all; it is set to 1 here
#     (the stock value is saved in /run/offload and restored by revert-offload.sh).
#   - the R4 Mac jack is switch port 2 (R1: port 1), and stock PORTn_MISC_CFG is 0x4c80 (R1 0x4880).
#     Switch registers are read-modify-write, per LAN port (step 4), so other bits are kept.
#   - $D/NO_PUMP present -> the doorbell pump is neither loaded nor enabled (staged bring-up, step 3a).
D=/systemrw/offload
R=/run/offload
Q=${1:-}
log() { echo "$(date '+%F %T') apply: $*"; }
master() { m=$(readlink /sys/class/net/$1/master 2>/dev/null); echo "${m##*/}"; }
reg() { timeout 10 /usr/sbin/switch reg r $1 2>/dev/null | tail -1 | grep -oE "0x[0-9a-f]+$"; }
hex() { printf "0x%x" "$1"; }
# switch ports wired to LAN jacks; override with $D/LAN_PORTS (e.g. "2")
LAN_PORTS=$(cat $D/LAN_PORTS 2>/dev/null); LAN_PORTS=${LAN_PORTS:-1 2}
swstate() { s="0x7AA=$(reg 1962)"; for p in $LAN_PORTS; do s="$s p$p=$(reg $((0x0e + 0x20 * p)))"; done; echo "$s"; }
mkdir -p $R
# apply/revert never run concurrently (watcher vs bounce.sh); revert-offload.sh takes the same lock
exec 9> $R/lock; flock -w 60 9 || { log "ABORT: lock busy"; exit 1; }

# Guard for hosts that use BOTH doors (e.g. a Mac with vlan0 + en5 on DHCP/link-local): on the untagged
# port accept only ARP/IPv4 from the LAN subnet; drop everything else in nat PREROUTING, i.e. BEFORE the
# bridge learns the source MAC, so such chatter can't pull a host's MAC away from the tagged door.
guard_ok() {
  ebtables -t nat -L OFFLOAD_UNTAG >/dev/null 2>&1 || return 1
  ebtables -t nat -L PREROUTING 2>/dev/null | grep -q -- "-i eth0 -j OFFLOAD_UNTAG" || return 1
  [ "$(ebtables -t nat -L OFFLOAD_UNTAG 2>/dev/null | grep -cE 'RETURN|DROP')" = 8 ]
}
install_guard() {
  ebtables -t nat -N OFFLOAD_UNTAG 2>/dev/null
  ebtables -t nat -F OFFLOAD_UNTAG || return 1
  # DHCP DISCOVER/REQUEST (src 0.0.0.0 -> udp/67) so untagged clients can get a lease from dnsmasq on bridge0
  ebtables -t nat -A OFFLOAD_UNTAG -p IPv4 --ip-src 0.0.0.0 --ip-proto udp --ip-dport 67 -j RETURN || return 1
  ebtables -t nat -A OFFLOAD_UNTAG -p ARP --arp-ip-src 192.168.0.0/24 -j RETURN || return 1
  ebtables -t nat -A OFFLOAD_UNTAG -p IPv4 --ip-src 192.168.0.0/24 -j RETURN || return 1
  # IPv6 (lan-ipv6.sh): ND/RS (the IPv6 counterpart of ARP) and global-unicast sources only;
  # link-local multicast chatter (mDNS etc.) stays blocked like non-LAN IPv4.
  for t in neighbour-advertisement neighbour-solicitation router-solicitation; do
    ebtables -t nat -A OFFLOAD_UNTAG -p IPv6 --ip6-proto ipv6-icmp --ip6-icmp-type $t -j RETURN || return 1
  done
  ebtables -t nat -A OFFLOAD_UNTAG -p IPv6 --ip6-src 2000::/3 -j RETURN || return 1
  ebtables -t nat -A OFFLOAD_UNTAG -j DROP || return 1
  ebtables -t nat -L PREROUTING | grep -q -- "-i eth0 -j OFFLOAD_UNTAG" || \
    ebtables -t nat -I PREROUTING 1 -i eth0 -j OFFLOAD_UNTAG || return 1
  guard_ok
}

for d in eth0 eth0.1999 bridge0; do
  [ -d /sys/class/net/$d ] || { log "ABORT: $d missing"; exit 1; }
done
[ "$(master eth0.1999)" = bridge0 ] || { log "ABORT: tagged door eth0.1999 not in bridge0"; exit 1; }

# 0. IPv4 forwarding (R4 ships with it off). Remember the stock value once per boot.
[ -f $R/ip_forward.stock ] || cat /proc/sys/net/ipv4/ip_forward > $R/ip_forward.stock
if [ "$(cat /proc/sys/net/ipv4/ip_forward)" != 1 ]; then
  echo 1 > /proc/sys/net/ipv4/ip_forward && log "ip_forward 0 -> 1"
fi
# The vendor stack can switch forwarding off on the LAN bridge alone during boot (seen 2026-12-05:
# all/rmnet/eth0 = 1, bridge0 = 0 -> LAN traffic gets EHOSTUNREACH and no internet). The global switch
# does not override a per-interface 0 that is set later, so enforce it here (re-asserted every 20 s).
for i in bridge0 rmnet_data0 $(cat $R/wan 2>/dev/null); do
  f=/proc/sys/net/ipv4/conf/$i/forwarding
  [ -f $f ] && [ "$(cat $f)" != 1 ] && echo 1 > $f && log "$i forwarding 0 -> 1"
done

# 1. pump module (inert until step 5)
PUMP=1; [ -f $D/NO_PUMP ] && PUMP=0
if [ $PUMP = 1 ] && ! grep -q "^aod_dbpump " /proc/modules; then
  sh $D/load_dbpump.sh $D/aod_dbpump.ko 200 >/dev/null 2>&1 || { log "ABORT: pump load failed"; exit 1; }
  log "pump loaded: $(dmesg | grep 'aod_dbpump: db_tx' | tail -1 | sed 's/^\[[^]]*\] //')"
fi
P=/sys/module/aod_dbpump/parameters

# 1a. Routed LAN path, owned by this script. Stock R4 is an L2 EoGRE bridge and never routes the LAN;
#     its vendor firewall state differs per boot: some boots have "FORWARD -i bridge0 -j DROP" near the
#     top, some have no MASQUERADE for rmnet_data0 at all. Either way LAN connections never reach
#     ESTABLISHED, IPACM gets no usable conntrack event, and nothing is offloaded. So keep, at the top:
#       FORWARD 1: LAN -> WAN accept          FORWARD 2: WAN -> LAN replies accept
#       nat POSTROUTING 1: LAN -> WAN MASQUERADE
#     (re-asserted by the watcher every 20 s; removed by revert-offload.sh)
#     The WAN netdev is not fixed: R1/Jio 464XLAT used rmnet_data0, R4 has come up on rmnet_data1 (native
#     v4). It is taken from the IPv4 default route ($D/WAN_IF overrides). If it changes, the rules for the
#     previous WAN (remembered in $R/wan) are removed first.
LAN_NET=192.168.0.0/24
wan_if() {
  [ -s $D/WAN_IF ] && { cat $D/WAN_IF; return; }
  ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'
}
rules_for() {
  FWD_OUT="-s $LAN_NET -i bridge0 -o $1 -j ACCEPT"
  FWD_RET="-i $1 -o bridge0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"
  NAT_OUT="-s $LAN_NET -o $1 -j MASQUERADE --random"
}
del_rules() {
  rules_for $1
  while iptables -w -D FORWARD $FWD_OUT 2>/dev/null; do :; done
  while iptables -w -D FORWARD $FWD_RET 2>/dev/null; do :; done
  while iptables -w -t nat -D POSTROUTING $NAT_OUT 2>/dev/null; do :; done
}
WAN=$(wan_if)
OLD=$(cat $R/wan 2>/dev/null)
if [ -n "$WAN" ] && [ -n "$OLD" ] && [ "$OLD" != "$WAN" ]; then
  del_rules $OLD; log "WAN changed $OLD -> $WAN: old rules removed"
fi
if [ -z "$WAN" ]; then
  # no default route yet (data call not up): skip the routing rules; the watcher retries every 20 s
  [ -z "$Q" ] && log "no IPv4 default route yet; LAN routing rules deferred"
else
echo $WAN > $R/wan
rules_for $WAN
if [ "$(iptables -w -S FORWARD | sed -n 2,3p | tr '\n' '|')" != "-A FORWARD $FWD_OUT|-A FORWARD $FWD_RET|" ]; then
  while iptables -w -D FORWARD $FWD_OUT 2>/dev/null; do :; done
  while iptables -w -D FORWARD $FWD_RET 2>/dev/null; do :; done
  iptables -w -I FORWARD 1 $FWD_RET && iptables -w -I FORWARD 1 $FWD_OUT && log "LAN<->WAN forward rules at FORWARD top"
fi
if [ "$(iptables -w -t nat -S POSTROUTING | sed -n 2p)" != "-A POSTROUTING $NAT_OUT" ]; then
  while iptables -w -t nat -D POSTROUTING $NAT_OUT 2>/dev/null; do :; done
  iptables -w -t nat -I POSTROUTING 1 $NAT_OUT && log "LAN MASQUERADE at nat POSTROUTING top"
fi
fi  # WAN known

# 1b. untagged-port guard (must exist before eth0 joins bridge0)
if ! guard_ok; then
  install_guard && log "untagged guard installed" || { log "ABORT: could not install untagged guard"; exit 1; }
fi

# 2 + 3. bridge membership and isolation (isolate the tagged port first)
if [ "$(bridge -d link show dev eth0.1999 2>/dev/null | grep -o 'isolated on')" != "isolated on" ]; then
  bridge link set dev eth0.1999 isolated on && log "isolated eth0.1999"
fi
if [ "$(master eth0)" != bridge0 ]; then
  ip link set eth0 nomaster 2>/dev/null
  ip link set eth0 master bridge0 && log "eth0 -> bridge0"
fi
if [ "$(bridge -d link show dev eth0 2>/dev/null | grep -o 'isolated on')" != "isolated on" ]; then
  bridge link set dev eth0 isolated on && log "isolated eth0"
fi

# 4. switch (BeaconMgr may reset these at boot / on Switch object access). Read-modify-write; the
#    `switch reg w` tool takes DECIMAL values. A failed read leaves the register alone.
#    RTL8367C, for each LAN port p (R4: port 0 = uplink to the RTL8111, ports 1 and 2 = LAN jacks,
#    see `switch iso`; R1's single jack was port 1):
#      0x7AA (accept frame type, 2 bits per port): clear bit 2p -> "accept all" instead of "tagged only"
#      0x0E + 0x20*p (PORTp_MISC_CFG): set 0x10 -> VLAN egress mode KEEP
#    Stock values are saved as $R/sw-<decimal reg>.stock before the first change.
sw_set() {  # $1 reg (decimal)  $2 new value  $3 old value
  [ -f $R/sw-$1.stock ] || echo $3 > $R/sw-$1.stock
  /usr/sbin/switch reg w $1 $(($2)) >/dev/null 2>&1; log "$(hex $1) $3 -> $(reg $1)"
}
r=$(reg 1962); m=0
for p in $LAN_PORTS; do m=$((m | (1 << (2 * p)))); done
[ -n "$r" ] && [ $((r & m)) != 0 ] && sw_set 1962 $((r & ~m)) $r
for p in $LAN_PORTS; do
  a=$((0x0e + 0x20 * p)); r=$(reg $a)
  [ -n "$r" ] && [ $((r & 0x10)) = 0 ] && sw_set $a $((r | 0x10)) $r
done

# 5. pump on
if [ $PUMP = 1 ]; then
  [ "$(cat $P/enable 2>/dev/null)" = "Y" ] || { echo Y > $P/enable && log "pump enabled (period $(cat $P/period_us) us)"; }
  PS="pump=$(cat $P/enable) rings=$(cat $P/rings)"
else
  PS="pump=off(NO_PUMP)"
fi

# 6. uplink offload (opt-in: $D/UL_OFFLOAD). aod_ipaseq puts IPA ep 8 (RTK eth producer) back on the
#    normal uplink sequencer instead of the EoGRE uC path ("eogre_tunnel:pppoe" in ipa_config.txt), so
#    LAN->WAN is NATed/routed by IPA. Self-test on every load: a LAN client must answer ping BEFORE the
#    module is loaded (else wait for one) and AFTER it (LAN->router path still works) or it is unloaded
#    at once. The module's own 300 s dead-man covers the case where this script dies mid-test.
UP=/sys/module/aod_ipaseq/parameters
lan_peer() {
  for ip in $(ip -4 neigh show dev bridge0 2>/dev/null | awk '$1 ~ /^192\.168\.0\./ && $1 != "192.168.0.1" && !/FAILED|INCOMPLETE/ {print $1}'); do
    ping -c 2 -W 2 -I bridge0 $ip >/dev/null 2>&1 && { echo $ip; return 0; }
  done
  return 1
}
if [ -f $D/UL_OFFLOAD ] && [ -f $D/aod_ipaseq.ko ] && ! grep -q "^aod_ipaseq " /proc/modules; then
  if peer=$(lan_peer); then
    if sh $D/load_ipaseq.sh $D/aod_ipaseq.ko trial 300 >/dev/null 2>&1; then
      ok=0; for i in 1 2 3 4 5; do ping -c 1 -W 2 -I bridge0 $peer >/dev/null 2>&1 && { ok=1; break; }; sleep 1; done
      if [ $ok = 1 ]; then
        echo Y > $UP/confirm && log "UL offload ON (ep8 seq=$(cat $UP/cur_seq) ucp=$(cat $UP/cur_ucp) meta=$(cat $UP/cur_meta)); self-test via $peer passed"
      else
        rmmod aod_ipaseq; log "UL offload self-test FAILED ($peer unreachable after load); unloaded, creating UL_OFFLOAD.failed"
        mv $D/UL_OFFLOAD $D/UL_OFFLOAD.failed
      fi
    else
      log "UL offload: load_ipaseq refused: $(dmesg | grep aod_ipaseq | tail -1 | sed 's/^\[[^]]*\] //')"
      mv $D/UL_OFFLOAD $D/UL_OFFLOAD.failed
    fi
  else
    [ -z "$Q" ] && log "UL offload: waiting for a LAN client that answers ping"
  fi
fi
if grep -q "^aod_ipaseq " /proc/modules; then
  US="ul=on(seq=$(cat $UP/cur_seq) reverted=$(cat $UP/reverted) reasserts=$(cat $UP/reasserts))"
else
  US="ul=cpu"
fi

[ -z "$Q" ] && log "state: wan=${WAN:-none} fwd=$(cat /proc/sys/net/ipv4/ip_forward) eth0=$(master eth0) eth0.1999=$(master eth0.1999) $(swstate) $PS $US"
exit 0
