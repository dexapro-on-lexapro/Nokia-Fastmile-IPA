#!/bin/sh
# Offline. Exercise the exact runtime delivered by install.sh without touching a router.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed '/^main "\$@"/d' install.sh > "$tmp/pack"
. "$tmp/pack"
payload_offload > "$tmp/runtime"
sh -n "$tmp/runtime"
digest() {
  if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1
}
[ "$(digest < "$tmp/runtime")" = "$SUM_OFFLOAD" ]
check_module() {
  "$1" | { if command -v openssl >/dev/null; then openssl base64 -d; else base64 -d; fi; } > "$tmp/module"
  [ "$(digest < "$tmp/module")" = "$2" ]
  LC_ALL=C tr -cs ' -~' '\n' < "$tmp/module" | grep -q "^vermagic=$3 "
  case "$1" in payload_upload_*)
    LC_ALL=C tr -cs ' -~' '\n' < "$tmp/module" | grep -qx 'parmtype=mux_id:uint' ;;
  esac
}
check_module payload_ko_r1 "$SUM_265" 5.4.265
check_module payload_ko_r3 "$SUM_268" 5.4.268
check_module payload_ko_r4 "$SUM_281" 5.4.281
check_module payload_upload_r1 "$SUM_UPLOAD_R1" 5.4.265
check_module payload_upload_r3 "$SUM_UPLOAD_R3" 5.4.268
check_module payload_upload_r4 "$SUM_UPLOAD_R4" 5.4.281
check_module payload_upload_r7 "$SUM_UPLOAD_R7" 5.4.289

# Supply simulated hardware files and replace external operations at the boundary.
sed -n '/^# ---------- IPv4 uplink/,/^# ---------- apply/{p;}' "$tmp/runtime" |
  sed "s|/sys/|$tmp/sys/|g;s|/proc/|$tmp/proc/|g;s|/lib/modules/|$tmp/lib/modules/|g" > "$tmp/ul"
D=$tmp
R=$tmp/run
mkdir "$R"
UNIT=aod-offload
PROFILE=r1
BOOT_HOOK=ipacm
LAN_IF=bridge0
. "$tmp/ul"
log() { :; }
sync() { :; }
expect_fail() { if "$@" 2>"$tmp/err"; then echo "unexpected success: $*" >&2; exit 1; fi; }
mock_wan=rmnet_data1
wan_if() { echo "$mock_wan"; }
lan_net() { echo 192.168.0.0/24; }
client_ip=192.168.0.182
clients() { printf '00:11:22:33:44:44 192.168.0.77\n00:11:22:33:44:55 %s\n' "$client_ip"; }
ipacm_routes() { [ "${admitted:-1}" = 1 ] && echo "$client_ip"; }
ip() { echo "5: $mock_wan inet ${wan_ip:-192.0.0.2}/27 scope global $mock_wan"; }
master() { echo bridge0; }
guard_ok() { return 0; }
systemctl() { return 0; }
health_ok() { return 0; }
eogre_config() { echo "${gre:-false}"; }
eogre_tap_up() { return 1; }
uname() { echo "${kv:-5.4.265}"; }
count=9000000000
iptables() { echo "100 $count ACCEPT all -- bridge0 $mock_wan 192.168.0.0/24 0.0.0.0/0"; }
ul_dump() { cat "$tmp/$1"; }
insmod() {
  [ "$*" = "$D/aod_ipaseq-$PROFILE.ko ipa_reg_pa=0x3f40000 ep=8 mux_id=$expected_mux deadman_s=120 reassert=0" ] || return 1
  mkdir -p "$UP"
  echo N > "$UP/confirm"; echo N > "$UP/reverted"
  echo 4 > "$UP/cur_seq"; echo 0 > "$UP/cur_ucp"
  echo "$expected_mux" > "$UP/mux_id"; echo "$((expected_mux << 16))" > "$UP/cur_meta"
}
rmmod() { [ "$1" = aod_ipaseq ] && rm -rf "$UP"; }
node=$tmp/proc/device-tree/soc/qcom,ipa@03e00000
txfile=$tmp/sys/class/net/$mock_wan/statistics/tx_bytes
mkdir -p "$node" "$(dirname "$txfile")"
printf '\003\340\000\000' > "$node/reg"
printf '\000\024\000\000' > "$node/qcom,ipa-cfg-offset"
printf '\000\000\000\025' > "$node/qcom,ipa-hw-ver"
printf '0 r __ksymtab_ipa3_inc_client_enable_clks\n0 r __ksymtab_ipa3_dec_client_disable_clks\n' > "$tmp/proc/kallsyms"
touch "$D/ENABLED"
echo 8000000000 > "$txfile"
echo '[10.0] PDN 0: ip=192.0.0.2 src_metadata=0x10000, dst_metadata=0x0' > "$tmp/ip4_nat"
cat > "$tmp/ip4_flt" <<'RULES'
[10.0] ep_idx:8 rule_idx:2 act:3 rt_tbl_idx:-1
[10.0] close_aggr_irq_mod 1 protocol:6 tcp syn
[10.0] ep_idx:8 rule_idx:8 act:1 rt_tbl_idx:4
[10.0] attrib_mask:00000200 retain_hdr:0 eq:1
[10.0] pdn index 0, set metadata 1
[10.0] (metadata: ofst:0 mask:0xff0000 val:0x10000)
[10.0] ep_idx:8 rule_idx:9 act:1 rt_tbl_idx:2
[10.0] attrib_mask:00000001 retain_hdr:0 eq:1
[10.0] pdn index 0, set metadata 1
[10.0] pure_ack
RULES
ul_platform
PROFILE=r3; expect_fail ul_platform; PROFILE=r1
BOOT_HOOK=manual; expect_fail ul_platform; BOOT_HOOK=ipacm
PROFILE=r7; kv=5.4.289
expect_fail ul_platform
stock="$tmp/lib/modules/5.4.289/extra/rmnet_core.ko"
mkdir -p "$(dirname "$stock")"
cp "$tmp/module" "$stock"
ul_platform
printf 'BAD!' | dd of="$stock" conv=notrunc 2>/dev/null
expect_fail ul_platform
cp "$tmp/module" "$stock"
expect_fail ul_pdn_mux 192.0.0.3 < "$tmp/ip4_nat"
cat "$tmp/ip4_nat" "$tmp/ip4_nat" | expect_fail ul_pdn_mux 192.0.0.2
sed s/0x10000/0xFF0000/ "$tmp/ip4_nat" | expect_fail ul_pdn_mux 192.0.0.2
expect_fail ul_filters 2 192.0.0.2 < "$tmp/ip4_flt"
sed s/ep_idx:8/ep_idx:2/g "$tmp/ip4_flt" | expect_fail ul_filters 1 192.0.0.2
sed s/act:1/act:3/g "$tmp/ip4_flt" | expect_fail ul_filters 1 192.0.0.2
for pair in r1:265 r3:268 r4:281 r7:289; do
  PROFILE=${pair%:*}; kv=5.4.${pair#*:}
  expected_mux=1
  count=9000000000
  expect_fail upload trial 192.168.0.100
  [ ! -f "$UL_STATE" ]
  upload trial "$client_ip"
  expect_fail upload trial "$client_ip"
  ul_watch deep
  [ "$(cat "$UP/confirm")" = N ] && [ ! -f "$UL_AUTO" ]
  count=9000000040
  upload confirm "$client_ip" 8388608
  [ "$(cat "$UP/confirm")" = Y ]
  [ "$(cat "$UL_AUTO")" = "$PROFILE xlat" ]
  # Simulate a reboot with no runtime state, then delayed IPACM admission.
  rm -rf "$UP" "$UL_STATE"
  admitted=0
  ul_watch deep 2>/dev/null || :
  [ ! -d "$UP" ]
  admitted=1
  ul_watch deep
  [ "$(cat "$UP/confirm")" = N ]
  ul_watch
  [ "$(cat "$UP/confirm")" = Y ]
  mock_wan=rmnet_data0; ul_watch; [ ! -d "$UP" ]; mock_wan=rmnet_data1
  wan_ip=10.0.0.1
  ul_watch deep 2>/dev/null || :
  [ ! -d "$UP" ]
  wan_ip=192.0.0.2
  # A new mux must match both the current PDN and the ordered XLAT rules.
  for f in ip4_nat ip4_flt; do
    mv "$tmp/$f" "$tmp/$f.orig"
    sed s/0x10000/0x20000/g "$tmp/$f.orig" > "$tmp/$f"
  done
  expected_mux=2
  ul_watch deep
  ul_watch
  [ "$(cat "$UP/confirm")" = Y ]
  mv "$tmp/ip4_flt.orig" "$tmp/ip4_flt"
  ul_watch deep
  [ ! -d "$UP" ]
  mv "$tmp/ip4_nat.orig" "$tmp/ip4_nat"
  expected_mux=1
  ul_watch deep
  gre=true; ul_watch; gre=false
  [ ! -d "$UP" ]
  ul_watch deep
  upload off
  ul_watch deep
  [ ! -f "$UL_AUTO" ] && [ ! -d "$UP" ]
done
upload trial "$client_ip"
count=9010000040
expect_fail upload confirm "$client_ip" 8388608
[ ! -d "$UP" ]
upload trial "$client_ip"
echo 10 > "$txfile"
expect_fail upload confirm "$client_ip" 8388608
[ ! -d "$UP" ]
upload trial "$client_ip"
echo Y > "$UP/reverted"
ul_watch
[ ! -d "$UP" ] && [ ! -f "$UL_STATE" ]
upload trial "$client_ip"
upload off
[ ! -d "$UP" ]
[ ! -f "$UL_AUTO" ]
echo "R1/R3/R4/R7 payloads, LAN trial, reboot, WAN changes, rollback and opt-out passed"
