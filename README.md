# Nokia FastMile IPA

`install.sh` installs IPA hardware download offload on the Airtel/Nokia AOD311NK. The self-contained installer selects the module and LAN settings from the running kernel.

| Revision | Kernel | Default switch ports | Startup |
| --- | --- | --- | --- |
| R1 | `5.4.265` | `1` | Automatic via the stock IPACM service |
| R3 | `5.4.268` | `1 2` | Automatic via the firmware's AIC startup extension |
| R4 | `5.4.281` | `1 2` | Automatic via the AIC startup extension on stock firmware |

## Install on the 5G unit

Run these commands in the unit's root shell. They download the verified installer, run the read-only preflight, and install with the pump enabled.

```sh
installer=$(mktemp /tmp/fastmile-ipa.XXXXXX) &&
curl -fsSL 'https://raw.githubusercontent.com/dexapro-on-lexapro/Nokia-Fastmile-IPA/4a2df8a6f350a225f57664b764b97d2061467b44/install.sh' -o "$installer" &&
/bin/sh "$installer" --check --pump &&
/bin/sh "$installer" install --pump
```

`--no-start` stages the installation for later activation with `/bin/sh /systemrw/offload/offload.sh on`. `--lan-ports "2"` overrides the switch ports. On R4, use `--no-pump` in place of `--pump` to install without the pump.

## Verify the installation

Give offload about 30 seconds to apply, then run:

```sh
/bin/sh /systemrw/offload/offload.sh status
cat /proc/sys/net/ipv4/ip_forward
cat /proc/sys/net/ipv4/conf/bridge0/forwarding
cat /sys/module/aod_dbpump/parameters/enable
```

Look for `daemon active` and the values `1`, `1`, and `Y`, respectively. The daemon maintains IPv4 forwarding while offload runs.

## Startup after reboot

R3 and R4 use the IPACM boot service when the persistent bind mount is present. Otherwise the installer uses the firmware's AIC startup extension and creates its own entry when the slot is empty. If the preflight reports manual startup on a firmware variant, start offload after reboot with:

```sh
/bin/sh /systemrw/offload/offload.sh boot
```

## Uninstall

Run these commands in the unit's root shell:

```sh
installer=$(mktemp /tmp/fastmile-ipa.XXXXXX) &&
curl -fsSL 'https://raw.githubusercontent.com/dexapro-on-lexapro/Nokia-Fastmile-IPA/4a2df8a6f350a225f57664b764b97d2061467b44/install.sh' -o "$installer" &&
/bin/sh "$installer" uninstall
```
