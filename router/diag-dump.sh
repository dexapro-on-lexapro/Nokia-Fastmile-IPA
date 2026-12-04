#!/bin/sh
# SPDX-License-Identifier: GPL-2.0
# One-shot, read-only diagnostic bundle for the offload work. Writes /systemrw/offload/diag-<date>.tgz
# (pull it with scp). Nothing on the router is changed except that file.
#   usage: diag-dump.sh [tag]
TAG=${1:-snap}
O=/tmp/diag-$TAG-$(date +%Y%m%d-%H%M%S); mkdir -p $O
c() { f=$1; shift; timeout 20 "$@" > $O/$f 2>&1; }
cf() { [ -e "$2" ] && timeout 20 cat "$2" > $O/$1 2>&1; }

c uname.txt uname -a
c uptime.txt cat /proc/uptime
c modules.txt cat /proc/modules
c interrupts.txt cat /proc/interrupts
c softirqs.txt cat /proc/softirqs
c stat.txt cat /proc/stat
c netdev.txt cat /proc/net/dev
c ip-addr.txt ip addr
c ip-route.txt ip route show table all
c ip-rule.txt ip rule
c bridge-link.txt bridge -d link
c fdb.txt bridge fdb show
c neigh.txt ip neigh
c iptables.txt iptables-save -c
c ip6tables.txt ip6tables-save -c
c ebtables.txt ebtables -t nat -L --Lc
c conntrack-count.txt cat /proc/sys/net/netfilter/nf_conntrack_count
c sysctl-fwd.txt sh -c 'for f in /proc/sys/net/ipv4/ip_forward /proc/sys/net/ipv6/conf/all/forwarding; do echo "$f $(cat $f)"; done'
cf ipa_config.txt /etc/data/ipa_config.txt
cf IPACM_cfg.xml /etc/data/ipa/IPACM_cfg.xml
cf mobileap_cfg.xml /etc/data/mobileap_cfg.xml
c mounts.txt cat /proc/self/mountinfo

# IPA / GSI debugfs (read-only files only)
D=/sys/kernel/debug/ipa
for f in stats hdr proc_ctx ip4_flt ip6_flt ip4_rt ip6_rt ip4_nat ipv6ct active_clients msg \
         gsi_stats eth_stats eth_client_stats general_stats; do
  cf ipa-$f.txt $D/$f
done
cf ipa-ep8-reg.txt $D/ep_reg
# IPACM ring log (2 MB, ~5 min)
cf ipacm_log.txt /run/data/ipa/ipacm_log.txt
cf ipacm_log_var.txt /var/run/data/ipa/ipacm_log.txt
# IOSS + r8168
cf ioss-log.txt /sys/kernel/debug/ipc_logging/ioss/log
cf ioss-prio-log.txt /sys/kernel/debug/ipc_logging/ioss_prio/log
for f in /proc/net/r8168/eth0/debug/*; do
  case $f in *cdt*|*test*) continue ;; esac
  [ -f "$f" ] && cf r8168-$(basename $f).txt $f
done
c vmallocinfo-r8168.txt sh -c 'grep -E "rtl8168|ioss|ipa" /proc/vmallocinfo'
# our modules
for m in aod_dbpump aod_ipaseq; do
  [ -d /sys/module/$m ] && c mod-$m.txt sh -c "cd /sys/module/$m/parameters && grep . *"
done
c dmesg.txt dmesg
c offload-boot-log.txt tail -n 400 /systemrw/offload/offload-boot.log
# switch (cheap reads only; never 'mac tbl' here)
c switch-iso.txt timeout 10 /usr/sbin/switch iso
c switch-port.txt timeout 10 /usr/sbin/switch port dump
c switch-cnt.txt timeout 10 /usr/sbin/switch esw_cnt

OUT=/systemrw/offload/diag-$TAG-$(date +%Y%m%d-%H%M%S).tgz
tar -czf $OUT -C /tmp $(basename $O) && rm -rf $O
ls -l $OUT
