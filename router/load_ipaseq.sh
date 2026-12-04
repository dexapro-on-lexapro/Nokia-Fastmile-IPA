#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Load aod_ipaseq.ko (uplink offload: normal IPA sequencer on the RTK eth producer, ep 8).
#   usage: sh load_ipaseq.sh /path/to/aod_ipaseq.ko [dryrun|keep] [deadman_s]
#     (no mode) trial: installs, auto-restores after deadman_s (default 300) unless
#               echo Y > /sys/module/aod_ipaseq/parameters/confirm
#     dryrun    only reads ep 8's SEQ/UCP_CFG/HDR_METADATA/NAT and reports them (no writes)
#     keep      installs with confirm=Y already set (boot use, after a successful trial)
# Undo: rmmod aod_ipaseq (restores the saved registers). A reboot restores everything.
KO=${1:?ko path}; MODE=${2:-trial}; DM=${3:-300}
P=/sys/module/aod_ipaseq/parameters
grep -q "^aod_ipaseq " /proc/modules && { echo "already loaded: seq=$(cat $P/cur_seq) ucp=$(cat $P/cur_ucp)"; exit 0; }

# IPA node from the live device tree
N=$(ls -d /proc/device-tree/soc/qcom,ipa@* 2>/dev/null | head -1)
[ -n "$N" ] || { echo "no qcom,ipa node in /proc/device-tree"; exit 1; }
u32() { od -An -tx1 -j "$2" -N4 "$1" | tr -d ' \n'; }          # big-endian cell -> hex
BASE=$(u32 "$N/reg" 0)
OFS=0x40000
[ -f "$N/qcom,ipa-cfg-offset" ] && OFS=0x$(u32 "$N/qcom,ipa-cfg-offset" 0)
HWV=$([ -f "$N/qcom,ipa-hw-ver" ] && printf %d 0x$(u32 "$N/qcom,ipa-hw-ver" 0))
[ "$HWV" = 21 ] || { echo "IPA hw-ver '$HWV' is not v5.0 (21); offsets would be wrong, refusing"; exit 1; }
PA=$(printf "0x%x" $((0x$BASE + OFS)))
echo "IPA node $N base=0x$BASE cfg_offset=$OFS hw_ver=$HWV -> ipa_reg_pa=$PA"

# the module calls these; they must be exported by this kernel
for s in ipa3_inc_client_enable_clks ipa3_dec_client_disable_clks; do
  grep -q " __ksymtab_$s$" /proc/kallsyms || { echo "kernel does not export $s; refusing"; exit 1; }
done

set -- ipa_reg_pa=$PA ep=8 deadman_s=$DM
case $MODE in
  dryrun) set -- "$@" dryrun=1 ;;
  keep)   set -- "$@" confirm=1 ;;
  trial)  ;;
  *) echo "unknown mode $MODE"; exit 1 ;;
esac
echo "insmod $KO $*"
insmod "$KO" "$@" || { dmesg | grep aod_ipaseq | tail -3; exit 1; }
dmesg | grep aod_ipaseq | tail -2
echo "seq=$(cat $P/cur_seq) ucp=$(cat $P/cur_ucp) meta=$(cat $P/cur_meta) nat=$(cat $P/cur_nat)"
