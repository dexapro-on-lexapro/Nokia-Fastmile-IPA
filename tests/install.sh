#!/bin/sh
# Exercise selection, read-only preflight and staged upgrades in a fake router root.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp/bin:$PATH"
mkdir -p "$tmp/bin" "$tmp/run" "$tmp/proc" "$tmp/systemrw/data" "$tmp/usr/sbin"
for i in eth0 eth0.1999 bridge0; do mkdir -p "$tmp/sys/class/net/$i"; done
for c in ip bridge ebtables iptables flock systemd-run systemctl timeout netstat insmod sync; do
  printf '#!/bin/sh\necho 0x0010\n' > "$tmp/bin/$c"
done
cp "$tmp/bin/timeout" "$tmp/usr/sbin/switch"
printf '#!/bin/sh\necho 0\n' > "$tmp/bin/id"
printf '#!/bin/sh\necho "$KERNEL"\n' > "$tmp/bin/uname"
printf '#!/bin/sh\necho "0:0:755"\n' > "$tmp/bin/stat"
if ! command -v sha256sum >/dev/null; then
  printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$tmp/bin/sha256sum"
fi
chmod +x "$tmp/bin/"* "$tmp/usr/sbin/switch"
echo '00000000 T db_tx' > "$tmp/proc/kallsyms"
unit=$tmp/systemrw/data/ipacm.service
echo 'ExecStart=/usr/bin/ipacm' > "$unit"
echo "test $unit bind" > "$tmp/proc/mounts"
# Redirect the installer only; the checksummed payload must remain byte identical.
awk -v root="$tmp" '
  /^payload_offload\(\)/ {payload=1}
  !payload {
    gsub("/lib/systemd/system/ipacm.service","/systemrw/data/ipacm.service")
    gsub("/(systemrw|configs|sys/|proc/|run/|usr/sbin/switch)",root "&")
  }
  {print}' install.sh > "$tmp/install"
d=$tmp/systemrw/offload
export KERNEL
for pair in r1:265 r3:268 r4:281 r7:289; do
  rev=${pair%:*}; KERNEL=5.4.${pair#*:}
  rm -rf "$d"
  sh "$tmp/install" --check > "$tmp/log"
  [ ! -d "$d" ]
  if [ "$rev" = r1 ]; then
    mkdir "$d"
    touch "$d/r1-upload-auto.sh" "$d/UPLOAD_AUTO"
  fi
  sh "$tmp/install" install --no-start > "$tmp/log"
  grep -qx "PROFILE=$rev" "$d/offload.conf"
  if [ "$rev" = r1 ]; then
    grep -qx 'BOOT_HOOK=ipacm' "$d/offload.conf"
  else
    grep -qx 'BOOT_HOOK=aic-admin' "$d/offload.conf"
  fi
  [ -s "$d/aod_ipaseq-$rev.ko" ]
  [ ! -f "$d/ENABLED" ]
  if [ "$rev" = r7 ]; then [ ! -f "$d/aod_dbpump.ko" ]; else [ -s "$d/aod_dbpump.ko" ]; fi
  if [ "$rev" = r1 ]; then
    grep -qx 'r1 xlat' "$d/UPLOAD_AUTO"
  else
    [ ! -f "$d/UPLOAD_AUTO" ]
    echo "$rev xlat" > "$d/UPLOAD_AUTO"
  fi
  sh "$tmp/install" install --no-start > "$tmp/log"
  grep -qx "$rev xlat" "$d/UPLOAD_AUTO"
  if [ "$rev" = r1 ]; then
    [ "$(grep -c '^ExecStartPost=' "$unit")" = 1 ]
    : > "$tmp/proc/mounts"
    mkdir -p "$tmp/configs/nonpersistant"
    aic=$tmp/configs/nonpersistant/common_function.sh
    printf '#!/bin/sh\n# preserve this line\n' > "$aic"
    chmod 755 "$aic"
  else
    [ "$(grep -c 'aic-boot </dev/null' "$aic")" = 1 ]
    grep -qx '# preserve this line' "$aic"
  fi
done
KERNEL=5.4.281
sh "$tmp/install" install --no-start --no-pump > "$tmp/log"
[ ! -f "$d/UPLOAD_AUTO" ]
[ ! -f "$d/aod_dbpump.ko" ]
[ -s "$d/aod_ipaseq-r4.ko" ]
echo "Preflight, staged installs, IPACM/AIC startup, legacy migration, upgrades and pump selection passed"
