# Optional boot-time apply

DRAM timing registers are runtime state and reset on every boot, just as
they do under Windows. If you want the mapped profile re-applied at boot,
install the included oneshot unit:

```bash
sudo ./systemd/install.sh
```

The installer substitutes the current repository path into the generated
`/etc/systemd/system/intel-ddr4-timings-apply.service`; the repository can
live anywhere.

It runs:

```bash
/usr/bin/python3 <repo>/memtweak.py apply --yes
```

`apply` writes all mapped fields in `profiles/windows-tune.json`.
It refuses to run if the read-only anchor self-test fails, so a different
BIOS/memory configuration does not get a blind write.

Logs and removal:

```bash
journalctl -u intel-ddr4-timings-apply.service -b
sudo systemctl disable --now intel-ddr4-timings-apply.service
```

This is **not** installed automatically.
