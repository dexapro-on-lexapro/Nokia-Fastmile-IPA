#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Start an extra sshd on :2227 in its OWN systemd unit (offload-sshd.service), outside
# nokia-app.service's cgroup (on R4 the sshds on :22 and :2222 live there, so stopping or
# crashing nokia-app kills them; this one survives). Runtime only (gone after reboot). Idempotent.
#
# R4 specifics:
#   - /bin/kill_ssh.sh kill -9s every process matching "/usr/sbin/sshd -p", so this sshd is
#     started from a config file (-f), never with -p on its command line.
#   - keys: /configs/cert/authorized_key.root (persistent; the same key .pssh_boot.sh installs).
#   - INPUT policy is DROP and only :22/:2222 are open, so :2227 is opened here, LAN side only.
# Reachable through either LAN door: ssh -p 2227 root@192.168.0.1
PORT=2227
CONF=/run/offload/sshd-$PORT.conf
AK=/configs/cert/authorized_key.root
iptables -w -C INPUT -i br+ -p tcp --dport $PORT -j ACCEPT 2>/dev/null \
  || iptables -w -I INPUT 1 -i br+ -p tcp --dport $PORT -j ACCEPT
if netstat -tln 2>/dev/null | grep -q ":$PORT "; then echo "sshd :$PORT already listening"; exit 0; fi
[ -s $AK ] || { echo "no $AK; not starting"; exit 1; }
mkdir -p /var/run/sshd /run/offload
{
  echo "Port $PORT"
  echo "ListenAddress 0.0.0.0"
  for k in /configs/ssh/ssh_host_ed25519_key /configs/ssh/ssh_host_rsa_key; do [ -f $k ] && echo "HostKey $k"; done
  echo "AllowUsers root"
  echo "PermitRootLogin yes"
  echo "AuthorizedKeysFile $AK"
  echo "PasswordAuthentication no"
  echo "UsePAM no"
  echo "StrictModes no"
  echo "PidFile /var/run/sshd-$PORT.pid"
} > $CONF
chmod 600 $CONF
systemctl reset-failed offload-sshd 2>/dev/null
systemd-run --unit=offload-sshd -p Restart=always -p RestartSec=10 /usr/sbin/sshd -D -f $CONF
sleep 2
netstat -tln 2>/dev/null | grep ":$PORT " && echo "OK: offload-sshd on :$PORT"
