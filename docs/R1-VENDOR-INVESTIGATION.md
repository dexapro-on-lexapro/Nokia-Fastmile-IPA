# R1 vendor offload investigation

The production implementation is not complete. This records the live evidence and the remaining dependencies. It does not establish that the public source has the exact patches or ABI used by Nokia's installed binaries.

## Live configuration

On 16 December the R1 ran kernel 5.4.265. The live IPA startup file contained `eogre_tunnel:pppoe`. IPACM's XML described `eth0` as an ODU interface and `bridge0` as virtual. GREEnabled in that XML was 0, while the Nokia carrier profile remained enabled. These settings are consumed by different components and cannot be treated as a single switch.

The active bridge had the same client MAC on `eth0.1999`, with neighbours for both 192.168.0.182 and 192.168.0.183. The untagged client route was absent. The pump and upload module were loaded. Those module states do not prove a flow is accelerated.

## Source evidence

The local SDX65 IPACM checkout is commit `a37c90aec35c9e8d2d1090f98f21818ea0e8900c`. `IPACM_Netlink.cpp` maps RTM_NEWNEIGH into IPACM's neighbour queue. In `IPACM_Neighbor.cpp`, a bridge IPv4 neighbour is matched by MAC to the cached physical interface, then an IP address event is posted. Its startup FDB scan is called from `IPACM_Main.cpp`. This explains why event ordering and port changes deserve investigation. It does not prove the exact event lost in the live incident.

The matching public data-eth release's `r8168_lib.c` maps the TX doorbell and documents that TX notification is handled by the software path. `rtl8168_lib_tx_interrupt()` rings it from that path. We have not found an independently validated interrupt-driven solution for this R1's offloaded traffic.

The matching public dataipa source sets the PPPoE EoGRE flag when the boot-time configuration is written to `/dev/ipa`, and later selects the EoGRE endpoint sequence during Ethernet pipe configuration. The examined write handler sets the flag; we have not found a supported runtime operation in these sources that clears it and safely reconfigures the active endpoint. The existing module writes IPA registers directly and is experimental.

The public IPACM build uses `FEATURE_VLAN_MPDN`, `FEATURE_EoGRE` and `FEATURE_PMIPV6` for the sdxlemur target. Replacing the live daemon requires the precise Nokia build inputs, matching headers/libraries and platform feature flags, and verification of its integration with modem and vendor services. The captured root filesystem contains runtime libraries, but that does not establish a complete or ABI-matched development sysroot.

## Implemented diagnostic improvement

`sh /systemrw/offload/r1-upload-auto.sh status` now lists the current client port and whether an IPACM route exists. It identifies the upload endpoint as configured rather than claiming each flow is offloaded. A route entry still does not prove that packets bypass Linux. Status reads IPA debugfs, which causes the driver to print the route table to the kernel log, so it is for occasional diagnosis rather than continuous polling.

The pre-existing controller still uses the experimental register module and pump. Its automatic confirmation is based on configuration checks, not an upload from a LAN client. The live controller has not been replaced or restarted for this diagnostic-only update.

## Work required before a production claim

1. Obtain the exact R1 firmware's supported SDK/BSP configuration, headers, build flags, kernel source and recovery method. Establish the supported routed Ethernet and 464XLAT configuration without breaking the carrier tunnel.
2. Build an ABI-matched IPACM and driver stack in isolation. Establish how the Ethernet TX completion is supposed to notify IPA. Exercise event ordering and client move handling under a controlled test harness.
3. Test LAN lease changes, port moves, multiple clients, TCP and UDP, NAT expiry, link/WAN reconnect, IPACM restart, failed accelerators, and fallback. Measure Linux and IPA counters and end-to-end delivery in each direction.
4. Verify repeated boots, failed boots, firmware updates and a sustained soak on the R1. Only then replace the experimental live path.

## Client recovery trial on R1, 16 December 2026

The legacy controller now checks `COMRTBLLANv4` for host routes and requests a fresh FDB and neighbour event for one eligible client at a time. It checks that the MAC is currently on untagged eth0 and has exactly one known IPv4 neighbour. It stops if the route table is unreadable, skips tagged and ambiguous clients, limits attempts to three per ten minutes per MAC, and spaces changes at least 60 seconds apart. It does not install IPA routes or NAT entries itself. IPACM must handle the resulting events.

Before reboot, the second attempt restored the missing route. An 8 MiB HTTPS upload and 20 MB download completed with the Linux FORWARD counters rising by 1,204 bytes up and 508 bytes down. Following a reboot, the legacy boot service started the controller and its first recovery attempt restored the missing route. A second transfer of the same sizes completed, with FORWARD counters rising by 1,204 bytes up and 340 bytes down. Those counters cover the test window and all traffic matching the rule.

This is one reboot and one client. Multiple IPv4 neighbours for one MAC are intentionally left untouched. The Mac was left with its VLAN service disabled and static 192.168.0.182 on the untagged USB service to prevent MAC movement during and after verification. Wi-Fi retained its prior service priority. The upload module and doorbell pump remain experimental. A longer soak, multi-client and WAN-flap testing remain necessary before claiming production reliability.
