#!/bin/sh
exec > /tmp/probe.log 2>&1
D=/sys/kernel/debug/ipa
snap() { grep -E "excp|tx_compl|wan_rx=" $D/stats | tr '\n' ' '; echo; cat $D/hw_stats/drop | tr '\n' ' ' | grep -oE "IPA_CLIENT_[A-Z0-9_]+:[^I]*drop_packet_cnt=[1-9][0-9]*" ; for i in eth0 rmnet_data0 rmnet_ipa0; do echo "$i rx=$(cat /sys/class/net/$i/statistics/rx_packets) tx=$(cat /sys/class/net/$i/statistics/tx_packets)"; done; }
echo "== before"; snap
cd /systemrw/offload && sh load_ipaseq.sh ./aod_ipaseq.ko trial 30 | tail -1
sleep 12
echo "== during (12 s)"; snap
dmesg -c >/dev/null; cat $D/ip4_nat >/dev/null 2>&1; dmesg -c | grep -E "Private_IP|Target_IP|Redirect|Entry_Index|Overall" | head -20
sleep 25
echo "== after dead-man"; snap; dmesg | grep aod_ipaseq | tail -2
