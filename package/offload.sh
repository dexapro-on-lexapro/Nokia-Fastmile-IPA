#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# aod311nk-offload: IPA hardware download offload for the Airtel/Nokia AOD311NK (R1 and R4).
# Installed to /systemrw/offload by install.sh. One script does all of the runtime work:
#
#   offload.sh status            what is on, each LAN client's offload state, recent log
#   offload.sh on | off          enable (applies within about a minute) / disable (reverts within 20 s)
#   offload.sh relearn [IP ...]  make IPACM pick up LAN clients again (this replaces replugging the cable)
#   offload.sh log               follow the log
#   offload.sh boot              start the daemon as a systemd unit (the boot hook calls this)
#   offload.sh daemon            the daemon itself (started by "boot"; do not run it by hand)
#   offload.sh apply | revert [all]   low-level steps the daemon uses
#
# See docs/BUGS-AND-FIXES.md for why each step exists.

D=${AOD_DIR:-/systemrw/offload}
R=/run/offload
LOG=$D/offload.log
UNIT=aod-offload
DBG=/sys/kernel/debug/ipa
P=/sys/module/aod_dbpump/parameters

# Defaults; install.sh writes the per-device values to offload.conf.
PROFILE=r4            # r1 | r4
LAN_PORTS="1 2"       # RTL8367C ports wired to LAN jacks (R1: 1, R4: 1 2)
PUMP=1                # load aod_dbpump.ko (required on R1, optional on R4)
PUMP_PERIOD_US=200
LAN_IF=bridge0
LAN_NET=              # empty = the connected subnet of $LAN_IF
WAN_IF=               # empty = the interface of the IPv4 default route
BOOT_DELAY=45         # seconds to wait after the vendor stack is up
HEAL=1
HEAL_MBPS=5
HEALTH_UNITS=ipacm    # systemd units that must stay active (R4: "ipacm nokia-app")
RESCUE_SSHD=0         # 1 = extra key-only sshd on :2227 in its own unit
SSH_PORTS="22 2222 2226"  # nothing is changed until one of these is listening (keeps SSH safe)
[ -f $D/offload.conf ] && . $D/offload.conf
[ -n "$OFFLOAD_DELAY" ] && BOOT_DELAY=$OFFLOAD_DELAY

mkdir -p $R

# ---------- helpers ----------
LAST_LOG=
log() {  # consecutive identical lines are logged once (e.g. an ABORT repeated every 20 s)
  [ "$*" = "$LAST_LOG" ] && return 0
  LAST_LOG="$*"
  echo "$(date '+%F %T') $*" >> $LOG
  [ -t 1 ] && echo "$*"
}
rotate_log() {
  [ -f $LOG ] && [ "$(wc -c < $LOG)" -gt 262144 ] && tail -c 131072 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
}
master() { m=$(readlink /sys/class/net/$1/master 2>/dev/null); echo "${m##*/}"; }
reg() { timeout 10 /usr/sbin/switch reg r $1 2>/dev/null | tail -1 | grep -oE "0x[0-9a-f]+$"; }
hex() { printf "0x%x" "$1"; }
ssh_up() { netstat -tln 2>/dev/null | grep -qE ":($(echo $SSH_PORTS | tr ' ' '|')) "; }
uptime_s() { cut -d. -f1 /proc/uptime; }
locked() {  # run "$@" in this shell while holding the apply/revert lock (keeps CHANGED visible)
  local rc
  exec 9> $R/lock
  flock -w 60 9 || { log "lock busy; skipped $1"; exec 9>&-; return 1; }
  "$@"; rc=$?
  exec 9>&-
  return $rc
}

lan_net() {
  [ -n "$LAN_NET" ] && { echo $LAN_NET; return; }
  [ -s $R/lan_net ] && { cat $R/lan_net; return; }
  ip -4 route show dev $LAN_IF scope link 2>/dev/null | awk '$1 ~ /\// && $1 !~ /^169\.254\./ {print $1; exit}'
}
wan_if() {
  [ -n "$WAN_IF" ] && { echo $WAN_IF; return; }
  ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'
}

# "MAC IP" for every LAN client the bridge has learned on the untagged port (eth0)
clients() {
  local net macs
  net=$(lan_net); [ -n "$net" ] || return 0
  macs=$(bridge fdb show br $LAN_IF 2>/dev/null | awk '$3 == "eth0" && !/permanent|self/ && $1 !~ /^(33:33|01:)/ {printf "%s ", tolower($1)}')
  [ -n "$macs" ] || return 0
  ip -4 neigh show dev $LAN_IF 2>/dev/null | awk -v net="$net" -v macs="$macs" '
    function n(a,  p) { split(a, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
    BEGIN { split(net, x, "/"); base = n(x[1]); size = 2 ^ (32 - x[2]); split(macs, m, " "); for (i in m) if (m[i] != "") want[m[i]] = 1 }
    $2 == "lladdr" && want[tolower($3)] && !/FAILED|INCOMPLETE/ {
      v = n($1); if (v - v % size == base - base % size) print tolower($3), $1 }'
}

# IPv4 addresses IPACM has a LAN route for. The IPA debugfs dump prints to the kernel log, so read
# it back from there. Prints nothing and returns 1 if this kernel cannot tell us.
ipacm_routes() {
  local mark out
  [ -r $DBG/ip4_rt ] || return 1
  mark="aod-offload: ip4_rt dump $$.$(date +%s)"
  echo "$mark" > /dev/kmsg 2>/dev/null || return 1   # read only what this dump printed
  cat $DBG/ip4_rt > /dev/null 2>&1
  out=$(dmesg | awk -v m="$mark" 'index($0, m) {on = 1; next} on' | grep -oE "dst_addr:[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+" | cut -d: -f2 | sort -u)
  [ -n "$out" ] || return 1
  echo "$out"
}

# ---------- apply ----------
# Idempotent. Sets CHANGED=1 when eth0 had to be (re)joined to the LAN bridge: IPACM drops its LAN
# clients whenever eth0 changes bridge, so the daemon must then make them re-announce themselves.
CHANGED=0
guard_rules() {  # the ebtables rules on the untagged port, in order
  net=$1
  echo "-p IPv4 --ip-src 0.0.0.0 --ip-proto udp --ip-dport 67 -j RETURN"
  echo "-p ARP --arp-ip-src $net -j RETURN"
  echo "-p IPv4 --ip-src $net -j RETURN"
  for t in neighbour-advertisement neighbour-solicitation router-solicitation; do
    echo "-p IPv6 --ip6-proto ipv6-icmp --ip6-icmp-type $t -j RETURN"
  done
  echo "-p IPv6 --ip6-src 2000::/3 -j RETURN"
  echo "-j DROP"
}
guard_ok() {
  ebtables -t nat -L PREROUTING 2>/dev/null | grep -q -- "-i eth0 -j OFFLOAD_UNTAG" || return 1
  [ "$(ebtables -t nat -L OFFLOAD_UNTAG 2>/dev/null | grep -cE 'RETURN|DROP')" = 8 ]
}
install_guard() {
  local r
  ebtables -t nat -N OFFLOAD_UNTAG 2>/dev/null
  ebtables -t nat -F OFFLOAD_UNTAG || return 1
  guard_rules $1 | while read -r r; do ebtables -t nat -A OFFLOAD_UNTAG $r || exit 1; done || return 1
  ebtables -t nat -L PREROUTING | grep -q -- "-i eth0 -j OFFLOAD_UNTAG" || \
    ebtables -t nat -I PREROUTING 1 -i eth0 -j OFFLOAD_UNTAG || return 1
  guard_ok
}

load_pump() {
  local ko A S E rr L1 H1 L2 H2
  grep -q "^aod_dbpump " /proc/modules && return 0
  ko=$D/aod_dbpump.ko
  [ -f $ko ] || { log "ABORT: $ko missing"; return 1; }
  A=$(awk '$3 == "db_tx" {print $1}' /proc/kallsyms)
  S=$(awk '$3 == "__bss_start" {print $1}' /proc/kallsyms)
  E=$(awk '$3 == "__bss_stop" {print $1}' /proc/kallsyms)
  # ioremaps made by rtl8168_request_event: "0xLO-0xHI size rtl8168_request_event+... ioremap"
  rr=$(grep rtl8168_request_event /proc/vmallocinfo | awk '{print $1}' | head -2)
  L1=$(echo "$rr" | sed -n 1p | cut -d- -f1); H1=$(echo "$rr" | sed -n 1p | cut -d- -f2)
  L2=$(echo "$rr" | sed -n 2p | cut -d- -f1); H2=$(echo "$rr" | sed -n 2p | cut -d- -f2)
  [ -n "$A" ] && [ -n "$S" ] && [ -n "$E" ] && [ -n "$L1" ] || { log "ABORT: pump: r8168 symbols or ioremaps not found"; return 1; }
  set -- db_tx_addr=0x$A bss_start=0x$S bss_end=0x$E db_lo1=$L1 db_hi1=$H1 period_us=$PUMP_PERIOD_US
  [ -n "$L2" ] && set -- "$@" db_lo2=$L2 db_hi2=$H2
  insmod $ko "$@" 2>/dev/null || { log "ABORT: pump insmod failed: $(dmesg | grep aod_dbpump | tail -1 | sed 's/^\[[^]]*\] //')"; return 1; }
  log "pump loaded ($(dmesg | grep 'aod_dbpump: db_tx' | tail -1 | sed 's/^\[[^]]*\] aod_dbpump: //'))"
}

ensure_top() {  # $1 table, $2 chain, $3 position, rest = rule; keep the rule exactly at that position
  local t=$1 c=$2 pos=$3; shift 3
  [ "$(iptables -w -t $t -S $c 2>/dev/null | sed -n "$((pos + 1))p")" = "-A $c $*" ] && return 0
  while iptables -w -t $t -D $c "$@" 2>/dev/null; do :; done
  iptables -w -t $t -I $c $pos "$@"
}
del_routing() {  # $1 WAN, $2 LAN net
  while iptables -w -D FORWARD -s $2 -i $LAN_IF -o $1 -j ACCEPT 2>/dev/null; do :; done
  while iptables -w -D FORWARD -i $1 -o $LAN_IF -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null; do :; done
  while iptables -w -t nat -D POSTROUTING -s $2 -o $1 -j MASQUERADE 2>/dev/null; do :; done
  while iptables -w -t mangle -D FORWARD -i $LAN_IF -o $1 -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; do :; done
}

apply() {
  local q=$1 d net w f old from r m p a
  CHANGED=0
  for d in eth0 eth0.1999 $LAN_IF; do
    [ -d /sys/class/net/$d ] || { log "ABORT: $d missing"; return 1; }
  done
  [ "$(master eth0.1999)" = $LAN_IF ] || { log "ABORT: tagged port eth0.1999 is not in $LAN_IF"; return 1; }
  net=$(lan_net); [ -n "$net" ] || { log "ABORT: no IPv4 subnet on $LAN_IF"; return 1; }
  echo $net > $R/lan_net

  # 1. IPv4 forwarding. Some units boot with it off globally, and the vendor stack can switch it off
  #    on the LAN bridge alone, later than any boot script runs. Re-asserted on every pass.
  [ -f $R/ip_forward.stock ] || cat /proc/sys/net/ipv4/ip_forward > $R/ip_forward.stock
  w=$(wan_if)
  for f in /proc/sys/net/ipv4/ip_forward /proc/sys/net/ipv4/conf/$LAN_IF/forwarding ${w:+/proc/sys/net/ipv4/conf/$w/forwarding}; do
    [ -f $f ] && [ "$(cat $f)" != 1 ] && echo 1 > $f && log "forwarding on: $f"
  done

  # 2. LAN routing, owned here and kept at the top of each chain: the vendor firewall differs per boot
  #    and is rebuilt at runtime (e.g. on a WAN reconnect), dropping LAN traffic or its NAT.
  #    The WAN netdev follows the default route (rmnet_data0 on one attach, rmnet_data1 on the next).
  old=$(cat $R/wan 2>/dev/null)
  if [ -n "$w" ] && [ -n "$old" ] && [ "$old" != "$w" ]; then
    del_routing $old $net; log "WAN moved $old -> $w"
  fi
  if [ -n "$w" ]; then
    echo $w > $R/wan
    ensure_top filter FORWARD 1 -s $net -i $LAN_IF -o $w -j ACCEPT
    ensure_top filter FORWARD 2 -i $w -o $LAN_IF -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
    ensure_top nat POSTROUTING 1 -s $net -o $w -j MASQUERADE
    [ -z "$q" ] && iptables -w -t nat -D POSTROUTING -s $net -o $w -j MASQUERADE --random 2>/dev/null   # older scripts' rule
    [ -f $R/no_mss ] || ensure_top mangle FORWARD 1 -i $LAN_IF -o $w -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu \
      || { touch $R/no_mss; log "note: TCPMSS target unavailable; MSS clamp skipped"; }
  elif [ -z "$q" ]; then
    log "no IPv4 default route yet (data call down); routing rules wait for it"
  fi

  # 3. pump module (loaded inert; enabled in step 7)
  if [ $PUMP = 1 ]; then load_pump || return 1
  elif grep -q "^aod_dbpump " /proc/modules; then echo N > $P/enable; rmmod aod_dbpump && log "pump unloaded (PUMP=0)"
  fi

  # 4. untagged-port guard, before eth0 joins the bridge: on eth0 accept only DHCP, ARP/IPv4 from
  #    the LAN subnet and IPv6 ND/global traffic, so other chatter cannot drag a MAC between ports.
  guard_ok || { install_guard $net && log "untagged-port guard installed"; } || { log "ABORT: ebtables guard failed"; return 1; }

  # 5. eth0 (untagged) joins the LAN bridge next to eth0.1999 (tagged, never touched). Both ports are
  #    isolated so broadcasts are not reflected between them.
  bridge -d link show dev eth0.1999 2>/dev/null | grep -q "isolated on" || bridge link set dev eth0.1999 isolated on
  if [ "$(master eth0)" != $LAN_IF ]; then
    from=$(master eth0)
    ip link set eth0 nomaster 2>/dev/null
    ip link set eth0 master $LAN_IF || { log "ABORT: eth0 could not join $LAN_IF"; return 1; }
    CHANGED=1; log "eth0: ${from:-none} -> $LAN_IF"
  fi
  bridge -d link show dev eth0 2>/dev/null | grep -q "isolated on" || bridge link set dev eth0 isolated on

  # 6. RTL8367C switch, read-modify-write per LAN port (the vendor resets these at runtime):
  #    0x7AA: clear bit 2p (accept untagged frames); 0x0E+0x20p: set 0x10 (egress KEEP).
  #    `switch reg w` takes decimal values. Stock values are saved for revert.
  r=$(reg 1962); m=0
  for p in $LAN_PORTS; do m=$((m | (1 << (2 * p)))); done
  if [ -n "$r" ] && [ $((r & m)) != 0 ]; then
    [ -f $R/sw-1962.stock ] || echo $r > $R/sw-1962.stock
    /usr/sbin/switch reg w 1962 $((r & ~m)) > /dev/null 2>&1; log "switch 0x7aa $r -> $(reg 1962)"
  fi
  for p in $LAN_PORTS; do
    a=$((0x0e + 0x20 * p)); r=$(reg $a)
    if [ -n "$r" ] && [ $((r & 0x10)) = 0 ]; then
      [ -f $R/sw-$a.stock ] || echo $r > $R/sw-$a.stock
      /usr/sbin/switch reg w $a $((r | 0x10)) > /dev/null 2>&1; log "switch $(hex $a) $r -> $(reg $a)"
    fi
  done

  # 7. pump on
  if [ $PUMP = 1 ] && [ "$(cat $P/enable 2>/dev/null)" != Y ]; then
    echo Y > $P/enable && log "pump on (${PUMP_PERIOD_US} us)"
  fi
  [ -z "$q" ] && log "applied: wan=${w:-none} lan=$net eth0=$(master eth0) pump=$(cat $P/enable 2>/dev/null || echo off)"
  return 0
}

# ---------- revert ----------
# Takes the offload path down. LAN routing and forwarding stay, so clients on the stock (tagged)
# path keep internet; "revert all" (used by uninstall) also removes them and restores ip_forward.
revert() {
  local f a m p r net w
  [ -d /sys/module/aod_dbpump ] && echo N > $P/enable
  if ls $R/sw-*.stock > /dev/null 2>&1; then
    for f in $R/sw-*.stock; do a=${f##*/sw-}; a=${a%.stock}; /usr/sbin/switch reg w $a $(($(cat $f))) > /dev/null 2>&1; done
  else
    m=0; for p in $LAN_PORTS; do m=$((m | (1 << (2 * p)))); done
    r=$(reg 1962); [ -n "$r" ] && /usr/sbin/switch reg w 1962 $((r | m)) > /dev/null 2>&1
    for p in $LAN_PORTS; do
      a=$((0x0e + 0x20 * p)); r=$(reg $a); [ -n "$r" ] && /usr/sbin/switch reg w $a $((r & ~0x10)) > /dev/null 2>&1
    done
  fi
  rm -f $R/sw-*.stock
  bridge link set dev eth0 isolated off 2>/dev/null
  bridge link set dev eth0.1999 isolated off 2>/dev/null
  if [ "$(master eth0)" != br_gre ]; then
    ip link set eth0 nomaster 2>/dev/null
    [ -d /sys/class/net/br_gre ] && ip link set eth0 master br_gre
  fi
  [ "$(master eth0.1999)" = $LAN_IF ] || ip link set eth0.1999 master $LAN_IF
  ip link set eth0 up; ip link set eth0.1999 up
  grep -q "^aod_dbpump " /proc/modules && rmmod aod_dbpump
  while ebtables -t nat -D PREROUTING -i eth0 -j OFFLOAD_UNTAG 2>/dev/null; do :; done
  ebtables -t nat -F OFFLOAD_UNTAG 2>/dev/null; ebtables -t nat -X OFFLOAD_UNTAG 2>/dev/null
  if [ "$1" = all ]; then
    net=$(lan_net)
    for w in $(cat $R/wan 2>/dev/null) $(wan_if); do [ -n "$net" ] && del_routing $w $net; done
    [ -f $R/ip_forward.stock ] && cat $R/ip_forward.stock > /proc/sys/net/ipv4/ip_forward
    rm -f $R/wan $R/lan_net $R/ip_forward.stock $R/no_mss
  fi
  log "reverted${1:+ ($1)}: eth0=$(master eth0) pump=$(grep -c '^aod_dbpump ' /proc/modules)"
}

# ---------- relearn ----------
# IPACM binds a LAN client to the offload path only from fresh kernel events: a bridge FDB entry
# appearing on eth0, then an ARP neighbour on the bridge. Clients it already saw (before eth0 moved,
# before an IPACM reset, after the client went idle) get no new event and stay on the CPU path;
# replugging the cable "fixed" that only because the client then announced itself again. Forgetting
# the client's FDB and neighbour entries and sending one ARP-resolving ping recreates both events in
# the right order, with no link change and no effect on other clients.
relearn() {  # [IP ...]; none = every client on the untagged port
  local n=0 pair mac ip
  for pair in $(clients | tr ' ' '='); do
    mac=${pair%=*}; ip=${pair#*=}
    if [ $# -gt 0 ]; then echo " $* " | grep -qF " $ip " || continue; fi
    bridge fdb del $mac dev eth0 master 2>/dev/null
    ip neigh del $ip dev $LAN_IF 2>/dev/null
    ( ping -c 1 -W 1 -I $LAN_IF $ip > /dev/null 2>&1 & )
    n=$((n + 1)); log "relearn $ip ($mac)"
  done
  [ $n -gt 0 ] || [ $# -eq 0 ] || log "relearn: $* not on the untagged port"
}

bounce() {  # last resort: full revert + apply, the old manual fix
  log "bounce: $*"
  locked revert; sleep 5
  locked apply || { log "bounce: re-apply failed -> revert"; locked revert; return 1; }
  : > $R/seen
}

health_ok() {
  local u
  for u in $HEALTH_UNITS; do systemctl is-active -q $u || return 1; done
  ssh_up || return 1
  [ $PUMP = 0 ] || grep -q "^aod_dbpump " /proc/modules
}

rescue_sshd() {
  local ak k
  [ "$RESCUE_SSHD" = 1 ] || return 0
  netstat -tln 2>/dev/null | grep -q ":2227 " && return 0
  for ak in /configs/cert/authorized_key.root /configs/ssh/authorized_keys; do [ -s $ak ] && break; done
  [ -s $ak ] || { log "rescue sshd: no authorized_keys found; not started"; return 0; }
  iptables -w -C INPUT -i br+ -p tcp --dport 2227 -j ACCEPT 2>/dev/null || iptables -w -I INPUT 1 -i br+ -p tcp --dport 2227 -j ACCEPT
  mkdir -p /var/run/sshd
  {
    echo "Port 2227"; echo "ListenAddress 0.0.0.0"
    for k in /configs/ssh/ssh_host_ed25519_key /configs/ssh/ssh_host_rsa_key; do [ -f $k ] && echo "HostKey $k"; done
    echo "AllowUsers root"; echo "PermitRootLogin prohibit-password"; echo "AuthorizedKeysFile $ak"
    echo "PasswordAuthentication no"; echo "UsePAM no"; echo "StrictModes no"; echo "PidFile /var/run/sshd-2227.pid"
  } > $R/sshd-2227.conf
  chmod 600 $R/sshd-2227.conf
  systemctl reset-failed aod-offload-sshd 2>/dev/null
  # started from a config file: /bin/kill_ssh.sh on R4 kills any "sshd -p ..." process
  systemd-run --unit=aod-offload-sshd -p Restart=always -p RestartSec=10 /usr/sbin/sshd -D -f $R/sshd-2227.conf > /dev/null 2>&1 \
    && log "rescue sshd on :2227"
}

# ---------- daemon ----------
daemon() {
  rotate_log
  log "daemon start (pid $$, uptime $(uptime_s)s, profile $PROFILE, kernel $(uname -r))"
  rescue_sshd

  # Wait (max 5 min) for the vendor stack: stock LAN topology and an sshd, then settle.
  i=0
  until [ "$(master eth0.1999)" = $LAN_IF ] && [ -n "$(master eth0)" ] && ssh_up; do
    i=$((i + 1)); [ $i -le 60 ] || { log "vendor LAN or sshd never came up; not applying"; return 0; }
    sleep 5
  done
  sleep $BOOT_DELAY
  [ -f $D/ENABLED ] || { log "disabled; exit"; return 0; }

  # Boot-loop guard. Counted only now, right before the first risky step, and cleared after 3 healthy
  # minutes; so power cuts and short boots no longer trip it. 3 failures in a row -> stays off.
  n=$(($(cat $D/bootcount 2>/dev/null || echo 0) + 1)); echo $n > $D/bootcount; sync
  if [ $n -gt 3 ]; then
    rm -f $D/ENABLED; touch $D/DISABLED_BY_GUARD; sync
    log "GUARD: offload failed to stay up on 3 boots in a row; disabled. 'offload.sh on' re-enables it."
    return 0
  fi
  locked apply || { log "apply failed -> revert"; locked revert; return 0; }
  applied_at=$(uptime_s)
  : > $R/seen; : > $R/verify; : > $R/bounced

  tick=0; heal_prev=; heal_hot=0; heal_last=0; heal_tries=0; quiet_logged=0
  while [ -f $D/ENABLED ]; do
    sleep 5; tick=$((tick + 1)); now=$(uptime_s)

    # New client (or a known MAC with a new IP) on the untagged port -> relearn it once, then check
    # 20 s later that IPACM really routes it; if not, fall back to one bounce for that client.
    for pair in $(clients | tr ' ' '='); do
      grep -qx "$pair" $R/seen && continue
      echo "$pair" >> $R/seen
      relearn ${pair#*=}
      echo "$((now + 20)) ${pair#*=}" >> $R/verify
    done
    if [ -s $R/verify ]; then
      due=$(awk -v t=$now '$1 <= t {print $2}' $R/verify)
      if [ -n "$due" ]; then
        awk -v t=$now '$1 > t' $R/verify > $R/verify.tmp; mv $R/verify.tmp $R/verify
        if have=$(ipacm_routes); then
          for ip in $due; do
            if echo "$have" | grep -qx "$ip"; then log "client $ip: offloaded"
            elif grep -qx "$ip" $R/bounced; then log "client $ip: still not in IPACM after a bounce; leaving it on the CPU path"
            else echo $ip >> $R/bounced; bounce "client $ip not in IPACM after relearn" || return 0
            fi
          done
        fi
      fi
    fi

    [ $((tick % 4)) = 0 ] || continue   # the rest runs every 20 s

    # Re-assert everything the vendor stack may have undone. If eth0 had to be re-joined, IPACM has
    # dropped every LAN client: forget who was seen so each is relearned on the next pass.
    locked apply quiet
    [ $CHANGED = 1 ] && { log "eth0 was taken out of $LAN_IF; relearning all clients"; : > $R/seen; }

    # Download self-heal. Offloaded download never passes through Linux, so the counter of the
    # WAN->LAN reply rule measures exactly the download Linux forwards itself. Sustained >= HEAL_MBPS
    # for 60 s means some client fell off the offload path: relearn, then bounce, rate-limited.
    if [ "$HEAL" = 1 ] && w=$(cat $R/wan 2>/dev/null) && [ -n "$w" ]; then
      b=$(iptables -w -L FORWARD -v -x -n 2>/dev/null | awk -v w="$w" -v l="$LAN_IF" '$6 == w && $7 == l && /RELATED,ESTABLISHED/ {print $2; exit}')
      b=${b:-0}
      if [ -n "$heal_prev" ] && [ "$b" -ge "$heal_prev" ]; then
        mbps=$(( (b - heal_prev) * 8 / 20 / 1000000 ))
        if [ $mbps -ge $HEAL_MBPS ]; then heal_hot=$((heal_hot + 1)); else heal_hot=0; quiet_logged=0; fi
        if [ $heal_hot -ge 3 ] && [ $((now - heal_last)) -ge 300 ]; then
          heal_hot=0
          missing=
          if have=$(ipacm_routes); then
            for pair in $(clients | tr ' ' '='); do echo "$have" | grep -qx "${pair#*=}" || missing="$missing ${pair#*=}"; done
          else
            missing=$(clients | awk '{print $2}')   # cannot ask IPACM: trust the counter
          fi
          if [ -z "$missing" ]; then
            [ $quiet_logged = 1 ] || log "heal: $mbps Mbit/s on the CPU path but IPACM routes every client (short flows); no action"
            quiet_logged=1
          else
            heal_last=$now; heal_tries=$((heal_tries + 1))
            if [ $heal_tries -le 2 ]; then
              log "heal: $mbps Mbit/s on the CPU path for 60 s; relearning$missing (try $heal_tries)"
              relearn $missing
            elif [ $heal_tries -le 3 ]; then
              bounce "heal: relearn did not help for$missing" || return 0
            else
              log "heal: giving up for 30 min"; heal_last=$((now + 1500)); heal_tries=0
            fi
          fi
        fi
        [ $heal_hot = 0 ] && [ $heal_tries -gt 0 ] && [ $((now - heal_last)) -ge 120 ] && { log "heal: download back on the offload path"; heal_tries=0; }
      fi
      heal_prev=$b
    fi

    if [ -n "$applied_at" ] && [ $((now - applied_at)) -ge 180 ]; then
      if health_ok; then echo 0 > $D/bootcount; sync; applied_at=; log "healthy for 3 min: boot guard cleared"; fi
    fi
    [ $((tick % 720)) = 0 ] && rotate_log   # hourly
  done
  log "disabled -> revert"
  locked revert
}

# ---------- status ----------
status() {
  local st w net ok sw p have mac ip s
  if [ -f $D/ENABLED ]; then st=enabled; elif [ -f $D/DISABLED_BY_GUARD ]; then st="OFF (boot guard tripped; 'offload.sh on' to retry)"; else st=off; fi
  echo "offload:  $st, daemon $(systemctl is-active $UNIT 2>/dev/null), profile $PROFILE, kernel $(uname -r)"
  w=$(wan_if); net=$(lan_net)
  echo "wan:      ${w:-none (data call down)}   lan: ${net:-?}   ip_forward=$(cat /proc/sys/net/ipv4/ip_forward) $LAN_IF.forwarding=$(cat /proc/sys/net/ipv4/conf/$LAN_IF/forwarding 2>/dev/null)"
  echo "path:     eth0 in $(master eth0)   guard $(guard_ok && echo ok || echo missing)   pump $(cat $P/enable 2>/dev/null || echo unloaded)"
  if [ -n "$w" ] && [ -n "$net" ]; then
    ok=1
    iptables -w -C FORWARD -s $net -i $LAN_IF -o $w -j ACCEPT 2>/dev/null || ok=0
    iptables -w -C FORWARD -i $w -o $LAN_IF -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || ok=0
    iptables -w -t nat -C POSTROUTING -s $net -o $w -j MASQUERADE 2>/dev/null || ok=0
    echo "routing:  $([ $ok = 1 ] && echo ok || echo 'MISSING (no internet for LAN clients)')"
  fi
  sw="0x7aa=$(reg 1962)"; for p in $LAN_PORTS; do sw="$sw p$p=$(reg $((0x0e + 0x20 * p)))"; done
  echo "switch:   $sw"
  have=$(ipacm_routes) || have=
  echo "clients on the untagged port:"
  clients | while read -r mac ip; do
    if [ -z "$have" ]; then s="(IPACM state unreadable)"
    elif echo "$have" | grep -qx "$ip"; then s="offloaded"
    else s="NOT in IPACM -> run: offload.sh relearn $ip"; fi
    echo "  $ip  $mac  $s"
  done
  echo "recent log:"; tail -n 8 $LOG 2>/dev/null | sed 's/^/  /'
}

case "$1" in
  daemon)  daemon ;;
  boot)
    [ -f $D/ENABLED ] || exit 0
    systemctl is-active -q $UNIT && exit 0
    systemctl reset-failed $UNIT 2>/dev/null
    timeout 10 systemd-run --no-block --unit=$UNIT ${OFFLOAD_DELAY:+--setenv=OFFLOAD_DELAY=$OFFLOAD_DELAY} /bin/sh $D/offload.sh daemon > /dev/null 2>&1 ;;
  on)
    rm -f $D/DISABLED_BY_GUARD; echo 0 > $D/bootcount; touch $D/ENABLED; sync
    OFFLOAD_DELAY=${OFFLOAD_DELAY:-5} sh $D/offload.sh boot
    echo "enabled; applying in about $((${OFFLOAD_DELAY:-5} + 5)) s. Check with: sh $D/offload.sh status" ;;
  off)
    rm -f $D/ENABLED; sync
    if systemctl is-active -q $UNIT; then echo "disabled; the daemon reverts within 20 s"
    else locked revert; echo "disabled and reverted"; fi ;;
  apply)   locked apply ;;
  revert)  locked revert $2 ;;
  relearn) shift; relearn "$@" ;;
  status)  status ;;
  log)     tail -n 30 -f $LOG ;;
  *) sed -n '3,13p' $0; exit 2 ;;
esac
