# Workflow — QEMU image build, boot, run, and evidence capture

QNX 8.0 targets run under QEMU with a QNX-built boot image (`procnto-smp` + `startup-*` +
an `.ifs` or a disk image). The VM disk image itself is **never committed** — `images/` is
in `.gitignore`.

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
- Override the key with `QNX_SSH_PUBKEY` / `--ssh-ident`, the build dir with `QNX_VM_DIR` /
  `--vm-dir`, and the published path with `QNX_IMAGE_OUT`.

## 2. Environment

```bash
export QNX_IMAGE_PATH="$PWD/images/qnx800-x86_64.vmdk"   # optional, auto-detected
```

Do not hand-roll a QEMU command line: `scripts/run-qemu.sh` already configures user-mode
networking (SSH on `2222`, app port `8000`) and handles `.vmdk`/`.img`/`.qcow2`/`.ifs`.
Use its `--dry-run` to see the exact command being run.

## 3. Boot

```bash
./scripts/run-qemu.sh                 # headless, serial console in this terminal
./scripts/run-qemu.sh --gui           # graphical QNX window instead
```

Wait for the `procnto-smp` shell prompt before running anything; a boot log without a
shell is not a run.

Then start SSH **without PAM** — the stock QNX 8.0 `sshd` aborts at startup when PAM is
enabled:

```bash
# inside the QNX guest
/usr/sbin/sshd -o UsePAM=no
ssh-keygen -A        # only if sshd reports missing host keys
```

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
