# AOD311NK offload — production plan (2026-11-30, no devices connected)

Goal: a complete, self-sustaining IPA offload solution — both directions, all clients,
no busy-wait unless justified, observable, fail-safe across reboots and firmware updates.

## Current state (what exists, R4 branch)

- **DL only.** IPA offloads downlink LAN↔WAN; upload still traverses the Cortex-A7
  (8–35 Mbit/s, CPU-bound).
- **Single client assumption.** Works cleanly for the Mac at 192.168.0.182; other clients
  get dummy NAT or the CPU path until a bounce. Auto-bounce exists but is off by default.
- **IPv4 only.** No IPv6 offload path.
- **The pump is a permanent 5 kHz kernel thread** (`aod_dbpump.ko` rings `db_tx` every
  200 µs) — on R4 it is optional (`NO_PUMP` works) and adds ~10–20% DL. It burns CPU on a
  single-core Cortex-A7 for as long as the box is up.
- **The scripts own the LAN routing.** Stock R4 is an EoGRE bridge with a boot-variable
  firewall; `apply-offload.sh` installs FORWARD/MASQUERADE and re-asserts everything every
  20 s. Revert restores stock, but "stock" for LAN clients is *no internet*.
- **Watcher health is shallow**: process liveness (ipacm, nokia-app, sshd, pump module).
  It never measures whether traffic is actually being offloaded.

## RESOLVED from source (2026-12-03): see docs/UL-OFFLOAD.md

`eogre_tunnel:pppoe` in ipa_config.txt makes the IPA driver put ep 8 (RTK eth PROD) on the EoGRE
uC sequencer (SEQ 0x17 + UCP_CFG cmd 31), so every uplink frame is a UCP exception. None of H1–H4
below; fix = `kmod/aod_ipaseq.c` (runtime, dead-man) — built, awaiting the first device test.

## Why upload stays on the CPU — original hypotheses (superseded)

H1. **IPACM never programs UL rules for the client.** It learned the DL SNAT flow
   (`Private IP: 192.168.0.182`) but may install only the DL NAT + DL route rule, leaving
   the LAN endpoint's default UL route pointing at the A7 exception path.
   Evidence: `ipacm_log.txt` lines for the client event (filter/route rule adds with
   `ipa_ifi=rmnet` vs `lan`), IPA debugfs rule dumps, whether `rmnet_data0` TX bytes rise
   during a LAN upload.
H2. **The r8168→IPA direction is never armed.** The DL path works because IPA DMAs into
   the NIC's TX ring and completion is the software `db_tx` doorbell. The UL direction
   (NIC RX → IPA WAN endpoint) needs the driver to hand frames to IPA and ring the RX
   event; the vendor driver's IOSS RX-event mapping may be set up but unused, or gated by
   a module parameter. This is the mirror image of the problem the pump solves.
   Evidence: `/sys/module/r8168*/parameters/*`, dmesg IOSS setup lines, BSP source.
H3. **IPACM's EoGRE/bridge-mode config intentionally disables UL routing.** Stock R4 never
   routes the LAN, so IPACM's WAN-UL rule installation (which normally fires on a routed
   setup) may be compiled out or config-gated.
   Evidence: read the `ipacm` binary / BSP `ipacm` source for EoGREConfig handling.
H4. **UL offload needs a HW NAT UL entry that IPACM adds only on its "full" client-add
   path**, which our bridge-topology workaround bypasses.

Resolution order: H1 → H3 → H2 (H1/H3 are checkable from logs and source; H2 needs the
BSP driver source, which is public).

## Phase 0 — source archaeology and design (now, no device)

All of this is doable without hardware:

1. **Fetch the CodeLinaro data-eth BSP sources** (`LE.UM.6.3.6`, SDX65 — the pump
   comments already cite this tree): `techpack/data-ipa` (IPA driver + IPACM userspace)
   and the Qualcomm-integrated `r8168 8.051.02-b22_q0` driver. From them:
   - how UL is supposed to enter IPA (RX event ring, `db_rx`, ioctls, module params);
   - which completion mechanism the vendor intends for DL (coalescing/MSI config that
     makes offloaded DL raise interrupts — the clean replacement for the pump);
   - IPACM's eth-client and EoGRE paths: exactly which events install UL filter/route/NAT
     rules, and what state must be true for them to fire.
2. **Extract and analyze IPACM behavior** against the R1 rootfs copy in
   `airtel-nokia-311nk/analysis/rootfs_ext/` (R4 rootfs dump queued for first connect —
   one-shot script already possible over the persistent SSH hook).
3. **Write the UL design**: decision tree over H1–H4 with the concrete rule set
   (UL filter rule on the LAN endpoint → WAN route rule with QMAP header + UL NAT entry),
   and the userspace-vs-IPACM-vs-kmod choice.
4. **Prepare a one-shot diagnostic bundle** `router/diag-dump.sh` (device side): ipacm log
   ring, IPA debugfs counters/rule dumps, `rmnet_data0` per-direction byte deltas during a
   scripted UL load, r8168 params + vmalloc/ioremap map, `switch iso` state, firewall
   snapshots. Tarball to /systemrw for pull-over-SSH. Ready before the unit is plugged in.

**Exit criteria:** UL mechanism chosen with evidence, diag bundle written, design doc in
this repo.

## Phase 1 — UL offload implementation (first connect)

Candidates, in preference order:

- **A. Native IPACM.** Arrange state (routed LAN, conntrack flows, client events) so IPACM
  programs UL rules itself. Zero custom kernel code; survives vendor logic. Verify with
  IPA counters that UL packets take the offload pipe.
- **B. Rule injector.** Small daemon (or a oneshot after client-add) calling `/dev/ipa`
  ioctls to add the UL filter/route/NAT rules IPACM would have added. Needs struct
  definitions from BSP headers; must mirror IPACM's teardown.
- **C. RX doorbell / driver enable.** If H2: extend `aod_dbpump.ko` (rename to
  `aod_ipapump.ko`) to also arm/ring the RX event, or flip the r8168 module param that
  enables the IPA UL path.
- **D. Fallback, ship regardless:** CPU-path UL tuning — GRO, irq/RPS affinity, BQL,
  socket buffer tuning — target ≥ 40–60 Mbit/s sustained UL with low CPU.

DL and UL should be validated independently: per-direction IPA pipe counters, plus the
existing `rmnet_data0` rx/tx byte-delta method.

## Phase 2 — generalization

1. **All LAN clients**, not just .182: once IPACM's event path is native (A) this comes
   free; otherwise automate per-client bounce keyed on FDB+neigh (code exists, needs
   enabling and testing with 3+ clients, including lease churn).
2. **IPv6 offload** (DL+UL, no NAT — pure route rules via IPACM's IPv6 paths). Test with
   the Jio/Airtel v6 prefix delegation; keep the tagged management path v4.
3. **ICMP, fragments, short flows:** confirm IPA exception-path behavior; ensure the CPU
   path handles exceptions correctly under the owned firewall rules.
4. **Bufferbloat:** loaded latency is ~270–330 ms. Evaluate UL shaping (cake/fq on the
   CPU path — shaping must sit before offload decision) as a flag, default documented.

## Phase 3 — replace or contain the pump

- Preferred: **fix DL completion properly** — the vendor-intended interrupt/coalescing
  config so offloaded DL raises NIC interrupts and the pump is deleted.
- If not achievable: **adaptive pump** — run only while IPA reports active offload DL
  flows (poll IPA counters at 1 Hz), sleep otherwise; netdev notifier to stop writing when
  eth0 goes down / IOSS tears down (today this is only a comment-level caveat).
- Measure: CPU%, wakeups, and idle power delta with pump on/off/adapted.

## Phase 4 — operations, observability, packaging

1. **`offload-status.sh`**: offload on/off per client and direction (from IPA counters vs
   `rmnet_data0` bytes), pump state, rule presence, boot-guard state, version.
2. **Health v2**: the watcher's 20 s check gains a measurable offload check (client
   throughput vs `rmnet_data0` counters) and auto-revert with `ENABLED.degraded` marker
   instead of silently staying in dummy-NAT mode. Extend the firewall re-assert window
   beyond ~3 min or make it permanent-but-cheap.
3. **Packaging**: `offload-install.sh` / `uninstall.sh` with checksummed, versioned
   tarball, `VERSION` file, config schema (`offload.conf`: LAN_PORTS, pump params, feature
   flags, client policy). Idempotent, safe to re-run, safe to remove.
4. **Firmware-update resilience**: keep the ACS loopback lockdown; on any `SWVersion`
   change detect it at boot, re-validate the hook chain, and log loudly. Document the
   manual recovery path.

## Phase 5 — test matrix and acceptance gates

- **Perf**: DL ≥ 400 Mbit/s median of 15 runs; UL gate set from Phase 1 evidence (target:
  offloaded or ≥ 60 Mbit/s CPU path); loaded latency recorded per config.
- **Resilience**: 10 consecutive reboots with zero manual steps; power-cut at random
  points during apply; WAN flap + APN reconnect mid-flow; 3+ client churn; `kill_ssh.sh`
  interplay; factory-adjacent endpoints untouched.
- **Soak**: 24 h mixed traffic, kmod counter growth / memory check, no oops.
- **Revert fidelity**: after `revert-offload.sh`, iptables/ebtables/switch registers and
  sysctls match a stock boot diff-empty (with the recorded caveat that stock = no LAN
  internet on R4).
- **Security**: all rules LAN-scoped (`br+`/`bridge0`), 7547 DROP persists v4+v6, no new
  WAN exposure, `/configs` perms audited.

## Risk register

| Risk | Mitigation |
|---|---|
| UL rule injection (B/C) fights IPACM on teardown or roaming | Prefer A; serialize with IPACM events; per-client add/remove mirroring |
| Pump masks a real completion bug that bites at higher load | Phase 3 measurement; adaptive mode; IPA counter validation |
| Firmware update erases hook or changes topology | boot-time SWVersion check + re-validation; boot-loop guard already stops crash loops |
| `kill_ssh.sh` sweeps a future sshd change | always start sshd with `-f <conf>` (established), :2227 for risky work |
| Factory-reset endpoints | never call `restore_web_app.cgi?restore_glb`; documented |
| Single-client DHCP changes | bounce keyed on MAC+IP already; verify in Phase 2 |

## Open questions for you

1. Target for upload: is "CPU path ≥ 60 Mbit/s" acceptable if true UL offload proves
   infeasible, or is UL offload a hard requirement?
2. Scope: multiple simultaneous LAN clients and IPv6 — in or out for v1?
3. Is the ~200 µs pump's idle CPU/power cost acceptable long-term if the adaptive version
   can't be validated before the next connect?

## Phase 0 can start now

BSP source fetching and IPACM analysis, the diag bundle script, and the UL design doc need
no hardware. Everything from Phase 1 on is queued behind the first device connection.
