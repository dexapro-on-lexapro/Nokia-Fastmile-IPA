#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Native IPv6 on the AOD311NK LAN by sharing the WAN /64 (runtime only; a reboot or "off" removes it).
#   usage: lan-ipv6.sh on | off | status
#
# Why: IPv4 uplink offload dies in the modem (464XLAT), but IPv6 needs neither NAT nor CLAT, and IPACM
# already installs the v6 modem-UL rules for eth0 successfully. LAN clients with real IPv6 can therefore
# be offloaded in both directions.
#
# How: Jio routes the whole /64 of the rmnet address to the UE; rmnet is raw-IP, so nothing is needed
# upstream. We put <prefix>::1/64 on bridge0, enable IPv6 forwarding, and advertise the /64 (SLAAC,
# MTU = WAN MTU, RDNSS = the WAN's DNS) with a second, RA-only dnsmasq (no DNS, no DHCPv4: the vendor
# dnsmasq keeps those). Firewall: LAN->WAN allowed, WAN->LAN only replies + ICMPv6, everything else
# unsolicited is dropped (the stock FORWARD policy is ACCEPT).
R=/run/offload
LAN=bridge0
PID=$R/dnsmasq-ra.pid
log() { echo "$(date '+%F %T') lan-ipv6: $*"; }
wan6() { ip -6 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'; }
# first global address on the WAN -> its /64 prefix (first 4 hextets, zero-filled)
prefix64() {
  ip -6 -o addr show dev $1 scope global | awk '{print $4}' | head -1 | cut -d/ -f1 | awk -F: '
    { n = split($0, a, ":"); out = ""; k = 0
      for (i = 1; i <= n && k < 4; i++) { if (a[i] == "") { break } out = out (k ? ":" : "") a[i]; k++ }
      while (k < 4) { out = out ":0"; k++ } print out }'
}
fw_on() {
  W=$1; fw_off $W
  ip6tables -w -I FORWARD 1 -i $W -o $LAN -j DROP
  ip6tables -w -I FORWARD 1 -i $W -o $LAN -p ipv6-icmp -j ACCEPT
  ip6tables -w -I FORWARD 1 -i $W -o $LAN -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  ip6tables -w -I FORWARD 1 -i $LAN -o $W -j ACCEPT
}
fw_off() {
  W=$1
  while ip6tables -w -D FORWARD -i $LAN -o $W -j ACCEPT 2>/dev/null; do :; done
  while ip6tables -w -D FORWARD -i $W -o $LAN -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
  while ip6tables -w -D FORWARD -i $W -o $LAN -p ipv6-icmp -j ACCEPT 2>/dev/null; do :; done
  while ip6tables -w -D FORWARD -i $W -o $LAN -j DROP 2>/dev/null; do :; done
}
mkdir -p $R
case $1 in
  on)
    W=$(wan6); [ -n "$W" ] || { log "ABORT: no IPv6 default route"; exit 1; }
    P=$(prefix64 $W); [ -n "$P" ] || { log "ABORT: no global IPv6 on $W"; exit 1; }
    MTU=$(cat /sys/class/net/$W/mtu); [ "$MTU" -gt 1400 ] && MTU=1400
    DNS6=$(ip -6 route show dev $W | awk '$1 ~ /:/ && $1 !~ /^(fe80|default)/ && $1 !~ /\// {print $1; exit}')
    OLD=$(cat $R/lan6.prefix 2>/dev/null)
    [ -n "$OLD" ] && [ "$OLD" != "$P" ] && ip -6 addr del $OLD::1/64 dev $LAN 2>/dev/null
    ip -6 addr show dev $LAN | grep -q "$P::1/64" || ip -6 addr add $P::1/64 dev $LAN || exit 1
    echo $P > $R/lan6.prefix; echo $W > $R/lan6.wan
    echo 1 > /proc/sys/net/ipv6/conf/all/forwarding
    fw_on $W
    [ -f $PID ] && kill $(cat $PID) 2>/dev/null; sleep 1
    set -- --port=0 --conf-file=/dev/null --pid-file=$PID --interface=$LAN --bind-dynamic \
           --enable-ra --dhcp-range=::,constructor:$LAN,ra-only,64,2h --ra-param=$LAN,mtu:$MTU,30,1800
    [ -n "$DNS6" ] && set -- "$@" --dhcp-option=option6:dns-server,[$DNS6]
    dnsmasq "$@" || { log "dnsmasq RA failed"; exit 1; }
    log "ON: $P::/64 on $LAN, wan=$W mtu=$MTU dns6=${DNS6:-none}, RA pid $(cat $PID)" ;;
  off)
    [ -f $PID ] && kill $(cat $PID) 2>/dev/null; rm -f $PID
    P=$(cat $R/lan6.prefix 2>/dev/null); W=$(cat $R/lan6.wan 2>/dev/null)
    [ -n "$P" ] && ip -6 addr del $P::1/64 dev $LAN 2>/dev/null
    [ -n "$W" ] && fw_off $W
    echo 0 > /proc/sys/net/ipv6/conf/all/forwarding
    rm -f $R/lan6.prefix $R/lan6.wan
    log "OFF" ;;
  status)
    echo "wan=$(wan6) prefix=$(cat $R/lan6.prefix 2>/dev/null) fwd=$(cat /proc/sys/net/ipv6/conf/all/forwarding) ra_pid=$(cat $PID 2>/dev/null)"
    ip -6 addr show dev $LAN scope global | grep inet6
    ip6tables -w -S FORWARD | sed -n 2,5p
    ip -6 neigh show dev $LAN | grep -v fe80 ;;
  *) echo "usage: $0 on|off|status"; exit 1 ;;
esac
