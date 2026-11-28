# QNX Global Hackathon — <PROJECT NAME>

> **Status:** scaffold only. Project idea, implementation, and evidence are not yet in place.
> Placeholders below are marked `<...>` and `TODO:` and must be replaced before submission.

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

---

## Project Overview

<!-- TODO: 2–4 sentences. What the system does, who it is for, and the single
     QNX 8.0 capability that makes it possible or materially better. -->

`<PROJECT NAME>` is `<one-line description>`.

- **Problem:** `<what breaks or is missing today>`
- **Approach:** `<how the QNX 8.0 target solves it>`
- **QNX-native mechanism:** `<message passing / resource manager / procnto service / verified POSIX build>`

### Key features

| # | Feature | QNX 8.0 mechanism used |
| - | ------- | ---------------------- |
| 1 | `<feature>` | `<MsgSend/MsgReceive, resmgr_attach, pulse, ...>` |
| 2 | `<feature>` | `<...>` |

---

## Hackathon Category

- **Category:** `<Autonomous / Automotive / Industrial / Medical / Networking / Safety-Critical / Other>`
- **Track / Tier:** `<as defined by the QNX Global Hackathon rules>`
- **Team:** `<names / handles>`
- **Repository:** <https://github.com/Moosa-natiezen/QNX-GlobalHackathon>

---

## QNX Environment Specs

| Item | Value |
| ---- | ----- |
| Target OS | QNX Neutrino RTOS 8.0 (QNX SDP 8.0 / QNX Everywhere) |
| SDP version | `QNX_SDP_VERSION=<8.0.x>` |
| Target architecture | `<x86_64 \| aarch64>` |
| Compiler | `<qcc \| ntox86_64-gcc \| ntoaarch64-gcc>` |
| C/C++ standard | `<C17 / C++17>` |
| Build system | `<CMake 3.x with cmake/qnx-<arch>.cmake \| QNX recursive Makefiles>` |
| Emulation / hardware | `<qemu-system-x86_64, image: local only, not committed \| target board: ...>` |
| Host OS used | `<Ubuntu 24.04 / Windows 11 + WSL2 / macOS>` |

```bash
# Paste verbatim output of your SDK environment check
# source "$QNX_SDP_DIR/qnxsdp-env.sh"
# echo "$QNX_TARGET | $QNX_HOST | $QNX_SDP_VERSION"; qcc --version | head -1
```

---

## Architecture & Evidence of QNX 8.0 Use

<!-- TODO: diagram + the concrete QNX API surface. Evidence must be reproducible. -->

```
<component A> ──MsgSend/MsgReceive──▶ <component B (resource manager: /dev/...)>
        ▲                                        │
        └────────── pulse / dispatch ─────────────┘
```

### QNX API surface

| File | QNX API used | Why QNX 8.0 specifically |
| ---- | ------------ | ------------------------ |
| `src/<file>.c` | `ChannelCreate`, `MsgReceive`, `MsgReply` | `<reason>` |
| `src/<file>.c` | `resmgr_attach`, `dispatch_create_channel` | `<reason>` |
| `src/<file>.c` | `pidin` / `/proc/<pid>/` observability | `<reason>` |

### Evidence (committed under `docs/evidence/`)

- [ ] `build.log` — cross-compile output, ending in `file build/<target>` → `for QNX Neutrino`
- [ ] `qemu-boot.log` — serial console from `procnto-smp` boot to shell prompt
- [ ] `run.log` — payload output exercising `<QNX API>`
- [ ] `pidin.txt` / `sin.txt` — process and namespace snapshots
- [ ] `qnx-version.txt` — guest `uname -a` / procnto banner

Anything not actually executed is labelled **UNVERIFIED** below:
`<UNVERIFIED: ...>`

---

## Step-by-Step Build & QEMU Run Instructions

### 0. Prerequisites

```bash
# QNX SDP 8.0 installed locally; license key in the SDK's standard location (never committed)
export QNX_SDP_DIR="${QNX_SDP_DIR:-$HOME/qnx800}"
export QNX_TARGET_IMAGE="/absolute/path/to/local/qnx800-qemu.img"   # not in this repo
command -v qemu-system-x86_64 cmake git
```

### 1. Build

```bash
source "$QNX_SDP_DIR/qnxsdp-env.sh"
echo "$QNX_SDP_VERSION"; which qcc

cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake -DQNX_TARGET_ARCH=x86_64
cmake --build build -j"$(nproc)"

file build/<target>   # expect: ELF 64-bit ... for QNX Neutrino
```

<details>
<summary>Make-based alternative</summary>

```bash
source "$QNX_SDP_DIR/qnxsdp-env.sh"
make -C src -j"$(nproc)"
```
</details>

### 1b. Native Windows host (PowerShell)

Path B: QNX SDP 8.0 **for Windows** (`qnxsdp-env.bat`) plus Windows QEMU. The Linux
`scripts/*.sh` helpers stay as they are; the PowerShell equivalents live in `scripts\win\`.

```powershell
# one command: env -> make -> image -> headless QEMU boot -> serial smoke test
powershell -ExecutionPolicy Bypass -File .\scripts\win\smoke-test.ps1

# import the SDK into the current shell and check every tool
. .\scripts\win\verify-env.ps1 -Strict

# rebuild images\qnx800-x86_64.vmdk from scratch (wipes the guest /data)
.\scripts\win\build-qnx-image.ps1 -Clean

# interactive boot; headless serial console on tcp:127.0.0.1:4444
.\scripts\win\run-qemu.ps1 -Headless
```

| Script | Purpose |
| ------ | ------- |
| `scripts\win\verify-env.ps1` | find `qnxsdp-env.bat` (`$env:QNX_SDP_ROOT`, `%USERPROFILE%\qnx800`, `C:\qnx800`, `D:\qnx800`), import `QNX_HOST`/`QNX_TARGET`, add `C:\Program Files\qemu` to `PATH`, check `qcc.exe -V`, `mkqnximage`, `make`, `qemu-system-x86_64.exe` |
| `scripts\win\build-qnx-image.ps1` | `mkqnximage --type=qemu --arch=x86_64 --ssh-ident=... --build` -> `images\qnx800-x86_64.vmdk` (with the `sshd-auth` snippets) |
| `scripts\win\run-qemu.ps1` | boot the image with user-mode networking (`ssh` on 2222, guest app on 8000), `-Headless` for a TCP serial console |
| `scripts\win\smoke-test.ps1` | build + `build\payload.tar` + image + headless boot with the tar on a second raw IDE drive; untars and runs `build\hello_qnx` from the serial console (no sshd) |

The `Makefile` picks its recipes from the shell GNU make actually uses, not from the
OS alone: on Windows make runs Git for Windows' `/usr/bin/sh` whenever `sh.exe` is in
`PATH` (and `cmd.exe` otherwise), so it emits `mkdir -p`/`rm -rf`/`command -v` for a
POSIX shell and `if not exist … mkdir`/`rmdir /s /q`/`where` for `cmd.exe`. The QNX
environment itself is validated with make's own `ifndef`/`$(error)`, which needs no
shell at all — `make` works from `cmd.exe`, PowerShell and Git Bash, and `make clean`
still works before the SDK is sourced.

### 2. Boot QNX 8.0 under QEMU

```bash
qemu-system-x86_64 -m 1024 -smp 2 \
  -kernel "$QNX_TARGET_IMAGE" \
  -append "if=ide" \
  -serial mon:stdio -display none -no-reboot
```

### 3. Run the payload in the guest

```bash
# after the guest shell prompt appears
ls -l /mnt/<target> && chmod +x /mnt/<target>
/mnt/<target>
pidin | head -20
sin
```

### 4. Expected output

```text
<paste the real output you captured — this section must match docs/evidence/run.log>
```

---

## Demo Video

- **Video:** `<https://youtu.be/... or https://drive.google.com/...>`
- **Length:** `<mm:ss>`
- **What it shows:** `<demo flow in 3–5 bullets>`

---

## Repository Layout

```
AGENTS.md      agent guardrails (QNX 8.0 constraints, evidence rules)
.freebuff/     Forge/Freebuff workflow notes
src/           application sources
scripts/       build + QEMU launch helpers
cmake/         QNX toolchain files
docs/          design notes and docs/evidence/
```

## License

MIT — see [LICENSE](LICENSE).
