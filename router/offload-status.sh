#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Per-direction offload check (read-only). Run it while a LAN client downloads or uploads.
#   usage: offload-status.sh [seconds]   (default 10)
# Offloaded traffic never touches the Linux netdevs, so:
#   DL offloaded  <=> rmnet_data0 RX and eth0 TX stay near 0 while the client downloads fast
#   UL offloaded  <=> rmnet_data0 TX and eth0 RX stay near 0 while the client uploads fast
# The UCP exception counter (IPA uC handed the packet to the CPU) should stay flat once
# aod_ipaseq is active.
T=${1:-10}
W=$(cat /run/offload/wan 2>/dev/null); W=${W:-rmnet_data0}
st() { cat /sys/class/net/$1/statistics/$2 2>/dev/null || echo 0; }
ucp() { grep -oE "UCP[^0-9]*[0-9]+" /sys/kernel/debug/ipa/stats 2>/dev/null | head -1 | grep -oE "[0-9]+$" || echo NA; }
cpu() { awk '/^cpu /{print $2+$3+$4+$6+$7+$8, $5}' /proc/stat; }
irq() { awk '/eth0/{s=0; for(i=2;i<=NF;i++) if($i ~ /^[0-9]+$/) s+=$i; print s; exit}' /proc/interrupts; }

a1=$(st $W rx_bytes); a2=$(st $W tx_bytes); a3=$(st eth0 rx_bytes); a4=$(st eth0 tx_bytes)
u0=$(ucp); i0=$(irq); set -- $(cpu); b0=$1; d0=$2
sleep $T
b1=$(st $W rx_bytes); b2=$(st $W tx_bytes); b3=$(st eth0 rx_bytes); b4=$(st eth0 tx_bytes)
u1=$(ucp); i1=$(irq); set -- $(cpu); b9=$1; d9=$2
mb() { awk -v d=$(( $2 - $1 )) -v t=$T 'BEGIN{printf "%7.1f Mbit/s", d*8/t/1e6}'; }
echo "window ${T}s  (CPU path = traffic Linux forwarded itself)"
echo "  DL CPU path: $W rx $(mb $a1 $b1)   eth0 tx $(mb $a4 $b4)"
echo "  UL CPU path: $W tx $(mb $a2 $b2)   eth0 rx $(mb $a3 $b3)"
[ "$u0" != NA ] && echo "  IPA UCP exceptions: +$((u1 - u0))"
echo "  eth0 IRQs: +$((i1 - i0))   CPU busy: $(awk -v b=$((b9 - b0)) -v d=$((d9 - d0)) 'BEGIN{printf "%d%%", 100*b/(b+d)}')"
CK=/sys/kernel/debug/ipa/clk_rate
[ -f $CK ] && echo "  IPA clock: $(( $(cat $CK) / 1000000 )) MHz (v5.0: 120 svs2 / 240 svs / 500 nominal / 600 turbo)"
P=/sys/module
[ -d $P/aod_dbpump ] && echo "  pump: enable=$(cat $P/aod_dbpump/parameters/enable) period_us=$(cat $P/aod_dbpump/parameters/period_us) rings=$(cat $P/aod_dbpump/parameters/rings)"
[ -d $P/aod_ipaseq ] && echo "  ipaseq: seq=$(cat $P/aod_ipaseq/parameters/cur_seq) ucp=$(cat $P/aod_ipaseq/parameters/cur_ucp) confirm=$(cat $P/aod_ipaseq/parameters/confirm) reverted=$(cat $P/aod_ipaseq/parameters/reverted) reasserts=$(cat $P/aod_ipaseq/parameters/reasserts)"
exit 0
