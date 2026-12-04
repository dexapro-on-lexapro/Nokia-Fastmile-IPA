#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# AOD311NK (R4) offload orchestrator. Started once per boot by ONE guarded line in /configs/.pssh_boot.sh
# (the R4 boot hook, run via /configs/nonpersistant/common_function.sh), after its sshd :2222 is up:
#   [ -f /systemrw/offload/ENABLED ] && timeout 10 systemd-run --no-block --unit=offload-boot /bin/sh /systemrw/offload/offload-boot.sh >/dev/null 2>&1
# Runs as its own systemd unit (outside nokia-app.service's cgroup, which holds sshd :22 and :2222).
#
# SSH safety:
#  - starts the rescue sshd (:2227, own unit) FIRST;
#  - waits for the stock topology AND sshd (:22 or :2222) before touching anything, then a further delay;
#  - boot counter is incremented BEFORE the module is loaded; >2 consecutive unhealthy boots -> ENABLED is
#    renamed and nothing more is applied (a crash loop therefore stops after at most 3 boots);
#  - the counter resets after 10 healthy minutes (ipacm + nokia-app active, sshd listening, pump loaded
#    unless $D/NO_PUMP);
#  - the tagged door (VLAN 1999) is never removed.
# Turn off at runtime: rm /systemrw/offload/ENABLED  (watcher reverts within about 20 s).
# Override delay for a rehearsal: OFFLOAD_DELAY=5 (environment).
D=/systemrw/offload
LOG=$D/offload-boot.log
[ -f $LOG ] && [ "$(wc -c < $LOG)" -gt 262144 ] && tail -c 131072 $LOG > $LOG.tmp && mv $LOG.tmp $LOG
exec >> $LOG 2>&1
log() { echo "$(date '+%F %T') boot: $*"; }
master() { m=$(readlink /sys/class/net/$1/master 2>/dev/null); echo "${m##*/}"; }
ssh_up() { netstat -tln 2>/dev/null | grep -qE ":(22|2222) "; }
pump_ok() { [ -f $D/NO_PUMP ] || grep -q "^aod_dbpump " /proc/modules; }

log "start pid $$ uptime $(cut -d' ' -f1 /proc/uptime)s"
sh $D/start-rescue-sshd.sh 2>&1 | tail -1
# EoGRE-off trial: health check with auto-rollback (no-op unless $D/eogre/TRIAL exists)
[ -f $D/eogre-mode.sh ] && sh $D/eogre-mode.sh bootcheck >/dev/null 2>&1 &

# wait (max 5 min) for the vendor stack: stock topology + an sshd (nokia-app :22 or .pssh_boot :2222)
i=0
while [ $i -lt 60 ]; do
  [ "$(master eth0.1999)" = bridge0 ] && [ -n "$(master eth0)" ] \
    && ssh_up && break
  i=$((i + 1)); sleep 5
done
[ $i -lt 60 ] || { log "stock topology / sshd never appeared; not applying"; exit 0; }
sleep ${OFFLOAD_DELAY:-45}
[ -f $D/ENABLED ] || { log "ENABLED absent; exit"; exit 0; }

# boot guard (before anything risky)
n=$(cat $D/bootcount 2>/dev/null || echo 0)
n=$((n + 1)); echo $n > $D/bootcount; sync
if [ $n -gt 2 ]; then
  mv $D/ENABLED $D/ENABLED.disabled-by-guard; sync
  log "GUARD: $((n - 1)) consecutive unhealthy boots; offload DISABLED (renamed ENABLED)"
  exit 0
fi
log "bootcount=$n; applying"

if ! sh $D/apply-offload.sh; then
  log "apply failed -> revert"
  sh $D/revert-offload.sh
  exit 0
fi

# Per-client bounce: after a boot IPACM only gives dummy NAT (Private_IP=192.0.0.2, CPU path, ~6 Mbit/s) to a
# client until a revert + re-apply happens AFTER that client has been seen on the untagged port (reboot 4:
# a blind bounce before the client appeared did not help; a bounce after it did, ~330 Mbit/s). So the watcher
# bounces once per newly seen untagged MAC per boot (the client loses the untagged path for about 20 s once).
SEEN=/run/offload/seen-macs; mkdir -p /run/offload; : > $SEEN
# Keyed on MAC+IP: a known MAC with a new IP (e.g. a DHCP lease) was also left on dummy NAT until a bounce.
bounce_new_macs() {
  new=0
  for m in $(bridge fdb show dev eth0 2>/dev/null | grep -v -e permanent -e self -e "^33:33" -e "^01:" | awk '{print tolower($1)}'); do
    for ip in $(ip -4 neigh show dev bridge0 2>/dev/null | awk -v m="$m" 'tolower($3)==m && $1 ~ /^192\.168\.0\./ {print $1}'); do
      grep -qx "$m $ip" $SEEN || { echo "$m $ip" >> $SEEN; new=1; nm="$m $ip"; }
    done
  done
  [ $new = 1 ] || return 0
  [ -f $D/BOUNCE_NEW ] || { log "new untagged client $nm (auto-bounce off; not needed on R4)"; return 0; }
  log "bounce: new untagged client $nm -> revert + re-apply so IPACM offloads it"
  sh $D/revert-offload.sh; sleep 5
  sh $D/apply-offload.sh || { log "re-apply failed -> revert"; sh $D/revert-offload.sh; exit 0; }
}

# Download self-heal (plug and play). Offloaded downlink never passes through Linux, so the byte
# counter of the "WAN -> bridge0 ESTABLISHED" FORWARD rule (owned by apply-offload.sh) measures exactly
# the LAN download that Linux is forwarding itself. If it stays >= HEAL_MBPS (default 5) for 3 checks (60 s),
# IPACM has lost the client (stale IP after an address change, same MAC on both doors, ...):
#   step 1: forget the client's IPv4 neighbour entries on bridge0 -> IPACM re-learns the current IP
#           from the next ARP (no link change, nothing for the client to notice);
#   step 2 (still hot 60 s later): revert + re-apply (bounce), the same as a reboot of the offload.
# At most one action per 5 min; after 3 actions without success, back off for 30 min. All logged.
HEAL_MBPS=$(cat $D/HEAL_MBPS 2>/dev/null); HEAL_MBPS=${HEAL_MBPS:-5}
heal_prev=; heal_hot=0; heal_step=0; heal_last=0; heal_tries=0; heal_ok_logged=0; miss=
lan_dl_bytes() {
  w=$(cat /run/offload/wan 2>/dev/null); [ -n "$w" ] || { echo 0; return; }
  iptables -w -L FORWARD -v -x -n 2>/dev/null | awk -v w="$w" '$6 == w && $7 == "bridge0" && /RELATED,ESTABLISHED/ {print $2; exit}'
}
# 0 = some current untagged-side client IPv4 is missing from IPACM's LAN route table (COMRTBLLANv4).
# The IPA debugfs dumps print to the kernel log, so read it back from the tail (never clear it).
ipacm_missing_client() {
  cat /sys/kernel/debug/ipa/ip4_rt >/dev/null 2>&1
  have=$(dmesg | tail -n 400 | grep -oE "dst_addr:192\.168\.0\.[0-9]+" | cut -d: -f2 | sort -u)
  for ip in $(ip -4 neigh show dev bridge0 | awk '$1 ~ /^192\.168\.0\./ && $1 != "192.168.0.1" && /REACHABLE|STALE|DELAY|PROBE/ {print $1}'); do
    echo "$have" | grep -qx "$ip" || { miss=$ip; return 0; }
  done
  return 1
}
heal_dl() {
  [ -f $D/NO_HEAL ] && return 0
  b=$(lan_dl_bytes); b=${b:-0}
  [ -n "$heal_prev" ] || { heal_prev=$b; return 0; }
  mbps=$(( (b - heal_prev) * 8 / 20 / 1000000 )); heal_prev=$b
  [ $mbps -lt 0 ] && mbps=0     # counter reset (rules re-inserted)
  now=$(cut -d. -f1 /proc/uptime)
  if [ $mbps -ge $HEAL_MBPS ]; then
    heal_hot=$((heal_hot + 1))
  else
    heal_hot=0
    # quiet for 2 min after an action = it worked; a later incident starts with a fresh budget
    if [ $heal_tries -gt 0 ] && [ $heal_tries -lt 3 ] && [ $((now - heal_last)) -ge 120 ]; then
      log "heal: download back on the offload path after try $heal_tries"; heal_tries=0; heal_step=0
    fi
  fi
  [ $heal_hot -ge 3 ] || return 0
  # Confirm before acting: the CPU path is also used legitimately by short connections (IPACM only
  # offloads established flows), so act only if IPACM's LAN route table really lacks a current client.
  if ! ipacm_missing_client; then
    heal_hot=0
    [ "$heal_ok_logged" = 1 ] || log "heal: ${mbps} Mbit/s on the CPU path but IPACM knows every LAN client (short flows?) - no action"
    heal_ok_logged=1; return 0
  fi
  heal_ok_logged=0
  if [ $heal_tries -ge 3 ]; then
    [ $((now - heal_last)) -ge 1800 ] || return 0
    heal_tries=0; log "heal: back-off over"
  fi
  [ $((now - heal_last)) -ge 300 ] || [ $heal_step = 1 ] || return 0
  heal_last=$now; heal_hot=0; heal_tries=$((heal_tries + 1))
  if [ $heal_step = 0 ]; then
    heal_step=1
    n=0
    for ip in $(ip -4 neigh show dev bridge0 | awk '$1 ~ /^192\.168\.0\./ && $1 != "192.168.0.1" {print $1}'); do
      ip neigh del $ip dev bridge0 2>/dev/null && n=$((n + 1))
    done
    log "heal: LAN download on the CPU path (${mbps} Mbit/s for 60 s) (IPACM lacks $miss) -> step 1: forgot $n client neighbour(s) so IPACM re-learns them (try $heal_tries)"
  else
    heal_step=0
    log "heal: still on the CPU path (${mbps} Mbit/s) -> step 2: bounce (try $heal_tries)"
    sh $D/revert-offload.sh; sleep 5
    sh $D/apply-offload.sh || { log "heal: re-apply failed -> revert"; sh $D/revert-offload.sh; exit 0; }
    heal_prev=
  fi
}

# watcher: health + re-assert every 20 s while ENABLED exists (health/bootcount logic unchanged)
while [ -f $D/ENABLED ]; do
  sleep 20
  bounce_new_macs
  heal_dl
  up=$(cut -d. -f1 /proc/uptime)
  ok=1
  systemctl is-active -q ipacm || ok=0
  systemctl is-active -q nokia-app || ok=0
  ssh_up || ok=0
  pump_ok || ok=0
  if [ $ok = 1 ] && [ "$up" -ge 600 ] && [ "$(cat $D/bootcount 2>/dev/null)" != 0 ]; then
    echo 0 > $D/bootcount; sync; log "healthy for 10 min: bootcount reset"
  fi
  [ $ok = 1 ] || log "health check failed (ipacm=$(systemctl is-active ipacm) nokia-app=$(systemctl is-active nokia-app) ssh=$(netstat -tln | grep -cE ':(22|2222) ') pump=$(grep -c '^aod_dbpump ' /proc/modules) no_pump=$([ -f $D/NO_PUMP ] && echo 1 || echo 0))"
  sh $D/apply-offload.sh quiet
done
log "ENABLED removed -> revert"
sh $D/revert-offload.sh
