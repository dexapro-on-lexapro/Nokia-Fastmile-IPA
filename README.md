# Nokia FastMile IPA

`install.sh` installs IPA hardware download offload on the Nokia FastMile and selects the module and LAN settings from the running kernel. On **R1 only**, it also installs an optional IPv4 upload trial. The module passed a [live R1 upload test](docs/UL-OFFLOAD.md#live-r1-result-2026-12-15) using the older download setup. The unified installation has only been tested offline. Downloads start normally and uploads stay on the CPU until you start the trial.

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

## Test R1 uploads

Use a quiet network and keep a recovery path available. This test changes the Ethernet producer for **all LAN clients** and may interrupt connectivity. It sends two 8 MiB POSTs of zero bytes to an HTTPS endpoint you choose. Use a server that accepts the full body and returns HTTP 2xx without a redirect.

From a Mac or Linux computer on the untagged Ethernet LAN, supply the router's root SSH destination, the computer's LAN IPv4 address and the upload URL. Use one IPv4 address per Ethernet MAC during the test. A tagged VLAN on the same adapter can move the client between bridge ports. Use the same SSH setup you use to reach the unit. Replace the example values.

```sh
sh mac/test-upload.sh root@192.168.0.1 192.168.0.182 https://your-server.example/upload
```

The helper checks that the first upload crosses the router CPU, starts a 120-second trial and repeats the upload. It confirms only after the full second POST succeeds and both Linux upload counters see less than 10% of the body. If the test fails, it requests rollback. If SSH drops, the module restores the previous settings when the unconfirmed trial expires.

In the unit's root shell, check for `upload:   confirmed for this connection` with `/bin/sh /systemrw/offload/offload.sh status`. To switch just uploads back to the CPU, run the following command.

```sh
/bin/sh /systemrw/offload/offload.sh upload off
```

A confirmation lasts for the current connection. Rebooting, reverting, or changing the WAN interface or IPv4 address ends it. See [R1 checks and troubleshooting](docs/UL-OFFLOAD.md) for the evidence to collect before testing other revisions.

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
