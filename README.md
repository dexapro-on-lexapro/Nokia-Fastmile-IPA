# Nokia FastMile IPA

`install.sh` installs IPA download offload and experimental **persistent IPv4 upload offload** on the Nokia FastMile. It selects the modules and LAN settings from the running kernel. Downloads start normally. To enable uploads, [run the LAN test once](#enable-persistent-uploads). A passing test saves the setting across reboots, WAN reconnects and same-revision installer upgrades.

Only the [legacy R1 setup](docs/R1-VENDOR-INVESTIGATION.md#client-recovery-trial-on-r1-16-december-2026) has demonstrated CPU bypass after reboot on hardware. The unified installer has been tested offline. Earlier R4 trials stalled IPv4 connections. The R7 module uses the R4 kernel configuration as a starting point and checks a stock R7 module's layout before loading. See [checks and limitations](docs/UL-OFFLOAD.md).

| Revision | Kernel | Default switch ports | Startup |
| --- | --- | --- | --- |
| R1 | `5.4.265` | `1` | Automatic via the stock IPACM service |
| R3 | `5.4.268` | `1 2` | Automatic via the firmware's AIC startup extension |
| R4 | `5.4.281` | `1 2` | Automatic via the AIC startup extension on stock firmware |
| R7 | `5.4.289` | `1 2` | IPACM or AIC when available |

## Install on the 5G unit

Copy this version of `install.sh` onto the unit. Run these commands in the unit's root shell from the directory containing the installer.

```sh
/bin/sh ./install.sh --check &&
/bin/sh ./install.sh install
```

`--no-start` stages the installation for later activation with `/bin/sh /systemrw/offload/offload.sh on`. `--lan-ports "2"` overrides the switch ports. R7 uses the IPA download path without the doorbell pump. On R4, pass `--no-pump` to select that mode.

Before applying offload, the daemon verifies that the carrier EoGRE profile is disabled or absent and brings down its `gretap2` interface on `br_gre` if present. Startup stops if the daemon cannot verify the profile or bring down the tap. The daemon keeps the tap down if firmware recreates it. Turning off offload or uninstalling restores the carrier setting if the installer changed it. Carrier PPPoE service that relies on this tunnel is unavailable while offload is active.

## Verify the installation

Give offload about 30 seconds to apply, then run:

```sh
/bin/sh /systemrw/offload/offload.sh status
cat /proc/sys/net/ipv4/ip_forward
cat /proc/sys/net/ipv4/conf/bridge0/forwarding
```

Look for `daemon active`, `download route installed` beside LAN clients with an IPA route, and `1` for both forwarding values. The EoGRE status line shows the carrier profile setting and whether the tap is absent, down, or up. With the pump selected, `path` shows `pump Y`.

## Enable persistent uploads

Check that `--check` reports automatic startup. With manual startup, the download path still works, but the upload test refuses to start. An upgrade from the legacy R1 controller keeps its existing `UPLOAD_AUTO` selection for XLAT.

Use a quiet network and keep a recovery path available. This test changes the Ethernet producer for **all LAN clients** and may interrupt connectivity. It sends two 8 MiB POSTs of zero bytes to an HTTPS endpoint you choose. Use a server that accepts the full body and returns HTTP 2xx without a redirect.

From a Mac or Linux computer on the untagged Ethernet LAN, supply the router's root SSH destination, the computer's LAN IPv4 address and the upload URL. Use one IPv4 address per Ethernet MAC during the test. A tagged VLAN on the same adapter can move the client between bridge ports. Use the same SSH setup you use to reach the unit. Replace the example values.

```sh
sh mac/test-upload.sh root@192.168.0.1 192.168.0.182 https://your-server.example/upload
```

The helper checks that the first upload crosses the router CPU, starts a 120-second trial and repeats the upload. It confirms only after the full second POST succeeds and both Linux upload counters see less than 10% of the body. If the test fails, it requests rollback. If SSH drops, the module restores the previous settings when the unconfirmed trial expires.

In the unit's root shell, run `/bin/sh /systemrw/offload/offload.sh status`. Look for `upload:   endpoint configured` and a saved scope such as `persistence=r4 xlat`. On reboot the daemon waits for an untagged client and matching IPACM rules. Automatic restoration checks the configuration without sending another POST. The status line describes the endpoint; individual flows can still use the CPU.

To switch just uploads back to the CPU and clear the saved confirmation:

```sh
/bin/sh /systemrw/offload/offload.sh upload off
```

`offload.sh off` suspends both directions and retains the upload setting for `offload.sh on`. After changing firmware revision or switching between XLAT and native IPv4, clear the old selection with `upload off` and repeat the LAN test.

## Startup after reboot

R3, R4 and R7 use the IPACM boot service when the persistent bind mount is present. Otherwise the installer uses the firmware's AIC startup extension and creates its own entry when the slot is empty. If the preflight reports manual startup on a firmware variant, start offload after reboot with:

```sh
/bin/sh /systemrw/offload/offload.sh boot
```

## Uninstall

Run this command in the unit's root shell from the directory containing the installer.

```sh
/bin/sh ./install.sh uninstall
```
