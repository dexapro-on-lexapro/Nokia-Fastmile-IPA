# Nokia FastMile IPA

`install.sh` installs IPA hardware download offload on the Airtel/Nokia AOD311NK. The self-contained installer selects the module and LAN settings from the running kernel.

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

Look for `daemon active`, `offloaded` beside LAN clients with an IPA route, and `1` for both forwarding values. The EoGRE status line shows the carrier profile setting and whether the tap is absent, down, or up. With the pump selected, `path` shows `pump Y`.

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
