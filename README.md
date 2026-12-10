# Nokia FastMile IPA

`install.sh` installs IPA hardware download offload on the Airtel/Nokia AOD311NK over an existing root SSH session. The self-contained installer selects the module and LAN settings from the running kernel.

| Revision | Kernel | Default switch ports | Startup |
| --- | --- | --- | --- |
| R1 | `5.4.265` | `1` | Automatic via the stock IPACM service |
| R3 | `5.4.268` | `1 2` | Automatic when an existing administrator-configured startup script or stock IPACM bind mount is available |
| R4 | `5.4.281` | `1 2` | Automatic via the stock IPACM service |

Run the read-only preflight, then install. Use your existing SSH destination for the router. This example uses the R3 alias.

```sh
ssh aod311nk-r3 sh -s -- --check < install.sh
ssh aod311nk-r3 sh -s < install.sh
```

Installation starts offload by default. `--no-start` stages it for later activation with `/bin/sh /systemrw/offload/offload.sh on`. `--lan-ports "2"` overrides the switch ports. R4 also supports `--no-pump`.

On R3, IPv4 forwarding is enabled as soon as the stock LAN is ready, before offload applies. If the preflight reports manual startup, the installed files and enabled setting survive a reboot. If offload was enabled, start it again with:

```sh
ssh aod311nk-r3 /bin/sh /systemrw/offload/offload.sh boot
```

Check status or uninstall from the same SSH destination:

```sh
ssh aod311nk-r3 /bin/sh /systemrw/offload/offload.sh status
ssh aod311nk-r3 sh -s -- uninstall < install.sh
```
