#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# aod311nk-offload: IPA downloads on R1/R3/R4/R7 and an optional R1 upload trial.
# Installed to /systemrw/offload by install.sh. One script does all of the runtime work:
#
#   offload.sh status            what is on, each LAN client's offload state, recent log
#   offload.sh on | off          enable (applies within about a minute) / disable (reverts within 20 s)
#   offload.sh relearn [IP ...]  make IPACM pick up LAN clients again (this replaces replugging the cable)
#   offload.sh upload off        stop the R1 upload trial (see mac/test-upload.sh)
#   offload.sh log               follow the log
#   offload.sh boot              start the daemon as a systemd unit (ipacm.service runs this at boot)
#   offload.sh daemon            the daemon itself (started by "boot"; do not run it by hand)
#   offload.sh apply | revert [all]   low-level steps the daemon uses
#

D=/systemrw/offload
R=/run/offload
LOG=$D/offload.log
UNIT=offload-boot
DBG=/sys/kernel/debug/ipa
P=/sys/module/aod_dbpump/parameters
EOGRE_CONFIG=InternetGatewayDevice.X_ALU-COM_GRE
EOGRE_ENABLE=$EOGRE_CONFIG.Tunnel.1.Enable

# Defaults; install.sh writes the per-device values to offload.conf.
PROFILE=r1            # r1 | r3 | r4 | r7
LAN_PORTS=1       # RTL8367C LAN ports (R1: 1, R3/R4/R7: 1 2)
PUMP=1                # load aod_dbpump.ko (optional on R4; off on R7)
PUMP_PERIOD_US=200
LAN_IF=bridge0
LAN_NET=              # empty = the connected subnet of $LAN_IF
WAN_IF=               # empty = the interface of the IPv4 default route
BOOT_DELAY=45         # seconds to wait after the vendor stack is up
HEAL=1
HEAL_MBPS=5
HEALTH_UNITS=ipacm    # systemd units that must stay active
RESCUE_SSHD=0         # 1 = extra key-only sshd on :2227 in its own unit
[ -f $D/offload.conf ] && . $D/offload.conf
[ -n "$OFFLOAD_DELAY" ] && BOOT_DELAY=$OFFLOAD_DELAY

mkdir -p $R

# ---------- helpers ----------
LAST_LOG=
log() {  # consecutive identical lines are logged once (e.g. an ABORT repeated every 20 s)
  [ "$*" = "$LAST_LOG" ] && return 0
  LAST_LOG="$*"
  echo "$(date '+%F %T') $*" >> $LOG
  if [ -t 1 ]; then echo "$*"; fi
}
rotate_log() {
  [ -f $LOG ] && [ "$(wc -c < $LOG)" -gt 262144 ] && tail -c 131072 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
}
master() { m=$(readlink /sys/class/net/$1/master 2>/dev/null); echo "${m##*/}"; }
reg() { timeout 10 /usr/sbin/switch reg r $1 2>/dev/null | tail -1 | grep -oE "0x[0-9a-f]+$"; }
hex() { printf "0x%x" "$1"; }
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
  cat $DBG/ip4_rt > /dev/null 2>&1 || return 1
  out=$(dmesg | awk -v m="$mark" '
    index($0, m) {on=1; next}
    !on {next}
    /tbl_idx:/ {lan=($0 ~ /tbl_name:COMRTBLLANv4([[:space:]]|$)/); if (lan) seen=1}
    lan && /dst_addr:/ {
      for (i=1;i<=NF;i++) if ($i ~ /^dst_addr:/ && $(i+1)=="dst_addr_mask:255.255.255.255") {
        sub(/^dst_addr:/, "", $i); print $i
      }
    }
    END {if (!seen) exit 1}
  ') || return 1
  printf '%s\n' "$out"
}

# Disable the vendor's carrier profile through cfgmgr. Some releases recreate its tap
# on WAN reconnect, so also keep that tap down while it is a member of br_gre.
eogre_value() {
  local value
  value=$(timeout 5 cfgcli -g "$1" 2>/dev/null) || return 1
  printf '%s\n' "$value" | awk -F= '
    { gsub(/^[[:space:]]+|[[:space:]]+$/, "", $NF) }
    $NF ~ /^(true|false|[0-9]+)$/ { print $NF; exit }'
}

eogre_config() {
  local enabled
  enabled=$(eogre_value "$EOGRE_ENABLE")
  case "$enabled" in
    true|false) echo "$enabled" ;;
    *) [ "$(eogre_value "$EOGRE_CONFIG.TunnelNumberOfEntries")" = 0 ] && echo absent ;;
  esac
}

eogre_tap() {
  [ "$(master gretap2)" = br_gre ] || return 1
  ip -d -o link show dev gretap2 2>/dev/null | grep -qE '[[:space:]](ip6)?gretap[[:space:]]' || return 1
  cat /sys/class/net/gretap2/ifindex 2>/dev/null
}

eogre_tap_up() {
  local flags
  flags=$(cat /sys/class/net/gretap2/flags 2>/dev/null) || return 1
  [ "$((flags & 1))" = 1 ]
}

disable_eogre() {
  local tap profile
  profile=$(eogre_config) || { log "EoGRE: could not read carrier profile"; return 1; }
  if [ "$profile" = true ]; then
    if [ ! -f "$D/eogre-enabled.stock" ]; then
      touch "$D/eogre-enabled.stock" && sync || { log "EoGRE: could not record carrier profile state"; return 1; }
    fi
    if timeout 5 cfgcli -s "$EOGRE_ENABLE" false >/dev/null 2>&1 && [ "$(eogre_config)" = false ]; then
      log "EoGRE: carrier profile disabled"
    else
      log "EoGRE: could not verify carrier profile is disabled"
      return 1
    fi
  fi
  tap=$(eogre_tap) && eogre_tap_up || return 0
  printf '%s\n' "$tap" > "$R/eogre-ifindex.stock" || return 1
  if ip link set dev gretap2 down && ! eogre_tap_up; then
    log "EoGRE: br_gre carrier tap brought down"
  else
    log "EoGRE: could not bring the carrier tap down"
    return 1
  fi
}

restore_eogre() {
  local tap
  if [ -f "$D/eogre-enabled.stock" ]; then
    if [ "$(eogre_config)" != true ]; then
      timeout 5 cfgcli -s "$EOGRE_ENABLE" true >/dev/null 2>&1 || return 1
      [ "$(eogre_config)" = true ] || return 1
    fi
    rm -f "$D/eogre-enabled.stock" || return 1
    log "EoGRE: carrier profile restored"
  fi
  if [ -f "$R/eogre-ifindex.stock" ]; then
    if tap=$(eogre_tap) && [ "$tap" = "$(cat "$R/eogre-ifindex.stock")" ]; then
      ip link set dev gretap2 up || return 1
    fi
    rm -f "$R/eogre-ifindex.stock"
  fi
}

# ---------- R1 uplink ----------
# Wait for IPACM's own rules. Never bounce eth0, edit ipa_config.txt or
# install a catch-all rule to force traffic through a modem route.
UP=/sys/module/aod_ipaseq/parameters
UL_STATE=$R/upload
ul_error() { echo "upload: $*" >&2; log "upload: $*"; return 1; }

ul_platform() {
  local node s
  [ "$PROFILE" = r1 ] && [ "$(uname -r)" = 5.4.265 ] || return 1
  set -- /proc/device-tree/soc/qcom,ipa@*
  [ "$#" = 1 ] && [ -d "$1" ] || return 1
  node=$1
  [ "$(od -An -tx1 -N4 "$node/reg" | tr -d ' \n')" = 03e00000 ] &&
    [ "$(od -An -tx1 -N4 "$node/qcom,ipa-cfg-offset" | tr -d ' \n')" = 00140000 ] &&
    [ "$(od -An -tx1 -N4 "$node/qcom,ipa-hw-ver" | tr -d ' \n')" = 00000015 ] || return 1
  for s in ipa3_inc_client_enable_clks ipa3_dec_client_disable_clks; do
    grep -q " __ksymtab_$s$" /proc/kallsyms || return 1
  done
}

# The driver emits these debugfs tables to the kernel log. A fresh marker
# prevents an earlier attach's PDN or filters from satisfying this check.
ul_dump() {
  local mark="aod-upload $$ $1 $(cat /proc/uptime)"
  [ -r "$DBG/$1" ] && echo "$mark" > /dev/kmsg || return 1
  cat "$DBG/$1" >/dev/null || return 1
  dmesg | awk -v m="$mark" 'index($0,m) {seen=1; next} seen'
}

ul_pdn_mux() {
  # Match the actual rmnet address, not the interface number. Require a
  # single unambiguous PDN, with a non-reserved QMAP ID in bits 23:16.
  awk -v addr="$1" '
    /PDN [0-9]+: ip=/ {
      n++
      for (i=1; i<=NF; i++) if ($i == "ip=" addr) {
        v=tolower($(i+1))
        if (v !~ /^src_metadata=0x[0-9a-f]+0000,?$/) next
        sub(/^src_metadata=0x0*/, "", v); sub(/0000,?$/, "", v)
        if (length(v)>2) next
        for (j=1;j<=length(v);j++) mux=mux*16+index("0123456789abcdef",substr(v,j,1))-1
      }
    }
    END {if (n!=1 || mux<1 || mux>254) exit 1; print mux}'
}

ul_filters() {
  # On 464XLAT the metadata-only SRC_NAT rule must precede the generic
  # pure ACK / IPv4 routes. A UDP checksum exception has the same mux.
  awk -v val="$(printf 'val:0x%x)' "$(($1 << 16))")" -v addr="$2" '
    /ep_idx:/ {
      ep=($0 ~ /ep_idx:8 /)
      nat=ep && / act:1 rt_tbl_idx:[1-9][0-9]*[[:space:]]*$/
      exc=ep && / act:3 /
      meta=snat=0
    }
    exc && /protocol:6 tcp syn/ {syn=1}
    nat && /attrib_mask:00000200 / {meta=1}
    nat && /set metadata 1/ {snat=1}
    nat && snat && !meta && /pure_ack/ {ack=1}
    nat && snat && !meta && /mask:0xf0000000 val:0x40000000/ {generic=1}
    nat && snat && meta && /metadata: ofst:0 mask:0xff0000 / && index(tolower($0),val) && !ack && !generic {xlat=1}
    END {exit !(syn && (xlat || (addr !~ /^192\.0\.0\./ && generic)))}'
}

ul_wan() {
  local w addr
  w=$(wan_if)
  case "$w" in rmnet_data[0-9]*) ;; *) return 1 ;; esac
  addr=$(ip -4 -o addr show dev "$w" scope global | awk '$3=="inet" {split($4,a,"/"); print a[1]; exit}')
  [ -n "$addr" ] && echo "$w $addr"
}

ul_bytes() {
  # This rule sees Linux forwarding, including traffic from other clients.
  iptables -w -L FORWARD -v -x -n | awk -v l="$LAN_IF" -v w="$1" -v net="$(lan_net)" '
    $3=="ACCEPT" && $4=="all" && $6==l && $7==w && ($8==net || $8=="0.0.0.0/0") && $2~/^[0-9]+$/ {print $2; found=1; exit}
    END {if (!found) exit 1}'
}

ul_active() {
  local meta
  meta=$(cat "$UP/cur_meta" 2>/dev/null) || return 1
  [ "$(cat "$UP/reverted" 2>/dev/null)" = N ] &&
    [ "$(cat "$UP/cur_seq")" = 4 ] && [ "$(cat "$UP/cur_ucp")" = 0 ] &&
    [ "$(cat "$UP/mux_id")" = "$1" ] &&
    [ "$(( (meta >> 16) & 255 ))" = "$1" ]
}

ul_stop() {
  [ -f "$UL_STATE" ] || return 0
  if [ -d "$UP" ]; then
    rmmod aod_ipaseq || { ul_error "unload failed"; return 1; }
  fi
  rm -f "$UL_STATE"
  log "upload: CPU path ($1)"
}

ul_ready() {
  [ -f "$D/ENABLED" ] && systemctl is-active -q "$UNIT" && health_ok &&
    [ "$(master eth0)" = "$LAN_IF" ] && guard_ok || return 1
  [ ! -e /sys/class/net/gretap2 ] && [ "$(cat /sys/class/net/br_gre/carrier)" = 0 ] || return 1
  ! eogre_tap_up
}

ul_trial() {
  local wan w addr mux bytes tx nat
  ul_platform || { ul_error "requires R1 5.4.265 with IPA v5.0 and exported clock functions"; return 1; }
  [ ! -d "$UP" ] || { ul_error "aod_ipaseq already loaded"; return 1; }
  ul_ready || { ul_error "wait for a healthy download path with EoGRE down"; return 1; }
  clients | awk -v ip="$1" '$2==ip {ok=1} END {exit !ok}' ||
    { ul_error "client $1 is not on the untagged LAN"; return 1; }
  wan=$(ul_wan) || { ul_error "no IPv4 rmnet WAN"; return 1; }
  w=${wan% *}; addr=${wan#* }
  # Some R1 builds lack a readable route dump. A hardware NAT entry
  # with this client's private IP also demonstrates IPACM admission.
  nat=$(ul_dump ip4_nat | grep -E 'PDN [0-9]+: ip=|Private_IP=')
  mux=$(printf '%s\n' "$nat" | ul_pdn_mux "$addr") || { ul_error "no unique IPA NAT mux for $addr"; return 1; }
  printf '%s\n' "$nat" | grep -qF "Private_IP=$1 " || ipacm_routes | grep -qxF "$1" ||
    { ul_error "IPACM has no NAT entry or download route for $1"; return 1; }
  ul_dump ip4_flt | ul_filters "$mux" "$addr" || { ul_error "missing or mismatched ep8 SRC_NAT rules for $addr mux=$mux"; return 1; }
  bytes=$(ul_bytes "$w") && tx=$(cat "/sys/class/net/$w/statistics/tx_bytes") ||
    { ul_error "missing upload counters"; return 1; }
  [ "$wan" = "$(ul_wan)" ] || return 1
  echo "$wan $mux $bytes $tx $1" > "$UL_STATE" || return 1
  if ! insmod "$D/aod_ipaseq-r1.ko" ipa_reg_pa=0x3f40000 ep=8 mux_id="$mux" deadman_s=120 reassert=0; then
    rm -f "$UL_STATE"; ul_error "module refused ep8, see dmesg"; return 1
  fi
  ul_active "$mux" || { ul_stop "readback failed"; return 1; }
  log "upload: 120s trial on $wan mux=$mux"
  echo "Upload trial active for 120 seconds. Test from an untagged LAN client."
}

ul_check() {
  local w addr mux bytes tx client
  read -r w addr mux bytes tx client < "$UL_STATE" &&
    ul_active "$mux" && [ "$w $addr" = "$(ul_wan)" ] &&
    [ "$(master eth0)" = "$LAN_IF" ] && systemctl is-active -q ipacm && ! eogre_tap_up
}

ul_confirm() {
  local w addr mux bytes tx end sent client
  [ -f "$UL_STATE" ] && ul_check && ul_ready || return 1
  read -r w addr mux bytes tx client < "$UL_STATE" && [ "$client" = "$1" ] || return 1
  [ "$(cat "$UP/confirm")" = N ] || return 1
  end=$(ul_bytes "$w") && sent=$(cat "/sys/class/net/$w/statistics/tx_bytes") || return 1
  # Caller has completed an 8 MiB HTTP POST from the LAN. Reject resets
  # and trials in which either Linux counter saw >=10% of the body.
  awk -v a="$bytes" -v b="$end" -v x="$tx" -v y="$sent" 'BEGIN {
    if (a!~/^[0-9]+$/ || b!~/^[0-9]+$/ || x!~/^[0-9]+$/ || y!~/^[0-9]+$/) exit 1
    printf "CPU upload bytes: FORWARD %.0f, WAN TX %.0f\n",b-a,y-x
    exit !(b>=a && y>=x && b-a<838861 && y-x<838861)
  }' || return 1
  [ "$(ul_dump ip4_nat | ul_pdn_mux "$addr")" = "$mux" ] &&
    ul_dump ip4_flt | ul_filters "$mux" "$addr" && ul_check || return 1
  echo Y > "$UP/confirm" && [ "$(cat "$UP/confirm")" = Y ] && ul_check || return 1
  log "upload: confirmed on $w mux=$mux"
  echo "Upload enabled for this connection."
}

ul_watch() {
  [ -f "$UL_STATE" ] || return 0
  ul_check || ul_stop "trial expired or uplink changed"
}

upload() {
  case "$1" in
    off) ul_stop requested ;;
    bytes)
      ul_platform || { ul_error "requires R1 5.4.265 with IPA v5.0 and exported clock functions"; return 1; }
      [ ! -d "$UP" ] || { ul_error "aod_ipaseq is already loaded"; return 1; }
      ul_bytes "$(wan_if)" || ul_error "no active download setup or forwarding counter" ;;
    trial) ul_trial "$2" ;;
    confirm)
      if [ "$3" != 8388608 ] || ! ul_confirm "$2"; then
        ul_stop "upload test failed" || return 1
        ul_error "could not verify upload, leaving it on the CPU"
      fi ;;
    *) ul_error "use mac/test-upload.sh from a LAN client, or offload.sh upload off" ;;
  esac
}

ul_status() {
  local state
  [ "$PROFILE" = r1 ] || return 0
  if [ ! -f "$UL_STATE" ]; then
    if [ -d "$UP" ]; then state="unmanaged aod_ipaseq"; else state="CPU (trial available)"; fi
  elif ! ul_check; then state="expired or changed, reverting"
  elif [ "$(cat "$UP/confirm")" = Y ]; then state="confirmed for this connection"
  else state="trial (120 s timeout)"; fi
  echo "upload:   $state"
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
  [ "$(ebtables -t nat -L OFFLOAD_UNTAG 2>/dev/null | grep -cE 'RETURN|DROP')" = 4 ]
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

enable_forwarding() {
  local f w=$1
  [ -f $R/ip_forward.stock ] || cat /proc/sys/net/ipv4/ip_forward > $R/ip_forward.stock
  for f in /proc/sys/net/ipv4/ip_forward /proc/sys/net/ipv4/conf/$LAN_IF/forwarding ${w:+/proc/sys/net/ipv4/conf/$w/forwarding}; do
    if [ -f "$f" ] && [ "$(cat "$f")" != 1 ]; then
      echo 1 > "$f" && log "forwarding on: $f"
    fi
  done
}

apply() {
  local q=$1 d net w old from r m p a
  CHANGED=0
  for d in eth0 eth0.1999 $LAN_IF; do
    [ -d /sys/class/net/$d ] || { log "ABORT: $d missing"; return 2; }
  done
  [ "$(master eth0.1999)" = $LAN_IF ] || { log "ABORT: tagged port eth0.1999 is not in $LAN_IF"; return 2; }
  net=$(lan_net); [ -n "$net" ] || { log "ABORT: no IPv4 subnet on $LAN_IF"; return 2; }
  disable_eogre || { log "ABORT: offload requires the carrier EoGRE tunnel to be down"; return 2; }
  echo $net > $R/lan_net

  # 1. IPv4 forwarding. Some units boot with it off globally, and the vendor stack can switch it off
  #    on the LAN bridge alone, later than any boot script runs. Re-asserted on every pass.
  w=$(wan_if)
  enable_forwarding "$w"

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
  from=$(master eth0)
  if [ "$PROFILE" = r7 ] && [ ! -f "$R/eth0-master.stock" ]; then
    # R7 can already have both eth0 and eth0.1999 in bridge0 before offload applies.
    printf '%s\n' "${from:-none}" > "$R/eth0-master.stock" || return 1
  fi
  if [ "$from" != "$LAN_IF" ]; then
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
  enable_forwarding "$w"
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
  local f a m p r net w original current
  ul_stop revert || return 1
  [ -d /sys/module/aod_dbpump ] && echo N > $P/enable
  if ls $R/sw-*.stock > /dev/null 2>&1; then
    for f in $R/sw-*.stock; do a=${f##*/sw-}; a=${a%.stock}; /usr/sbin/switch reg w $a $(($(cat $f))) > /dev/null 2>&1; done
  elif [ "$PROFILE" != r7 ]; then
    m=0; for p in $LAN_PORTS; do m=$((m | (1 << (2 * p)))); done
    r=$(reg 1962); [ -n "$r" ] && /usr/sbin/switch reg w 1962 $((r | m)) > /dev/null 2>&1
    for p in $LAN_PORTS; do
      a=$((0x0e + 0x20 * p)); r=$(reg $a); [ -n "$r" ] && /usr/sbin/switch reg w $a $((r & ~0x10)) > /dev/null 2>&1
    done
  fi
  rm -f $R/sw-*.stock
  bridge link set dev eth0 isolated off 2>/dev/null
  bridge link set dev eth0.1999 isolated off 2>/dev/null
  current=$(master eth0)
  original=br_gre
  if [ "$PROFILE" = r7 ]; then
    original=$(cat "$R/eth0-master.stock" 2>/dev/null || echo "${current:-none}")
  fi
  if [ "$original" != "${current:-none}" ]; then
    ip link set eth0 nomaster 2>/dev/null
    if [ "$original" != none ] && [ -d "/sys/class/net/$original/bridge" ]; then
      ip link set eth0 master "$original"
    fi
  fi
  rm -f "$R/eth0-master.stock"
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
  if [ "$1" = failed ] || [ "$1" = all ] || [ ! -f "$D/ENABLED" ]; then
    restore_eogre || { log "EoGRE: restore failed; retry 'offload.sh off'"; return 1; }
  fi
}

activate_offload() {
  local rc
  apply && return 0
  rc=$?
  if [ "$rc" = 2 ]; then  # failed a prerequisite before changing the LAN
    restore_eogre || log "EoGRE: restore failed; retry 'offload.sh off'"
  else
    log "apply failed -> revert"
    revert failed
  fi
  return "$rc"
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
  locked activate_offload || return 1
  : > $R/seen
}

health_ok() {
  local u
  for u in $HEALTH_UNITS; do systemctl is-active -q $u || return 1; done
  [ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] && \
    [ "$(cat /proc/sys/net/ipv4/conf/$LAN_IF/forwarding 2>/dev/null)" = 1 ] || return 1
  [ "$PUMP" = 0 ] || [ "$(cat "$P/enable" 2>/dev/null)" = Y ]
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

  # Wait for the tagged management path and IPACM, then give the vendor stack time to settle.
  i=0
  until [ "$(master eth0.1999)" = "$LAN_IF" ] && [ -n "$(master eth0)" ] && systemctl is-active -q ipacm; do
    i=$((i + 1)); [ $i -le 60 ] || { log "vendor LAN or IPACM never came up; not applying"; return 0; }
    sleep 5
  done
  # Give cfgmgr time to initialize before disabling EoGRE and enabling the LAN path.
  remaining=$BOOT_DELAY
  while [ "$remaining" -gt 0 ] && [ -f "$D/ENABLED" ]; do
    if [ "$remaining" -le 5 ]; then sleep "$remaining"; break; fi
    sleep 5
    remaining=$((remaining - 5))
  done
  [ -f $D/ENABLED ] || { log "disabled; exit"; return 0; }

  # Boot-loop guard. Counted only now, right before the first risky step, and cleared after 3 healthy
  # minutes; so power cuts and short boots no longer trip it. 3 failures in a row -> stays off.
  n=$(($(cat $D/bootcount 2>/dev/null || echo 0) + 1)); echo $n > $D/bootcount; sync
  if [ $n -gt 3 ]; then
    rm -f $D/ENABLED; touch $D/DISABLED_BY_GUARD; sync
    log "GUARD: offload failed to stay up on 3 boots in a row; disabled. 'offload.sh on' re-enables it."
    locked restore_eogre || log "EoGRE: restore failed; retry 'offload.sh off'"
    return 0
  fi
  locked activate_offload || return 0
  applied_at=$(uptime_s)
  : > $R/seen; : > $R/verify; : > $R/bounced

  tick=0; heal_prev=; heal_hot=0; heal_last=0; heal_tries=0; quiet_logged=0
  while [ -f $D/ENABLED ]; do
    sleep 5; tick=$((tick + 1)); now=$(uptime_s)
    locked enable_forwarding "$(wan_if)"

    if [ -f "$UL_STATE" ]; then
      locked ul_watch
    fi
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
            if echo "$have" | grep -qx "$ip"; then log "client $ip: download route installed"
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
  local st w net ok sw p have mac ip s gre tap
  if [ -f $D/ENABLED ]; then st=enabled; elif [ -f $D/DISABLED_BY_GUARD ]; then st="OFF (boot guard tripped; 'offload.sh on' to retry)"; else st=off; fi
  echo "offload:  $st, daemon $(systemctl is-active $UNIT 2>/dev/null), profile $PROFILE, kernel $(uname -r)"
  w=$(wan_if); net=$(lan_net)
  echo "wan:      ${w:-none (data call down)}   lan: ${net:-?}   ip_forward=$(cat /proc/sys/net/ipv4/ip_forward) $LAN_IF.forwarding=$(cat /proc/sys/net/ipv4/conf/$LAN_IF/forwarding 2>/dev/null)"
  echo "path:     eth0 in $(master eth0)   guard $(guard_ok && echo ok || echo missing)   pump $(cat $P/enable 2>/dev/null || echo unloaded)"
  ul_status
  gre=$(eogre_config); tap=absent
  if eogre_tap >/dev/null; then tap=$(eogre_tap_up && echo up || echo down); fi
  echo "EoGRE:    carrier profile=${gre:-unavailable}   br_gre tap=$tap"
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
    elif echo "$have" | grep -qx "$ip"; then s="download route installed"
    else s="NOT in IPACM -> run: offload.sh relearn $ip"; fi
    echo "  $ip  $mac  $s"
  done
  echo "recent log:"; tail -n 8 $LOG 2>/dev/null | sed 's/^/  /'
}

auto_validate() {
  local w addr mux bytes tx client nat
  [ -f "$UL_STATE" ] && read -r w addr mux bytes tx client < "$UL_STATE" || return 1
  ul_check && ul_ready || return 1
  nat=$(ul_dump ip4_nat | grep -E 'PDN [0-9]+: ip=|Private_IP=')
  [ "$(printf '%s\n' "$nat" | ul_pdn_mux "$addr")" = "$mux" ] &&
    ul_dump ip4_flt | ul_filters "$mux" "$addr"
}

# Ask IPACM to relearn at most one missing client per pass. A MAC with
# multiple IPv4 neighbours is ambiguous to IPACM and must not be disturbed.
recover_clients() {
  local routes pairs mac ip count port now last key attempts started
  ul_ready || return 0
  routes=$(ipacm_routes) || { log "recovery: IPACM route dump unavailable"; return 0; }
  pairs=$(clients)
  [ -n "$pairs" ] || return 0
  now=$(uptime_s)
  last=$(cat "$R/recovery-last" 2>/dev/null || echo 0)
  [ "$((now - last))" -ge 60 ] || return 0
  for mac in $(printf '%s\n' "$pairs" | awk '{print $1}' | sort -u); do
    count=$(printf '%s\n' "$pairs" | awk -v m="$mac" '$1==m {print $2}' | sort -u | wc -l)
    [ "$count" -eq 1 ] || { log "recovery: $mac has multiple IPv4 neighbours; waiting"; continue; }
    ip=$(printf '%s\n' "$pairs" | awk -v m="$mac" '$1==m {print $2; exit}')
    if printf '%s\n' "$routes" | grep -qxF "$ip"; then
      rm -f "$R/recovery-$mac"
      continue
    fi
    key="$R/recovery-$mac"
    attempts=0; started=$now
    [ ! -f "$key" ] || read -r attempts started < "$key"
    if [ "$((now - started))" -ge 600 ]; then attempts=0; started=$now; fi
    [ "$attempts" -lt 3 ] || continue
    port=$(bridge fdb show br "$LAN_IF" 2>/dev/null |
      awk -v m="$mac" 'tolower($1)==m && $2=="dev" && !/permanent|self/ {print $3}')
    [ "$port" = eth0 ] || continue
    printf '%s\n' "$now" > "$R/recovery-last"
    printf '%s %s\n' "$((attempts + 1))" "$started" > "$key"
    if bridge fdb del "$mac" dev eth0 master 2>/dev/null; then
      ip neigh del "$ip" dev "$LAN_IF" 2>/dev/null || :
      ping -c 1 -W 1 -I "$LAN_IF" "$ip" >/dev/null 2>&1 || :
      log "recovery: requested neighbour relearn for $ip ($mac), attempt $((attempts + 1))"
    else
      log "recovery: FDB changed before relearn for $ip ($mac)"
    fi
    return 0
  done
}

auto() {
  local client tick
  exec 7>"$R/r1-upload-daemon.lock"
  flock -n 7 || exit 0
  trap 'locked ul_stop "service stopped"' EXIT
  trap 'exit 0' HUP INT TERM
  log "upload auto: start"
  tick=0
  while [ -f "$D/ENABLED" ] && [ -f "$D/UPLOAD_AUTO" ]; do
    if [ "$tick" -eq 0 ]; then locked recover_clients; fi
    if [ -f "$UL_STATE" ]; then
      locked auto_validate || locked ul_stop "WAN or endpoint changed"
    elif [ ! -d "$UP" ] && ul_ready; then
      client=$(clients | awk 'NR==1 {print $2; exit}')
      if [ -n "$client" ] && locked ul_trial "$client"; then
        sleep 5
        if locked auto_validate; then
          echo Y > "$UP/confirm"
          log "upload auto: enabled after configuration checks (no live transfer test)"
        else locked ul_stop "configuration changed during startup"; fi
      fi
    fi
    tick=$(( (tick + 1) % 3 ))
    sleep 20
  done
}
auto_status() {
  local routes mac ip port
  if [ ! -f "$UL_STATE" ]; then
    if [ -d "$UP" ]; then echo "upload: unmanaged module loaded"
    else echo "upload: module not active"; fi
  elif ! ul_check; then
    echo "upload: endpoint or WAN check failed"
  elif [ "$(cat "$UP/confirm")" = Y ]; then
    echo "upload: endpoint configured; individual flows not verified"
  else
    echo "upload: trial pending"
  fi
  echo "download: client routes below are configuration, not proof of traffic offload"
  if ! routes=$(ipacm_routes); then
    echo "download: IPACM route table unavailable"
    return 1
  fi
  ip -4 neigh show dev "$LAN_IF" 2>/dev/null |
    awk '$2 == "lladdr" && !/FAILED|INCOMPLETE/ {print tolower($3), $1}' |
    while read -r mac ip; do
      port=$(bridge fdb show br "$LAN_IF" 2>/dev/null |
        awk -v m="$mac" 'tolower($1)==m && $2=="dev" && !/permanent|self/ {print $3; exit}')
      if [ "$port" != eth0 ]; then
        echo "  $ip $mac port=${port:-unknown}: untagged offload unavailable"
      elif printf '%s\n' "$routes" | grep -qxF "$ip"; then
        echo "  $ip $mac port=eth0: IPACM route present"
      else
        echo "  $ip $mac port=eth0: IPACM route missing"
      fi
    done
}
case "$1" in
  auto) auto ;;
  stop) locked ul_stop requested ;;
  status) auto_status ;;
  *) echo "usage: $0 auto|stop|status" >&2; exit 2 ;;
esac
