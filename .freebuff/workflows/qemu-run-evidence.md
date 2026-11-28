# Workflow — QEMU boot, run, and evidence capture

QNX 8.0 targets run under QEMU with a QNX-built boot image (`procnto-smp` + `startup-*` +
`build/` image `.ifs`). The VM disk image itself is **never committed** (see `.gitignore`).

## 1. Environment

```bash
source "${QNX_SDP_DIR:?}/qnxsdp-env.sh"
export QNX_TARGET_IMAGE="${QNX_TARGET_IMAGE:?path to your local QNX 8.0 QEMU image (.img/.ifs)}"
export QNX_QEMU="${QNX_QEMU:-qemu-system-x86_64}"
```

The QNX SDP ships QEMU launch helpers under the SDK (`$QNX_TARGET/../scripts/`, or the
`qemu-*.sh` scripts next to the image). Prefer the SDK's own script, wrapped by
`scripts/qemu-run.sh`, over a hand-rolled command line.

## 2. Boot

```bash
# reference shape — adapt flags to the image you were given
"$QNX_QEMU" -m 1024 -smp 2 \
  -kernel "$QNX_TARGET_IMAGE" \
  -append "if=ide" \
  -serial mon:stdio -display none -no-reboot
```

Connect over serial console. Wait for the shell prompt from `procnto-smp` before running
anything; a boot log without a shell is not a run.

## 3. Deploy and run the payload

Typical options, in order of preference:

1. **QEMU shared folder / 9p or an attached FAT/EXT image** mounted at `/mnt` in the guest.
2. **Embed** the binary in the `.ifs` image via the QNX build file (`[+script]`, `[type=a]`).
3. **Network transfer** (`scp`/`ftp` if the image has `qconn`/`inetd`).

```bash
# inside the QNX guest
ls -l /mnt/<target> && chmod +x /mnt/<target>
/mnt/<target>
pidin | head -20      # process proof: procnto-smp running, payload listed
sin                   # namespace proof: resource-manager paths registered
```

## 4. Evidence to commit (`docs/evidence/`)

| File | Content |
| --- | --- |
| `build.log` | full cross-compile output + `file build/<target>` |
| `qemu-boot.log` | serial console from boot to shell prompt |
| `run.log` | payload output including the QNX API exercised |
| `pidin.txt` | `pidin` / `sin` snapshots taken after the run |
| `qnx-version.txt` | guest-side `uname -a` / `procnto` version banner |

Scrub absolute home paths, license strings, and credentials before committing. Anything
you did not actually run goes in the README marked `UNVERIFIED`.
