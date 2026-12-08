#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Installer for aod311nk-offload. Run it ON THE ROUTER, as root, from the copied package folder:
#
#   sh install.sh                 install (or upgrade) and start
#   sh install.sh uninstall       stop, restore the stock LAN, remove everything
#
# Options for install:
#   --hook FILE       boot script to start from (default: detected; see below)
#   --no-pump         do not use aod_dbpump.ko (R4 only; R1 needs it)
#   --pump            use it again after an earlier --no-pump
#   --rescue-sshd     also run a key-only sshd on :2227 in its own unit
#   --lan-ports "N.." RTL8367C ports wired to the LAN jacks (default: R1 "1", R4 "1 2")
#   --no-start        install only; start later with: sh /systemrw/offload/offload.sh on
#
# Nothing on the router is changed until every check passes. Upgrading from the older scripts
# (offload-boot.sh, apply-offload.sh, ...) is handled: they are stopped, reverted and moved aside.
set -e
D=/systemrw/offload
SRC=$(cd "$(dirname "$0")" && pwd)
MARK="# aod311nk-offload"
HOOK_LINE="[ -f $D/offload.sh ] && /bin/sh $D/offload.sh boot >/dev/null 2>&1 $MARK"
KNOWN_HOOKS="/configs/.pssh_boot.sh /systemrw/pwn.sh"

say() { echo "  $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

find_hook() {
  for h in $KNOWN_HOOKS; do [ -f $h ] && { echo $h; return; }; done
}

# remove our launcher line and the launchers of the older scripts; keep the file's owner and mode
unhook() {
  h=$1; [ -f "$h" ] || return 0
  grep -qE "aod311nk-offload|offload-boot\.sh|^# offload \(aod_dbpump\)|^# AOD311NK IPA offload" "$h" || return 0
  [ -f "$h.pre-aod311nk-offload" ] || cp -p "$h" "$h.pre-aod311nk-offload"
  grep -vE "aod311nk-offload|offload-boot\.sh|^# offload \(aod_dbpump\)|^# AOD311NK IPA offload" "$h" > /tmp/.aodhook.$$
  cat /tmp/.aodhook.$$ > "$h"; rm -f /tmp/.aodhook.$$
}

hook() {  # put the launcher right after the shebang: it returns at once, and the daemon itself
          # waits for the vendor stack and sshd, so its position in the file does not matter
  h=$1
  unhook "$h"
  [ -f "$h.pre-aod311nk-offload" ] || cp -p "$h" "$h.pre-aod311nk-offload"
  { head -n 1 "$h"; echo "$HOOK_LINE"; tail -n +2 "$h"; } > /tmp/.aodhook.$$
  cat /tmp/.aodhook.$$ > "$h"; rm -f /tmp/.aodhook.$$
  grep -qF "$HOOK_LINE" "$h" || die "could not edit $h"
}

stop_old() {  # stop the running daemon (this package or the older scripts) WITHOUT reverting:
              # the new daemon takes the live state over as it is, so an SSH session that runs
              # through the offloaded port survives an upgrade
  systemctl stop aod-offload 2>/dev/null || true
  if systemctl is-active -q offload-boot 2>/dev/null; then
    say "stopping the old offload-boot daemon"
    systemctl stop offload-boot 2>/dev/null || true
  fi
  rm -f $D/ENABLED
}

uninstall() {
  [ -f $D/offload.sh ] || die "aod311nk-offload is not installed in $D"
  echo "Uninstalling aod311nk-offload"
  stop_old
  for h in $KNOWN_HOOKS $(sed -n 's/^HOOK=//p' $D/offload.conf 2>/dev/null); do unhook $h; done
  # Revert last, from a detached unit: if this SSH session runs over the offloaded port, it drops
  # when eth0 leaves the bridge, and the revert must still finish.
  T=/tmp/aod311nk-offload; rm -rf $T; mkdir -p $T
  cp $D/offload.sh $D/offload.conf $T/; cp $D/offload.log $T/ 2>/dev/null || true
  rm -rf $D; sync
  say "removed $D and the boot hook line"
  say "reverting to the stock LAN (VLAN 1999 tagged, CPU path); log: $T/offload.log"
  systemctl reset-failed aod-offload-revert 2>/dev/null || true
  systemd-run --unit=aod-offload-revert --setenv=AOD_DIR=$T /bin/sh $T/offload.sh revert all > /dev/null 2>&1 \
    || AOD_DIR=$T sh $T/offload.sh revert all
  exit 0
}

# ---------- arguments ----------
HOOK=; PUMP=; RESCUE=; PORTS=; START=1
[ "$1" = uninstall ] && uninstall
[ "$1" = install ] && shift
while [ $# -gt 0 ]; do
  case "$1" in
    --hook) HOOK=$2; shift 2 ;;
    --no-pump) PUMP=0; shift ;;
    --pump) PUMP=1; shift ;;
    --rescue-sshd) RESCUE=1; shift ;;
    --lan-ports) PORTS=$2; shift 2 ;;
    --no-start) START=0; shift ;;
    *) sed -n '3,16p' "$0"; exit 2 ;;
  esac
done

echo "aod311nk-offload installer"

# ---------- checks (read-only) ----------
[ "$(id -u)" = 0 ] || die "run as root"
for c in ip bridge ebtables iptables flock systemd-run systemctl timeout netstat awk sha256sum insmod; do
  command -v $c > /dev/null 2>&1 || die "'$c' not found on this router"
done
[ -x /usr/sbin/switch ] || die "/usr/sbin/switch (RTL8367C tool) not found; is this an AOD311NK?"
for i in eth0 eth0.1999 bridge0; do [ -d /sys/class/net/$i ] || die "interface $i missing; is this an AOD311NK?"; done
systemctl is-active -q ipacm || die "ipacm.service is not running; offload needs it"
awk '$3 == "db_tx" {f = 1} END {exit !f}' /proc/kallsyms 2>/dev/null || die "r8168 db_tx symbol not found; unsupported firmware"
( cd "$SRC" && sha256sum -c SHA256SUMS > /dev/null 2>&1 ) || die "package files are damaged or incomplete (SHA256SUMS); copy the folder again (scp -O -r)"

KV=$(uname -r)
case "$KV" in
  5.4.265*) PROFILE=r1; DEF_PORTS="1";   UNITS="ipacm" ;;
  5.4.281*) PROFILE=r4; DEF_PORTS="1 2"; UNITS="ipacm nokia-app" ;;
  *) die "kernel $KV is not a known AOD311NK firmware (R1 5.4.265, R4 5.4.281). The pump module must be rebuilt for it (kmod/)." ;;
esac
# on an upgrade, earlier choices carry over unless an option overrides them
prev() { sed -n "s/^$1=\"*\([^\"]*\)\"*$/\1/p" $D/offload.conf 2>/dev/null; }
[ -z "$PORTS" ] && PORTS=$(prev LAN_PORTS)
[ -z "$PORTS" ] && [ -s $D/LAN_PORTS ] && PORTS=$(cat $D/LAN_PORTS)       # older scripts
[ -z "$PUMP" ] && PUMP=$(prev PUMP)
[ -z "$PUMP" ] && [ -f $D/NO_PUMP ] && PUMP=0                              # older scripts
[ -z "$RESCUE" ] && RESCUE=$(prev RESCUE_SSHD)
[ -z "$HOOK" ] && [ -f "$(prev HOOK)" ] && HOOK=$(prev HOOK)
PORTS=${PORTS:-$DEF_PORTS}; PUMP=${PUMP:-1}; RESCUE=${RESCUE:-0}
for u in $UNITS; do systemctl is-active -q $u || UNITS=$(echo " $UNITS " | sed "s/ $u / /"); done
KO=$SRC/modules/$KV/aod_dbpump.ko
if [ $PUMP = 1 ]; then
  [ -f "$KO" ] || die "no aod_dbpump.ko for kernel $KV in this package"
  vm=$(tr -c '[:print:]' '\n' < "$KO" | sed -n 's/^vermagic=\([^ ]*\).*/\1/p' | head -1)
  [ "$vm" = "$KV" ] || die "module vermagic $vm does not match kernel $KV"
elif [ $PROFILE = r1 ]; then
  die "--no-pump is not possible on R1: without the pump, offloaded downloads crawl at ~20 KB/s"
fi

# SSH ports: the daemon changes nothing until one of these is listening. Include the one in use now.
SSH_PORTS="22 2222 2226"
cur=$(echo "$SSH_CONNECTION" | awk '{print $4}')
[ -n "$cur" ] && ! echo " $SSH_PORTS " | grep -q " $cur " && SSH_PORTS="$SSH_PORTS $cur"

[ -n "$HOOK" ] || HOOK=$(find_hook)
if [ -n "$HOOK" ]; then
  [ -f "$HOOK" ] || die "boot hook $HOOK does not exist"
  [ -w "$HOOK" ] || die "boot hook $HOOK is not writable"
fi
avail=$(df -k /systemrw 2>/dev/null | awk 'NR == 2 {print $4}')
[ -z "$avail" ] || [ "$avail" -gt 1024 ] || die "less than 1 MB free on /systemrw"

say "firmware:   $PROFILE (kernel $KV)"
say "LAN ports:  $PORTS    pump: $([ $PUMP = 1 ] && echo on || echo off)    health units: $UNITS"
say "boot hook:  ${HOOK:-none found (offload will not start after a reboot; see --hook)}"

# ---------- install ----------
stop_old
if ls $D/*.sh > /dev/null 2>&1 && [ ! -f $D/offload.sh ]; then
  old=$D/legacy-$(date +%Y%m%d-%H%M%S)
  mkdir -p $old
  for f in $D/*; do case "${f##*/}" in legacy-*|offload-boot.log) ;; *) mv "$f" $old/ ;; esac; done
  say "older scripts moved to $old"
fi
mkdir -p $D
put() {  # atomic copy with checksum: $1 src, $2 dst
  cp "$1" "$2.new"
  [ "$(sha256sum < "$1")" = "$(sha256sum < "$2.new")" ] || die "copy of $1 is corrupt"
  mv "$2.new" "$2"
}
put "$SRC/offload.sh" $D/offload.sh
if [ $PUMP = 1 ]; then put "$KO" $D/aod_dbpump.ko; else rm -f $D/aod_dbpump.ko; fi
[ -f $D/offload.conf ] && cp $D/offload.conf $D/offload.conf.prev
cat > $D/offload.conf.new <<EOF
# aod311nk-offload settings (written by install.sh $(date '+%F %T'); edit, then: offload.sh off; offload.sh on)
PROFILE=$PROFILE
LAN_PORTS="$PORTS"
PUMP=$PUMP
PUMP_PERIOD_US=200
LAN_IF=bridge0
LAN_NET=
WAN_IF=
BOOT_DELAY=45
HEAL=1
HEAL_MBPS=5
HEALTH_UNITS="$(echo $UNITS)"
SSH_PORTS="$SSH_PORTS"
RESCUE_SSHD=$RESCUE
HOOK=$HOOK
EOF
mv $D/offload.conf.new $D/offload.conf
echo 0 > $D/bootcount
rm -f $D/DISABLED_BY_GUARD
[ -n "$HOOK" ] && hook "$HOOK" && say "boot hook installed in $HOOK (backup: $HOOK.pre-aod311nk-offload)"
sync

if [ $START = 1 ]; then
  sh $D/offload.sh on > /dev/null
  say "started; offload is applied in about 10 s"
else
  say "installed, not started. Start with: sh $D/offload.sh on"
fi
cat <<EOF

Done. Connect your computer or router to the ODU's LAN port with a plain (untagged) Ethernet
connection and DHCP. No VLAN setup, fixed IP or replugging is needed.

  status:   sh $D/offload.sh status
  off / on: sh $D/offload.sh off | on
  remove:   sh install.sh uninstall
EOF
