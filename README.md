# Nokia FastMile IPA

`install.sh` installs IPA hardware download offload on the Airtel/Nokia AOD311NK over an existing root SSH session. The self-contained installer selects the module and LAN settings from the running kernel.

| Revision | Kernel | Default switch ports | Startup |
| --- | --- | --- | --- |
| R1 | `5.4.265` | `1` | Automatic via the stock IPACM service |
| R3 | `5.4.268` | `1 2` | Automatic via the firmware's AIC startup extension |
| R4 | `5.4.281` | `1 2` | Automatic via the AIC startup extension on stock firmware |

Run the read-only preflight, then install. Use your existing SSH destination for the router. This example uses the R3 alias.

```sh
ssh aod311nk-r3 sh -s -- --check < install.sh
ssh aod311nk-r3 sh -s < install.sh
```

Installation starts offload with the matching pump by default. The daemon enables IPv4 forwarding as soon as the stock LAN and IPACM are ready, then maintains it as the vendor stack settles and while offload runs. `--no-start` stages the installation for later activation with `/bin/sh /systemrw/offload/offload.sh on`. `--lan-ports "2"` overrides the switch ports. R4 also supports `--no-pump`.

R3 and R4 use the IPACM boot service when the persistent bind mount is present. Otherwise the installer uses the firmware's AIC startup extension and creates its own entry when the slot is empty. If the preflight reports manual startup on a firmware variant, start offload after reboot with:

```sh
ssh aod311nk-r3 /bin/sh /systemrw/offload/offload.sh boot
```

Check status or uninstall from the same SSH destination:

```sh
ssh aod311nk-r3 /bin/sh /systemrw/offload/offload.sh status
ssh aod311nk-r3 sh -s -- uninstall < install.sh
```
