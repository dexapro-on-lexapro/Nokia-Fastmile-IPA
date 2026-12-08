# AOD311NK IPA offload

This turns on IPA hardware offload for downlink traffic on the Airtel/Nokia **AOD311NK** 5G ODU (Qualcomm SDX65).
LAN download speed goes from about 40 Mbit/s, with the CPU stuck at 100% softirq, to about 500 Mbit/s.

## R4 branch

This branch ports the R1 work to the **R4** hardware revision.

**Status (2026-11-29): working and persistent on R4.** Three reboots in a row came up offloaded with no manual step and no bounce: 4-stream download 197 / 133 Mbit/s (and 149–203 in other runs) with **0 MB** of the download passing through the router kernel (`rmnet_data0` rx counter), SSH :22/:2222/:2227 up, no oops. Upload still goes through the CPU.

**Root cause of the earlier post-reboot failures** (and probably R1's "client must arrive after a bounce"): stock R4 is an L2 **EoGRE bridge** (`mobileap_cfg.xml` `EoGREConfig`, `ipa_config.txt` `eogre_tunnel:pppoe`) and never routes the LAN. Its vendor firewall differs from boot to boot: some boots have `FORWARD -i bridge0 -j DROP` near the top, some have no `MASQUERADE` on `rmnet_data0`. LAN connections then never reach ESTABLISHED, IPACM's conntrack listener never sees a usable SNAT flow, it adds no NAT entry (`Private IP: 192.168.0.182`), and traffic either fails or stays on the CPU. `apply-offload.sh` now owns these rules (FORWARD LAN→WAN + replies, nat LAN MASQUERADE, all at the top, re-asserted every 20 s).

Debugging notes: IPACM logs to `/run/data/ipa/ipacm_log.txt`, a 2 MB **ring buffer** (about 4–5 minutes; read it right after the event and order it by timestamp). Offload check: compare bytes a LAN client received with `/sys/class/net/rmnet_data0/statistics/rx_bytes`; offloaded traffic does not show up there.

### R4 daily use

- Router: nothing to do after a reboot; `offload-boot.sh` applies about 2 minutes after boot. Off: `rm /systemrw/offload/ENABLED` (reverts within 20 s).
- Mac: `router-mode.sh untagged` (internet via the ODU, Wi-Fi second) or `tagged` (management only, Wi-Fi first). No bounce is needed any more (`BOUNCE=1` still does one). During the ~2 minutes after a router reboot, before the offload applies, the untagged path has no connectivity.

### R4 measurements

**R4 baseline (2026-11-29, stock path with forwarding enabled by hand):** 32–34 Mbit/s down (router CPU 92–100% busy, 60–89% softirq), 45 Mbit/s up.

**R4 step 3a (untagged path, no pump, 2026-11-29):** Ookla 95 / 144 / 131 Mbit/s down, 24–35 Mbit/s up, router CPU mostly 20–40% with low softirq during download (downlink offloaded).

**R4 step 3c (pump on, 200 µs, 2026-11-29):** module loads cleanly (`db_tx` inside the 2nd `rtl8168_request_event` ioremap, ~5000 rings/s, no oops). Ookla auto-server 118 / 179 / 132 Mbit/s down. A/B against one server:

| pump | DL Mbit/s | UL Mbit/s | loaded DL latency |
|---|---|---|---|
| off | 183.4 | 9.9 | 319 ms |
| on | 195.1 | 17.8 | 306 ms |
| off | 155.6 | 20.9 | 269 ms |
| on | 201.6 | 8.5 | 271 ms |

On R4 the pump is optional: offload already works without it (unlike R1, where it was the fix), and it adds maybe 10–20% on download. Router CPU is not saturated during download, so the remaining limit is outside the CPU (radio/cell or the IPA path). Upload (CPU path) varies 8–35 Mbit/s with or without the pump.

| | R1 | R4 | Change on this branch |
|---|---|---|---|
| Kernel | 5.4.265 | 5.4.281 (clang 10) | `aod_dbpump.ko` rebuilt with `kmod/build-r4.sh` against R4's `/proc/config.gz` (`kmod/r4/config-5.4.281`). vermagic `5.4.281 preempt mod_unload ARMv7 p2v8`; all 14 imports exported by R4. |
| `struct module` | 0x240, init 0xf4, exit 0x200 | same (from R4's `r8168_ioss.ko`) | `fix_this_module.sh` unchanged |
| `net.ipv4.ip_forward` | on | **off**, so LAN clients have no internet | apply sets 1, revert restores the saved stock value |
| LAN jack switch port | port 1 (0x7AA bit 2, PORT1_MISC 0x2E) | **port 2** (`switch iso`: port 0 = uplink, 1 and 2 = LAN; Mac on 2). Stock PORTn_MISC 0x4c80 | per-port read-modify-write on all `LAN_PORTS` (default `1 2`, override in `/systemrw/offload/LAN_PORTS`): `0x7AA &= ~(1<<2p)`, `(0x0E+0x20p) \|= 0x10`; stock values saved in `/run/offload/sw-*.stock` |
| sshd cgroup | `ipacm.service` | `nokia-app.service` (:22 and :2222) | health check also requires `nokia-app`; never restart it |
| sshd killer | — | `/bin/kill_ssh.sh` `kill -9`s any `/usr/sbin/sshd -p …` | rescue sshd :2227 starts with `-f <config>` |
| Rescue key | `/configs/ssh/authorized_keys` | missing; `/configs/cert/authorized_key.root` | rescue sshd uses that; :2227 opened in INPUT on `br+` only |
| SSH firewall | only from .182 | :22/:2222 open to the LAN (`br+`) | — |
| Boot hook | `/systemrw/pwn.sh` | `/configs/.pssh_boot.sh` (via `common_function.sh`) | launch line goes there |
| Vendor firewall | — | EoGRE bridge mode; per boot `FORWARD -i bridge0 -j DROP` and/or no `MASQUERADE` | apply owns FORWARD LAN↔WAN + nat MASQUERADE at the top; apply/revert serialised with `flock` |
| NIC | r8168, MSI-X off | r8168 `8.051.02-b22_q0-RSS`, IOSS maps RX/TX events, `eth0-0` MSI firing | the pump may be unnecessary: `touch /systemrw/offload/NO_PUMP` to test without it |

## Why the speed was capped

- The stock LAN uses tagged VLAN 1999, so all traffic goes through the single Cortex-A7 CPU.
- With offload turned on, IPA only learns that a TX finished when the r8168 interrupt handler rings `db_tx`.
  Offloaded traffic raises almost no interrupts, so downloads slowed to a trickle.

## The fix

1. **Untagged path.** `eth0` joins `bridge0` untagged. `eth0.1999` stays as the management path. Both ports are set to `isolated on`.
2. **Switch registers (RTL8367C).** Set `0x7AA = 0x10` (accept untagged) and `0x2E = 0x4890` (egress keep). They are re-applied every 20 s.
3. **`aod_dbpump.ko`.** A kernel thread that writes `1` to `db_tx` every 200 µs.
4. **Firewall.** Accept `rmnet_data0 → bridge0` ESTABLISHED/RELATED traffic at the top of FORWARD, plus an ebtables guard on `eth0`.

## Files

| Path | Purpose |
|---|---|
| `router/apply-offload.sh` / `revert-offload.sh` | Turn offload on or off. Safe to run more than once. |
| `router/offload-boot.sh` | Runs at boot: starts rescue sshd :2227, waits for the stock setup, boot-loop guard, watcher. |
| `router/bounce.sh` | Reverts and re-applies offload so IPACM picks up a new client. |
| `router/load_dbpump.sh`, `aod_dbpump.ko` | Load the doorbell module, taking its addresses from `/proc/kallsyms`. |
| `router/start-rescue-sshd.sh` | Spare sshd on :2227 in its own systemd unit. |
| `kmod/` | Module source. R4: `kmod/build-r4.sh <linux-5.4.281.tar.xz>` (Docker). R1: build against vanilla 5.4.265, then run `fix_this_module.sh` (the device's `struct module` is 0x240 bytes). |
| `mac/router-mode.sh` | Moves the Mac/PC between `tagged` and `untagged` and triggers the bounce. |
| `package/` | **The installer** (`install.sh`, `push.sh`) and the runtime script `offload.sh` (daemon, status, on/off, relearn). Replaces everything above in `router/` and `mac/`. |

## Install

`package/` installs the offload for both R1 and R4 with one command. It replaces the scripts in
`router/` and `mac/`, which are kept for reference only. Why the old scripts needed cable
replugging and stopped working after some hours is explained in
[docs/BUGS-AND-FIXES.md](docs/BUGS-AND-FIXES.md).

You need root SSH access to the ODU. This repo does not cover how to get it.

From a Mac or Linux computer connected to the ODU:

```sh
sh package/push.sh root@192.168.0.1                       # add SSH_OPTS="-p 2222" for another port
```

Or by hand. On Windows, copy the folder with WinSCP in SCP mode, then:

```sh
scp -O -r package root@192.168.0.1:/tmp/aod311nk-offload
ssh root@192.168.0.1 sh /tmp/aod311nk-offload/install.sh
```

The installer checks the firmware (R1 kernel 5.4.265 / R4 5.4.281), picks the matching pump
module and adds one line to the boot hook (`/configs/.pssh_boot.sh` or `/systemrw/pwn.sh`; use
`--hook FILE` for another one). It upgrades an install of the older scripts in place. Then plug
your computer or router into the ODU LAN port with plain Ethernet and DHCP: no VLAN, no fixed
IP, no replugging.

```sh
sh /systemrw/offload/offload.sh status       # per-client offload state, routing, pump, log
sh /systemrw/offload/offload.sh off | on
sh /systemrw/offload/offload.sh relearn      # what used to need a cable replug (the daemon does it itself)
sh /tmp/aod311nk-offload/install.sh uninstall
```

After editing anything in `package/`, regenerate the checksums:
`cd package && find . -type f ! -name SHA256SUMS | sed 's#^./##' | sort | xargs shasum -a 256 > SHA256SUMS`

## Cautions

- R1 (old scripts): the router only accepts SSH from `192.168.0.182`. Keep the Mac/PC on that address. (Artifact of my own device. Change scripts accordingly to reflect your own IP address.)
- R1: never restart `ipacm.service`, because sshd on :22 runs inside its cgroup. R4: the same applies to `nokia-app.service`. Use :2227 for risky changes.
- Upload still goes through the CPU, and loaded latency is about 330 ms (bufferbloat).

## Result

Median of 15 Ookla runs: **494 Mbit/s down**, 65 Mbit/s up, 0% loss.

## License

[GPL-2.0](LICENSE). The kernel module (`kmod/aod_dbpump.c`) is GPL-2.0, as required for an in-kernel module, and the scripts are under the same license.
Provided as is, with no warranty. Use it on your own device at your own risk. Changing the router may void its warranty or break your service terms.
