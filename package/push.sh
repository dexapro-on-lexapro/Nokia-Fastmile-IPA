#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# Run on your computer (macOS/Linux): copy this package to the router and run the installer there.
#
#   sh push.sh [root@192.168.0.1] [installer options]     e.g.  sh push.sh root@192.168.0.1 --rescue-sshd
#   SSH_OPTS="-p 2222 -i ~/.ssh/mykey" sh push.sh root@192.168.0.1
#   sh push.sh root@192.168.0.1 uninstall
#
# Windows: copy the folder with WinSCP (SCP mode) to /tmp/aod311nk-offload, then in an SSH session:
#   sh /tmp/aod311nk-offload/install.sh
set -e
HOST=root@192.168.0.1
case "$1" in *@*|*.*) HOST=$1; shift ;; esac
HERE=$(cd "$(dirname "$0")" && pwd)
OPTS=${SSH_OPTS:-}
SCP_OPTS=$(echo " $OPTS" | sed 's/ -p / -P /g')   # scp spells the port option -P
echo "copying package to $HOST:/tmp/aod311nk-offload"
ssh $OPTS "$HOST" 'rm -rf /tmp/aod311nk-offload'
# -O: legacy SCP protocol (the router has no sftp-server); older scp builds do not know -O
scp -O -r $SCP_OPTS "$HERE" "$HOST:/tmp/aod311nk-offload" 2>/dev/null || scp -r $SCP_OPTS "$HERE" "$HOST:/tmp/aod311nk-offload"
ssh -t $OPTS "$HOST" sh /tmp/aod311nk-offload/install.sh "$@"
