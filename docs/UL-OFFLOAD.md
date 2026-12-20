# Uplink offload and download headroom

## Persistent IPv4 uploads in the unified installer

Use the [LAN test in the README](../README.md#enable-persistent-uploads) with this checkout's installer. R1, R3, R4 and R7 use the same endpoint checks and separate kernel modules. The download pump is independent: R4 can run without it and R7 never loads it. The standalone scripts and R4 binary under `router/` belong to the earlier experiments below.

The daemon saves the revision and WAN type in `/systemrw/offload/UPLOAD_AUTO` only after the LAN test succeeds. `192.0.0.x` is treated as XLAT, other rmnet IPv4 addresses as native. The saved setting excludes the WAN address, mux and client. An existing legacy R1 enable flag migrates as `r1 xlat`. `upload off` clears the selection; a daemon revert or WAN change unloads the module without forgetting it.

Every 20 seconds the daemon checks whether it can restore the endpoint. It requires automatic startup, healthy downloads, EoGRE down, an admitted untagged client, a single matching NAT PDN and the expected ep 8 rules. It loads with a 120-second timeout, then checks the configuration again on the next five-second pass before confirming. Manual trials always require the LAN helper. Once active, the daemon checks the WAN and endpoint every five seconds and rechecks the PDN, filters and download prerequisites every 20 seconds. The debugfs reads print tables to the kernel log. Watch log volume during soak testing.

**Hardware limitations.** Only the older R1 service has a [documented reboot test](R1-VENDOR-INVESTIGATION.md#client-recovery-trial-on-r1-16-december-2026). R3/R4/R7 have no confirmed upload result here. R4 can lose its modem rules when eth0 leaves `br_gre`; in that case the daemon stays on the CPU. The R7 build uses 5.4.289 sources with a 5.4.281 configuration seed until a vendor config is available. It checks vermagic, `struct module` size and init/exit relocations against a stock module. Those checks cannot guarantee compatibility with every vendor change. Missing or incompatible stock modules block R7 upload activation.

### Live R1 result (2026-12-15)

On kernel `5.4.265`, both 8 MiB IPv4 HTTPS POSTs to Cloudflare returned HTTP 200. Each used untagged Ethernet. The counters cover the transfer and surrounding traffic.

| Path | Transfer rate | Linux FORWARD delta | rmnet TX delta | UCP exceptions |
| --- | ---: | ---: | ---: | ---: |
| CPU baseline | 35.2 Mbit/s | 9,626,288 B | 9,626,288 B | +7,203 |
| IPA trial | 30.7 Mbit/s | 602 B | 698 B | +0 |

The trial showed CPU bypass. It did not demonstrate a speed improvement. The baseline used the DHCP address. The trial used a different address on the same adapter after isolating the untagged link, cycling the existing download setup and relearning the client. IPACM then had a LAN route and installed a private NAT entry during the transfer. A subsequent HTTPS download succeeded and tagged management remained reachable.

The dry run found a 14-byte Ethernet header, source NAT enabled, SEQ `0x17`, UCP `0x1001f` and metadata **already** set to `0x10000`. The module switched to SEQ `4` and UCP `0`. This run did not exercise a mux correction.

The live trial loaded the packaged R1 module from temporary storage alongside the existing `offload-boot` service. Its temporary controller checked the legacy four-rule guard, the existing unrestricted LAN-to-WAN counter, an absent carrier tap and an inactive GRE bridge. The carrier profile stayed configured. The unified installer, persistent startup and behavior after WAN reconnect remain unverified on hardware.

### Activation checks

The R1 capture has an IPv4 NAT PDN for `192.0.0.2` with source metadata `0x10000`. The ep 8 filter sequence includes a SYN exception, a UDP checksum exception, an XLAT source NAT rule matching that metadata, then generic ACK and IPv4 rules. The XLAT match happens before NAT writes PDN metadata. A stale ingress mux could therefore select a different modem route. This is a hypothesis for the previous failure.

The trial reads the current rmnet address, matches a single IPA NAT PDN, and checks the ep 8 rules. It requires an untagged client with an IPACM route or private NAT entry. On a `192.0.0.x` WAN, it also requires the matching XLAT rule before the generic rules. Missing or ambiguous state leaves the CPU path intact. The trial never re-seats eth0 or rewrites the firmware's IPA configuration.

The module checks the stock sequencer, UCP command, source NAT and 14-byte Ethernet header. It sets only the mux field in the metadata register before switching sequencers. It checks readback and stops on endpoint changes. The test compares client delivery with Linux forwarding and WAN TX counters. This measures CPU bypass indirectly. It cannot establish that every flow or protocol is offloaded.

### Device test checklist

1. Capture the two transfer rates, both CPU byte deltas, and `sh /systemrw/offload/offload.sh status`. Keep other clients idle. Their uploads count toward the cutoff.
2. If the helper refuses the trial, record the exact message. For a module refusal, collect `dmesg | grep aod_ipaseq | tail -10`. For missing filters or NAT metadata, check the current data call and IPACM client admission. Avoid forcing filters or confirming by hand.
3. On success, check fresh TCP connections, DNS, a sustained upload, and downloads. Check the tagged management path too. Repeat measurements after a WAN reconnect and reboot. Run `sh /systemrw/offload/offload.sh upload off` and verify CPU uploads and download offload still work after another reboot.

### Rebuild and run offline checks

Use verified kernel.org tarballs matching the revisions being built. For R7, put the unit's decompressed `/proc/config.gz` at `kmod/r7/config-5.4.289` to replace the fallback seed. The packer updates the named modules and runtime checksum, leaving the shipped pumps and other uploads intact. Omit the revision arguments to refresh only the runtime checksum.

```sh
sh kmod/build.sh r1 /path/to/linux-5.4.265.tar.xz
sh kmod/build.sh r3 /path/to/linux-5.4.268.tar.xz
sh kmod/build.sh r4 /path/to/linux-5.4.281.tar.xz
sh kmod/build.sh r7 /path/to/linux-5.4.289.tar.xz
python3 kmod/pack-upload.py r1 r3 r4 r7
sh tests/install.sh
sh tests/ipaseq.sh
sh tests/upload.sh
sh tests/client.sh
sh tests/r1-recovery.sh
```

## Earlier investigation (2026-12-03 to 2026-12-05)

## Root cause: why upload never left the CPU

Source: CodeLinaro `dataipa` at tag `LE.UM.6.3.6.r1-10400-SDX65.0` (the same release as the `data-eth` tree the device's ioss/r8168 come from). The local checkout is `airtel-nokia-311nk/src/dataipa-LE.UM.6.3.6.r1-10400-SDX65.0`.

1. `/etc/data/ipa_config.txt` on both R1 and R4 is `eogre_tunnel:pppoe`, Airtel's stock EoGRE product config. `ipa_fws_le` writes it to `/dev/ipa` at boot.
2. `ipa3_write()` (`ipa_v3/ipa.c` ~8510) sets `eogre_tunnel_pppoe = true`. Later writes can only switch these flags on, never off.
3. `ipa3_eth_connect()` (`ipa_v3/ipa_eth_i.c:1126`) then records the Ethernet producer (RTK_ETHERNET_PROD, **ep 8**) as `client_hps_eth_index`.
4. Because of that index, `ipa3_cfg_ep_seq()` (`ipa_v3/ipa_utils.c:8522`) programs
   - `ENDP_INIT_UCP_CFG_8 = EN | 31` (`HANDLE_PPPOE_UNTAGGED_IN_TUNNEL`)
   - `ENDP_INIT_SEQ_8 = 0x17` (`DMA_UCP_2ND_PKT_PROCESS`)

   instead of the table default for `[IPA_5_0][RTK_ETHERNET_PROD]`: `0x4` (`2ND_PKT_PROCESS_PASS_NO_DEC_UCP`, the normal uplink path) and UCP off.
5. As a result, every frame from the NIC goes to the IPA microcontroller for EoGRE/PPPoE encapsulation. There is no tunnel on a Jio SIM, so the uC hands each frame to the AP with **exception 128 = UCP**.

This matches the R1 observation in `S1e-outcome.md`: every ep 8 frame, including ARP and non-IP, arrived as UCP regardless of rules. IPACM's uplink SRC_NAT filter rules on ep 8 were present but never reached, because the sequencer bypasses them. Download is unaffected because it uses the consumer pipe.

IPA version: the DT says `qcom,ipa-hw-ver = 0x15` (21 = `IPA_HW_v5_0`), `ipa-base 0x3e00000`, `qcom,ipa-cfg-offset 0x140000`. The register block therefore sits at 0x3f40000. ep 8: SEQ at +0x143C, UCP_CFG at +0x1474, HDR_METADATA at +0x141C.

IPACM can set ep 8's metadata (`IPA_IOC_WRITE_QMAPID` accepts `RTK_ETHERNET_PROD`, `ipa_utils.c:9849`), so the uplink rules that require metadata 0x10000 can match.

## Fix options

| | How | Reboot | Risk | Status |
|---|---|---|---|---|
| **A. `aod_ipaseq.ko`** (chosen for the first test) | Rewrites only ep 8's SEQ/UCP_CFG at runtime, with saved values, a dead-man and re-assert | no | low: `rmmod` restores, the dead-man restores after 300 s unless confirmed, a reboot restores everything | built, verified offline |
| B. Config | Remove `eogre_tunnel` from `ipa_config.txt` | yes, every change | IPA comes up in non-EoGRE mode; needs the persistent location of `/etc/data` on R4 and a boot-time rollback | fallback if A works but something else needs the flag cleared |

Option A also re-applies the fix if ioss reconnects the pipe (link flap), checking once a second.

## Files

- `kmod/aod_ipaseq.c`, built by `kmod/build-r4.sh` → `router/aod_ipaseq.ko` (vermagic `5.4.281 preempt mod_unload ARMv7 p2v8`, struct module 0x240/0xf4/0x200; imports include `ipa3_{inc,dec}_client_*`, exported by R4's built-in IPA, plus `arm_heavy_mb`)
- `router/load_ipaseq.sh <ko> [trial|dryrun|keep] [deadman_s]`: reads the IPA base and offset from `/proc/device-tree`, refuses unless hw-ver is 21 and the clock functions are exported
- `router/apply-offload.sh` step 6: opt-in via `/systemrw/offload/UL_OFFLOAD`. Self-test: ping a LAN client before and after loading, then confirm or unload. On failure it renames the flag to `UL_OFFLOAD.failed`.
- `router/revert-offload.sh`: unloads `aod_ipaseq` first
- `router/offload-status.sh [secs]`: per-direction CPU-path Mbit/s, UCP exception delta, eth0 IRQs, CPU busy, IPA clock, module state
- `router/diag-dump.sh [tag]`: read-only tarball (IPA/GSI debugfs, IPACM log, ioss/r8168, firewall, switch, modules)

## First device session: test plan

Every step can be undone. Do risky steps over rescue sshd :2227.

0. Copy `aod_ipaseq.ko`, `load_ipaseq.sh`, `offload-status.sh`, `diag-dump.sh`, `apply-offload.sh` and `revert-offload.sh` to `/systemrw/offload/` (tmp + mv + sha256 check).
   Then run `diag-dump.sh before`.
1. **Read-only check:** `sh load_ipaseq.sh aod_ipaseq.ko dryrun`, then `rmmod aod_ipaseq`.
   Expect `seq=0x17` (or `0x...17`) and `ucp_cfg=0x1001f`. Anything else: stop and revisit the offsets.
2. **Baseline:** run upload and download speed tests from the Mac while `offload-status.sh 15` runs. Expect UL CPU path ≈ the measured UL speed, and UCP increasing.
3. **Trial:** `sh load_ipaseq.sh aod_ipaseq.ko trial 300`. Within 5 minutes:
   - SSH still works on the tagged and untagged paths, and the Mac can browse;
   - repeat step 2. Success: UL CPU path ≈ 0 while the Mac uploads, UCP flat, CPU low;
   - if it's good: `echo Y > /sys/module/aod_ipaseq/parameters/confirm`. Otherwise do nothing; it restores itself.
4. Partial result (traffic works but the UL CPU path is still non-zero): `diag-dump.sh trial`, then look at `ipa-ip4_flt` (ep 8 rules and metadata), `cur_meta`, `ipa-ip4_nat` (UL entries for 192.168.0.x) and the IPACM log.
   The likely next lever is the ep 8 metadata (0x10000).
5. Persist: `touch /systemrw/offload/UL_OFFLOAD`. The watcher loads it with the self-test.
   Then reboot ×3 and check `offload-boot.log` shows `UL offload ON`.
6. Soak: 24 h, with periodic `offload-status.sh` checks and no oops in dmesg.

## Download: where more speed could come from

R1 reached a median of 494 Mbit/s; R4 reached 150–200 with the CPU not saturated. Ordered by evidence:

1. **Find the ceiling first.** Run `offload-status.sh` during a download.
   - If the CPU path is ≈ 0, the CPU is idle and the IPA clock is 600 MHz, the limit is the radio or cell. Compare the RSRP/SINR/bandwidth of the R4 site against R1's (n78, RSRP −70, SINR 20) before tuning anything.
2. **Uplink offload helps download too.** TCP ACKs for downloads currently go through the CPU as UCP exceptions, which adds ACK latency and jitter. With ep 8 offloaded, ACK clocking runs in hardware. Measure DL before and after step 3 above.
3. **IPA clock.** If `clk_rate` reads under 600 MHz during transfers, lower `clock_scaling_bw_threshold_{nominal,turbo}_mbps` in `/sys/kernel/debug/ipa/` (runtime only, reverts at reboot).
4. **Pump period sweep** (R1 needs the pump; on R4 it's +10–20%): try 50/100/200/400 µs via `/sys/module/aod_dbpump/parameters/period_us`, three Ookla runs each against a fixed server, and record CPU % from offload-status. Keep the smallest period that gains speed.
5. **Switch flow control.** RTL8367C showed 10k RX PAUSE frames from the host NIC on R1. With offload, check `switch esw_cnt` for PAUSE during downloads. If the counts are high, the NIC TX ring is starving, which ties back to the pump period.
6. **IPv6 (native, no CLAT).** WAN is IPv6-only with 464XLAT. IPv4 LAN traffic goes through CLAT translation. Native IPv6 on the LAN (prefix delegation or an NDP proxy) with IPA v6 routing skips that step. This is a phase 2 item.

Bufferbloat (≈300 ms loaded) can't be shaped once traffic is offloaded, so it's a trade-off and not something to fix here.

## Results on R4 (2026-12-04/05)

**Upload offload: not achieved.** Findings, in order:

1. `aod_ipaseq` behaves exactly as designed. The dry run read ep 8 as `seq=0x17 ucp=0x1001f`; the trial got UCP exceptions to 0, with DL 176 → 230 and UL 45 → 55 Mbit/s in single runs.
   Upload was still CPU-forwarded, though.
2. IPACM had dropped the IPv4 "modem UL" SRC_NAT rules on ep 8. Moving eth0 out of `br_gre` sends `RTM_DELLINK`. IPACM's EoGRE `gre_down()` then sets QmapID=255 before the IPv4 install runs, so `SendFilteringRuleIndex` fails.
   `router/ipacm-ul-retrigger.sh` reinstalls the rules exactly as at boot: drop eth0's 169.254.51.1, re-seat eth0, re-add the address.
3. With those rules installed and `aod_ipaseq` loaded, every IPv4 flow dies after its SYN. IPA SRC-NATs the packets into the modem's upload tables, and the modem (464XLAT) drops them. IPA's drop counters stay at 0.
   The probe is in `router/ul-hw-probe.sh`.
4. Turning EoGRE off in the config (`router/eogre-mode.sh`) doesn't work, so don't retry it:
   - Nokia `AICAction`/`CellularWanMgr` creates ip6gretap `gretap2` at runtime, which brings IPACM back into GRE mode anyway;
   - `cfgmgr` restores `ipa_config.txt`;
   - the files must keep `radio:radio 0755`, and a `root:root 0640` copy caused reboot loops.
5. Native LAN IPv6 (`router/lan-ipv6.sh`) works, but isn't offloaded. On XLAT PDNs IPACM keeps its v6 offload-prefix slot at the dummy `0xFFFFFFFF…`, and the v6 route bounce is ignored ("xlat v4 pdn active").
   The script is left off. The untagged guard allows ND/RS and 2000::/3 for it.

**Download offload: plug and play.**

- **Fix:** the vendor stack turns `net.ipv4.conf.bridge0.forwarding` off on every boot. LAN traffic then gets EHOSTUNREACH while everything looks healthy. `apply-offload.sh` now enforces it, and the watcher re-checks every 20 s.
- **WAN interface:** it follows the IPv4 default route (`rmnet_data0` or `rmnet_data1`). `$D/WAN_IF` overrides it.
- **Self-heal in `offload-boot.sh`:**
  - Trigger: LAN download stays on the CPU path (FORWARD `WAN→bridge0 ESTABLISHED` byte counter) at ≥ `HEAL_MBPS` (default 5) for 60 s.
  - Confirm: IPACM's `COMRTBLLANv4` lacks a current client IP.
  - Action: step 1 forgets that client's neighbour entries, step 2 bounces.
  - Limits: at most 1 action per 5 min, 30 min back-off after 3 tries. `$D/NO_HEAL` disables it.
- **Boot delay:** 120 s → 45 s.
- **Hands-off reboot test:** internet on the LAN 146 s after the router went down; one flow 127.5 Mbit/s with 0.0 Mbit/s on the CPU path; 4 streams 205.6 Mbit/s.
- **Client side:**
  - keep one IP per MAC: the VLAN service off, en5 static .182 (the same IP as the tagged door) or DHCP;
  - put USB LAN first in the service order, so macOS falls back to Wi-Fi by itself when it's unplugged.
- **Testing notes:**
  - Cloudflare `__down` (429) and OVH both throttled repeated downloads; Hetzner `fsn1-speed` worked.
  - Never flood ICMP through the LAN while testing: it hung IPACM's conntrack listener, and only a reboot fixed it.

## Persistent R1 legacy service (2026-12-16)

The live R1 uses the legacy `offload-boot.sh` service. Its startup script now launches `r1-upload-auto.sh` when `/systemrw/offload/UPLOAD_AUTO` exists. The original startup script is saved as `offload-boot.sh.before-upload-auto`. The controller waits for an untagged client with an IPA route or NAT entry, checks the R1 hardware, WAN address, mux and filters, and loads the module. After a further configuration check it confirms the module automatically. This automatic confirmation does not perform a LAN upload test.

The controller checks the WAN, endpoint and IPA filters every 20 seconds and unloads its module if these checks fail. A 120-second kernel timeout protects the initial unconfirmed activation. It resumes attempts while the enable flags remain present. The module is automatically enabled only after the download service is active. It may wait indefinitely for a client route.

Live activation was verified with an 8 MiB HTTPS POST. HTTP returned 200 and the Linux upload forwarding counter increased by 1,322 bytes. The boot hook and shell syntax were inspected. A reboot test has not been performed.

To disable upload offload without disabling download offload, remove `/systemrw/offload/UPLOAD_AUTO` and stop `r1-upload-auto.service`. The controller unloads the upload module when it exits. The source for the legacy controller is `legacy/r1-upload-auto.sh`.
