# Why the old scripts misbehaved, and what `install.sh` does instead

Users reported three problems with the published scripts (`main`: `router/apply-offload.sh`, `offload-boot.sh`, `bounce.sh`, `mac/router-mode.sh`):

1. They are buggy, or simply don't work on some units.
2. Users have to unplug and replug the Ethernet cable again and again.
3. Offload stops working after a few hours.

Below, each cause is tagged by how solid the evidence is:
- **proven**: seen on a device in earlier work, recorded in this repo's commits or notes;
- **source**: read from the IPACM or kernel source matching the firmware (CodeLinaro `LE.UM.6.3.6.r1-11500-SDX65.0`);
- **inferred**: consistent with both, but not yet confirmed on a device.

## 1. Doesn't work at all on some units

| # | Cause | Evidence | Fix in `install.sh` |
|---|---|---|---|
| 1.1 | `main` ships one `aod_dbpump.ko`, built for kernel **5.4.265** (R1). R4 firmware runs 5.4.281 (R3: kernel unknown), so `insmod` fails there. `apply-offload.sh` then aborts, `offload-boot.sh` reverts, and the only trace is one line in a log file. | proven: vermagic of both modules | Modules for both kernels ship in `modules/<kernel>/`. The installer picks the one whose vermagic matches `uname -r` and refuses unknown kernels with a clear message. |
| 1.2 | **IPv4 forwarding off.** Some units boot with `net.ipv4.ip_forward=0`, and the vendor stack turns off `bridge0` forwarding on its own after boot (`EHOSTUNREACH` for LAN clients). `main` never sets either. | proven: remote R1 unit (2026-12-07); R4 (2026-12-05) | `apply` enforces global, `bridge0` and WAN forwarding on every pass (every 20 s). |
| 1.3 | **No LAN NAT/forward rules.** `main` only adds the WAN→LAN reply rule. LAN→WAN `ACCEPT` and `MASQUERADE` came from the author's private `pwn.sh`, which users don't have. Stock R4 is an L2 EoGRE bridge, and some boots carry `FORWARD -i bridge0 -j DROP`. | proven: R4 commit 0f7488a | `apply` owns all three rules plus an MSS clamp, and keeps them at the top of their chains. |
| 1.4 | **Switch registers written as absolute values for port 1 only** (`0x7AA=0x10`, `0x2E=0x4890`). R4's LAN jack is port 2 and its stock value is `0x4c80`, so on R4 the port is never opened, and other bits get overwritten. | proven: R4 port | Read-modify-write per LAN port, with stock values saved for revert. Ports are chosen by firmware (`--lan-ports` to override). |
| 1.5 | **Hard-coded `rmnet_data0`.** The data call can come up on `rmnet_data1` (seen on R4). The reply rule then matches nothing, so no replies reach the LAN. | proven: R4 | The WAN follows the IPv4 default route. When it moves, the old rules are removed. |
| 1.6 | **Mac-only client workflow.** `router-mode.sh` hard-codes `en5`, macOS service names and `192.168.0.182`. Windows/Linux users and routers behind the ODU have no equivalent, so replugging is their only option (see 2). | proven: code | Nothing is needed on the client: plain untagged Ethernet with DHCP. |
| 1.7 | `apply`, `revert` and `bounce.sh` could run at the same time (watcher vs. `bounce.sh`). Once, that recorded `ip_forward=1` as the "stock" value. | proven: commit 0f7488a | One daemon; every apply/revert holds a lock. |

## 2. "Unplug and replug the cable"

**How IPACM admits a LAN client** (source: `IPACM_Netlink.cpp` `RTM_NEWNEIGH`/`RTM_DELNEIGH`, `IPACM_Neighbor.cpp`, `IPACM_ConntrackListener.cpp`):

1. When the bridge learns the client's MAC on **eth0**, the kernel sends an FDB event (`RTM_NEWNEIGH`, family `AF_BRIDGE`, ifindex of eth0). IPACM caches MAC → eth0.
2. When the client's IPv4 neighbour entry on `bridge0` is created or changes state, IPACM matches it to the cached MAC. It then posts `IPA_NEIGH_CLIENT_IP_ADDR_ADD_EVENT`, which installs the client's LAN route and adds its IP to the conntrack listener's NAT client list.
3. From then on, the client's established flows get real NAT entries (`Private_IP=<client>`). Without step 2 they get only identity "dummy" entries (`Private_IP=192.0.0.2`) and everything stays on the CPU. That symptom was **proven** on R1.

Both steps happen only on **events**. Nothing in IPACM rescans the existing tables. So a client IPACM missed stays on the CPU path for as long as its FDB and neighbour entries live. Unplugging and replugging makes the client send DHCP and gratuitous ARP, which creates fresh events. That is why it "fixed" things, and why `bounce.sh` (eth0 leaves and rejoins the bridge, which flushes its FDB) worked only for a client that sent traffic *after* the bounce.

What makes IPACM miss a client:

| # | Trigger | Evidence |
|---|---|---|
| 2.1 | The client was already known before eth0 joined `bridge0`: it was learned on the tagged port, or before offload applied at boot. | proven: R1 "client must arrive after a bounce" |
| 2.2 | eth0 changes bridge. Each move sends `RTM_DELLINK`, which IPACM treats as "eth0 down" and drops every LAN client. The watcher re-joins eth0 whenever the vendor stack moves it back, but nobody re-announces the clients. | proven: R4 (2026-12-04 IPACM log); source |
| 2.3 | The client's FDB entry ages out (no frames for 300 s: a sleeping laptop). `RTM_DELNEIGH` on eth0 makes IPACM delete the client and its hardware NAT entries (`DelEntriesOnClntDiscon`). The client is admitted again only if a neighbour state change comes after the FDB entry is back. While download is offloaded, the kernel barely uses the client's ARP entry, so that change may not come. | source; inferred |
| 2.4 | The client gets a new IP (DHCP), or the same MAC appears on both ports (a PC with a VLAN 1999 interface and a plain one). | proven: R4 notes |

**Fix: `relearn`, done automatically.**
1. Delete the client's FDB entry on eth0 and its neighbour entry on `bridge0`.
2. Send one ping. The ARP exchange recreates both entries, in the order IPACM expects.

There's no link change, and other clients aren't affected. The daemon does this:
- for every new client (MAC+IP) on the untagged port;
- for every client after eth0 had to be re-joined to the bridge;
- for any client whose download falls back to the CPU (self-heal, see 3).

20 s after a relearn, the daemon checks IPACM's LAN route table (IPA debugfs `ip4_rt`, read back from the kernel log after a marker). If the client still isn't there, it falls back once to the old full bounce. Manual equivalent: `offload.sh relearn [IP]`.

## 3. "Stops working after a few hours"

| # | Cause | Evidence | Fix |
|---|---|---|---|
| 3.1 | On R1, LAN routing (`FORWARD ACCEPT`, `MASQUERADE`) is maintained by `pwn.sh`, but its loop runs only **15 × 20 s, about 5 minutes after boot**. When the vendor rebuilds its firewall later (WAN reconnect, firewall reload), those rules are gone for good. The offload watcher re-adds only the reply rule. | proven: `pwn.sh` source; `PLAN.md` noted the "~3 min" window | Routing is re-asserted every 20 s for as long as offload is on. |
| 3.2 | A WAN re-attach (radio drop, PDN renewal) can bring the data call up on another `rmnet_data*` (see 1.5), and can switch forwarding off again (see 1.2). | proven: R4 | Re-asserted every 20 s; the WAN follows the default route. |
| 3.3 | Clients silently fall out of IPACM (2.2 to 2.4). Nothing in `main` notices: its watcher only checks that processes are alive. | source; proven symptom | **Self-heal:** offloaded download never passes through Linux, so the byte counter of the WAN→LAN reply rule measures exactly the download Linux forwards itself. If that stays ≥ 5 Mbit/s for 60 s while IPACM lacks a current client, the daemon relearns (twice), then bounces once, then backs off for 30 min. Every action is logged. |
| 3.4 | **The boot-loop guard turns offload off for good.** The boot counter was reset only after 10 minutes of uptime *and* a passing health check. Three short boots in a row (for example, power cuts) were therefore counted as a crash loop. `ENABLED` was renamed, and offload stayed off on every later boot without any visible message. | proven: code | The counter goes up only right before the module loads (about 1–2 min into a boot), and resets 3 minutes after a healthy apply. A trip is shown in `offload.sh status`, and `offload.sh on` clears it. |
| 3.5 | `offload-boot.log` was trimmed only at boot. A watcher that logs register resets every 20 s grows it on flash with no limit. | proven: code | The log is trimmed hourly, and consecutive identical lines are written once. |

## 4. Double MASQUERADE: WARN flood in `nf_nat_setup_info`, possible resets

**Symptom (R4, 2026-12-12).** `dmesg` filled with `WARNING: ... nf_nat_setup_info+0x93c/0x944`
several times per second whenever a LAN client moved traffic, and `/log/lowSeverity` grew by
megabytes. The stack always showed `br_nf_pre_routing → ip_forward → ip_output → masquerade_tg`.
The unit reset every 10–20 min (`/configs/reboot_history`, originator `Unknown`); the kernel runs
`panic_on_oops=1` and `panic=5`, so one escalation of the WARN path is enough to reboot.

**Cause.** The vendor firewall already installs an unrestricted WAN masquerade:

```text
-A POSTROUTING -o rmnet_data0 -j MASQUERADE --random
```

The offload applied its own rule at the top of the same chain:

```text
-A POSTROUTING -s 192.168.10.0/24 -o rmnet_data0 -j MASQUERADE
```

`MASQUERADE` is a **non-terminating** nat target, so evaluation continues into the vendor rule and
`nf_nat_setup_info()` runs a second time for a conntrack that is already confirmed. That is exactly
the condition the kernel warns about. Stock firmware has only one rule and never warns; the extra
rule is only useful when the vendor rule is missing (some boots/WAN replays rebuild the chain).

**Fix.** Add the rule only when no source-unrestricted vendor rule exists, and accept either form in
`status`:

```sh
iptables -w -t nat -S POSTROUTING | grep -q "^-A POSTROUTING -o $w -j MASQUERADE" \
  || ensure_top nat POSTROUTING 1 -s $net -o $w -j MASQUERADE
```

`iptables -C ... -j MASQUERADE` cannot be used for the test: it does not match a rule that carries
`--random`, so the check must read `-S`.

**Verified on R4 (2026-12-12, after re-apply).** `dmesg | grep -c nf_nat_setup_info` = **0**,
`offload.sh status` → `routing: ok`, client `offloaded`, uptime > 2 h with no reset, and the Jio WAN
measured 5.28 MB/s (**≈42 Mbit/s** down, 5 MB upload ≈23 Mbit/s, ping ≈20 ms). Before the fix the
same unit reset every 10–20 min.

## Not changed (known limits)

- Upload defaults to the CPU until the [IPv4 LAN test](UL-OFFLOAD.md) passes. IPv6 is not offloaded.
- The pump is still a 5 kHz kernel thread (`PLAN.md` phase 3).
- A **source**/**inferred** cause becomes **proven** only after a device test. The IPACM route check in particular depends on the `ip4_rt` dump format, which was confirmed on R4 only. On R1, if the dump can't be read, the daemon falls back to the byte counter.

## Device test checklist for `install.sh` (not yet run)

1. Fresh install on R1 and on R4 over SSH on the tagged port. Then a client on the untagged port with DHCP: `status` shows `download route installed` within about 30 s, with no replug.
2. Upgrade over the old `main` (R1) and `r4` scripts, with the SSH session running through the untagged port. The session must survive.
3. A second client, a lease change, and a laptop that sleeps more than 10 minutes. Each comes back offloaded (`offload.sh log` shows `relearn` → `offloaded`).
4. `ip link set eth0 nomaster; ip link set eth0 master br_gre` (simulates the vendor). Within 20 s: re-joined, every client relearned.
5. `iptables -D FORWARD 1` and `echo 0 > /proc/sys/net/ipv4/conf/bridge0/forwarding`. Both are repaired within 20 s.
6. Three power cuts within 2 minutes of boot. The guard must not trip.
7. A 24-hour soak with a periodic download. Look for `heal:` lines and kernel-log growth from the `ip4_rt` dumps.
8. Uninstall (`... | ssh root@192.168.0.1 sh -s uninstall`) through the untagged port. The session drops, the revert still completes (`/tmp/aod311nk-offload/offload.log`), and the `ExecStartPost` line is gone from `/systemrw/data/ipacm.service`.
