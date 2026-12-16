#!/bin/sh
# Exercise the LAN test with no SSH or HTTP connections.
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export PATH="$tmp:$PATH" SIM="$tmp"
cat > "$tmp/ssh" <<'SH'
#!/bin/sh
echo "$*" >> "$SIM/actions"
case "$*" in
  *' upload bytes')
    if [ -f "$SIM/posted" ] && [ "$CASE" != bypass ]; then echo 8400000; else echo 0; fi ;;
  *' upload trial '*) touch "$SIM/trial" ;;
  *' upload confirm '*) [ "$CASE" != rejected ] ;;
  *' upload off') touch "$SIM/off" ;;
  *) exit 2 ;;
esac
SH
cat > "$tmp/curl" <<'SH'
#!/bin/sh
[ "$(wc -c | tr -d ' ')" = 8388608 ] || exit 1
touch "$SIM/posted"
if [ -f "$SIM/trial" ]; then
  case "$CASE" in
    interrupted) exit 28 ;;
    partial) echo '200 8192 192.168.0.182 1'; exit 0 ;;
    redirect) echo '302 8388608 192.168.0.182 1'; exit 0 ;;
  esac
fi
echo '200 8388608 192.168.0.182 1234567'
SH
chmod +x "$tmp/ssh" "$tmp/curl"
for CASE in bypass interrupted partial redirect rejected success; do
  export CASE
  rm -f "$tmp/posted" "$tmp/trial" "$tmp/off" "$tmp/actions"
  rc=0
  sh mac/test-upload.sh root@router 192.168.0.182 https://test.invalid/ >"$tmp/log" 2>&1 || rc=$?
  case "$CASE" in
    bypass) [ "$rc" != 0 ]; [ ! -f "$tmp/trial" ] ;;
    success) [ "$rc" = 0 ]; grep -q 'upload confirm' "$tmp/actions"; [ ! -f "$tmp/off" ] ;;
    *) [ "$rc" != 0 ]; [ -f "$tmp/off" ] ;;
  esac
done
echo "LAN baseline, failed transfers, rejected confirmation and success passed"
