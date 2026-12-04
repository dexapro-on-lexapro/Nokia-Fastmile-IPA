#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Switch the AOD311NK (R4) out of Airtel's EoGRE product mode, with automatic rollback.
#   usage: eogre-mode.sh off | stock | status | bootcheck
#
# Why: EoGRE mode (QCMAP SetEoGREFeatureMode) makes
#   - the IPA driver put the eth producer (ep 8) on the uC tunnel sequencer -> every uplink frame is a
#     UCP exception (see docs/UL-OFFLOAD.md), and
#   - IPACM run gre_down()/gre_up() on every eth0 event; gre_down sets QmapID=255 and the v4 "modem UL"
#     SRC_NAT rules then fail to install (SendFilteringRuleIndex -1), so uplink stays on the CPU.
# "off" = the factory values for the two fields QCMAP sets when EoGRE is configured
# (EoGREProfile1 1->0, EoGREConfiguredForPDN 1->0) + an empty ipa_config.txt (the driver ignores an
# empty file). Takes effect at the next reboot (ipa_config.txt is read once, before the IPA FW loads).
#
# Rollback: "off" leaves a TRIAL marker. offload-boot.sh runs "bootcheck" in the background on every
# boot: with TRIAL present it waits up to 5 min for a healthy system (IPv4 default route, sshd :22 or
# :2222, ipacm + nokia-app active). Healthy -> CONFIRMED. Unhealthy, or a 3rd trial boot -> the stock
# files are restored and the router reboots. Manual undo at any time: eogre-mode.sh stock && reboot.
D=/systemrw/offload
E=$D/eogre
S=$E/stock
CFG=/systemrw/data/mobileap_cfg_460_1.xml
IPC=/systemrw/data/ipa_config.txt
LOG=$D/offload-boot.log
log() { echo "$(date '+%F %T') eogre: $*" | tee -a $LOG; }
field() { sed -n "s:.*<$1>\(.*\)</$1>.*:\1:p" $CFG | head -1; }
status() {
  echo "ipa_config.txt: '$(cat $IPC 2>/dev/null)' ($(wc -c < $IPC) bytes)"
  echo "EoGREProfile1=$(field EoGREProfile1) EoGREConfiguredForPDN=$(field EoGREConfiguredForPDN) EoGRETunneledTraffic=$(field EoGRETunneledTraffic)"
  echo "markers: $(ls $E 2>/dev/null | tr '\n' ' ')"
}
restore_stock() {
  [ -f $S/mobileap_cfg.xml ] && [ -f $S/ipa_config.txt ] || { log "no stock copies in $S"; return 1; }
  cp $S/mobileap_cfg.xml $CFG.tmp && mv $CFG.tmp $CFG
  cp $S/ipa_config.txt $IPC.tmp && mv $IPC.tmp $IPC
  rm -f $E/TRIAL $E/CONFIRMED; sync
  log "stock EoGRE config restored"
}
healthy() {
  ip -4 route show default | grep -q . || return 1
  netstat -tln 2>/dev/null | grep -qE ":(22|2222) " || return 1
  systemctl is-active -q ipacm || return 1
  systemctl is-active -q nokia-app || return 1
}

mkdir -p $E
case $1 in
  status) status ;;
  off)
    if [ ! -f $S/mobileap_cfg.xml ]; then
      mkdir -p $S && cp -p $CFG $S/mobileap_cfg.xml && cp -p $IPC $S/ipa_config.txt && sync
      log "stock copies saved: $(sha256sum $S/* | awk '{print substr($1,1,12)}' | tr '\n' ' ')"
    fi
    [ "$(field EoGREConfiguredForPDN)" = 1 ] || [ "$(field EoGREProfile1)" = 1 ] || [ -s $IPC ] || { log "already off"; status; exit 0; }
    sed -e 's:<EoGREProfile1>1</EoGREProfile1>:<EoGREProfile1>0</EoGREProfile1>:' \
        -e 's:<EoGREConfiguredForPDN>1</EoGREConfiguredForPDN>:<EoGREConfiguredForPDN>0</EoGREConfiguredForPDN>:' \
        $CFG > $CFG.tmp
    # only those two lines may differ
    n=$(diff $CFG $CFG.tmp | grep -c '^>')
    [ "$n" -le 2 ] && [ "$(grep -c '' $CFG.tmp)" = "$(grep -c '' $CFG)" ] || { rm -f $CFG.tmp; log "ABORT: unexpected diff ($n lines)"; exit 1; }
    mv $CFG.tmp $CFG
    : > $IPC.tmp && mv $IPC.tmp $IPC
    echo 0 > $E/TRIAL; rm -f $E/CONFIRMED; sync
    log "EoGRE OFF staged (reboot to apply; auto-rollback armed)"
    status ;;
  stock) restore_stock && status ;;
  bootcheck)
    [ -f $E/TRIAL ] || exit 0
    n=$(( $(cat $E/TRIAL) + 1 )); echo $n > $E/TRIAL; sync
    log "trial boot $n: ipa_config='$(cat $IPC)' Profile1=$(field EoGREProfile1) ConfiguredForPDN=$(field EoGREConfiguredForPDN)"
    if [ $n -gt 2 ]; then
      log "3rd trial boot without confirmation -> rollback + reboot"; restore_stock; sync; reboot; exit 0
    fi
    i=0; while [ $i -lt 60 ]; do healthy && break; i=$((i + 1)); sleep 5; done
    if healthy; then
      rm -f $E/TRIAL; date > $E/CONFIRMED; sync
      log "healthy after $((i * 5)) s -> CONFIRMED (ipa_config now '$(cat $IPC)', Profile1=$(field EoGREProfile1), ConfiguredForPDN=$(field EoGREConfiguredForPDN))"
    else
      log "unhealthy after 300 s (route=$(ip -4 route show default | wc -l) ipacm=$(systemctl is-active ipacm) nokia-app=$(systemctl is-active nokia-app)) -> rollback + reboot"
      restore_stock; sync; reboot
    fi ;;
  *) echo "usage: $0 off|stock|status|bootcheck"; exit 1 ;;
esac
