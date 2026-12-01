# Workflow — QEMU image build, boot, run, and evidence capture

QNX 8.0 targets run under QEMU with a QNX-built boot image (`procnto-smp` + `startup-*` +
an `.ifs` or a disk image). The VM disk image itself is **never committed** — `images/` is
in `.gitignore`.

## 0. One-command smoke test (fast path)

With the SDK and QEMU installed locally, `git pull` and then:

```bash
./scripts/smoke-test.sh
```

It chains everything below: sources the SDK env if needed, runs `verify-env.sh --strict`,
`make` + `file build/hello_qnx`, builds `images/qnx800-x86_64.vmdk` only when it is missing,
boots `run-qemu.sh` headless on a FIFO, waits for the `#` prompt, starts `/system/bin/sshd`
with a `UsePAM no` config, pipes `build/hello_qnx` in over SSH (no `scp -O`/`sftp-server`
dependency) and runs it, printing the guest's output.

| Flag / variable | Effect |
| --- | --- |
| `--rebuild-image` | force `build-qnx-image.sh --clean` before booting |
| `--timeout SECONDS` (`QNX_BOOT_TIMEOUT`, default `180`) | how long to wait for the `#` prompt; slow/TCG hosts need more |
| `--dry-run` (`-n`) | print every command, execute nothing |
| `QNX_SSH_PORT` (default `2222`) | forwarded SSH port |
| `QNX_IMAGE_PATH` | boot a specific image instead of `images/qnx800-x86_64.vmdk` |

Its `EXIT/INT/TERM` trap kills the QEMU child and deletes `/tmp/qnx-serial.*` and
`/tmp/qnx.pid`, so an interrupted run never leaves an orphan VM. The serial transcript is
kept at `/tmp/qnx-serial.log` for the duration of the run (copy anything you need as
evidence before it exits).

Exit codes: `0` pass, `3` SDK env missing, `4` `verify-env --strict` failed, `5` no QNX
binary, `6` image build failed, `7` no `#` prompt, `8` SSH unreachable/transfer failed,
`9` the guest program failed.

Everything below is the manual equivalent, for when a step needs debugging.

## 1. Build the QEMU target image

```bash
source scripts/verify-env.sh                 # QNX_HOST / QNX_TARGET / mkqnximage in PATH
./scripts/build-qnx-image.sh                 # or: --clean / --vm-dir DIR / --ssh-ident KEY
```

`scripts/build-qnx-image.sh` runs `mkqnximage --type=qemu --arch=x86_64 --ssh-ident=…
--build` (from the SDP host tools, no 20 GB desktop package needed) in
`images/qnx800-vm/`, then publishes `output/disk-qemu.vmdk` to
`images/qnx800-x86_64.vmdk`, which `scripts/run-qemu.sh` auto-detects.

- It refuses a non-empty build directory unless `--clean` is passed (`--clean` deletes the
  guest's `/data`).
- It injects `$HOME/.ssh/id_ed25519.pub` (falling back to `id_rsa.pub`, generating an
  ed25519 key if neither exists), so root login from this host works without a password.
- It writes `local/snippets/system_files.custom` (`bin/sshd-auth=usr/libexec/sshd-auth`)
  and `local/snippets/ifs_env.custom` (`procmgr_symlink /system/bin/sshd-auth
  /usr/libexec/sshd-auth`) whenever `$QNX_TARGET/x86_64/usr/libexec/sshd-auth` exists, so
  the OpenSSH privilege-separation helper is present in the image and reachable at the
  path `sshd` expects. On layouts that do not ship it (8.0.2+), the snippets are skipped
  and the build still works.
- Override the key with `QNX_SSH_PUBKEY` / `--ssh-ident`, the build dir with `QNX_VM_DIR` /
  `--vm-dir`, and the published path with `QNX_IMAGE_OUT`.

## 2. Environment

```bash
export QNX_IMAGE_PATH="$PWD/images/qnx800-x86_64.vmdk"   # optional, auto-detected
```

Do not hand-roll a QEMU command line: `scripts/run-qemu.sh` already configures user-mode
networking (SSH on `2222`, app port `8080`) and handles `.vmdk`/`.img`/`.qcow2`/`.ifs`.
Use its `--dry-run` to see the exact command being run.

## 3. Boot

```bash
./scripts/run-qemu.sh                 # headless, serial console in this terminal
./scripts/run-qemu.sh --gui           # graphical QNX window instead
```

Wait for the `procnto-smp` shell prompt before running anything; a boot log without a
shell is not a run.

Then start SSH **without PAM** — the stock QNX 8.0 `sshd` aborts at startup when PAM is
enabled. `sshd` lives at `/system/bin/sshd` (not `/usr/sbin/sshd`), and a patched config
beats command-line overrides because it also survives `sshd -f` restarts:

```sh
# inside the QNX guest, at the '#' console prompt
sed 's/UsePAM yes/UsePAM no/' /system/etc/ssh/sshd_config > /data/home/root/sshd_config
/system/bin/sshd -f /data/home/root/sshd_config
```

If `sshd` complains about missing host keys, generate them first with `ssh-keygen -A`
(`/system/bin/ssh-keygen`). If it dies on `sshd-auth`, the snippets in step 1 did not get
picked up: check `ls -l /system/bin/sshd-auth /usr/libexec/sshd-auth` in the guest.

```bash
# from the host
ssh -p 2222 root@localhost
```

## 4. Deploy and run the payload

Typical options, in order of preference:

1. **Network transfer** (now that `sshd` runs): `scp -P 2222 build/<target> root@localhost:/tmp/`.
2. **QEMU shared folder / 9p or an attached FAT/EXT image** mounted at `/mnt` in the guest.
3. **Embed** the binary in the `.ifs` image via the QNX build file (`[+script]`, `[type=a]`).

```bash
# inside the QNX guest
ls -l /tmp/<target> && chmod +x /tmp/<target>
/tmp/<target>
pidin | head -20      # process proof: procnto-smp running, payload listed
sin                   # namespace proof: resource-manager paths registered
```

## 5. Evidence to commit (`docs/evidence/`)

| File | Content |
| --- | --- |
| `build.log` | full cross-compile output + `file build/<target>` |
| `qemu-boot.log` | serial console from boot to shell prompt |
| `run.log` | payload output including the QNX API exercised |
| `pidin.txt` | `pidin` / `sin` snapshots taken after the run |
| `qnx-version.txt` | guest-side `uname -a` / `procnto` version banner |

Scrub absolute home paths, license strings, and credentials before committing. Anything
you did not actually run goes in the README marked `UNVERIFIED`.
