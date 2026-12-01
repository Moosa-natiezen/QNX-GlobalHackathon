# QNX-Pulse — Live Microkernel IPC, Thread Priority & Real-Time Jitter Inspector

> **Target:** QNX Neutrino RTOS **8.0** (QNX SDP 8.0 / QNX Everywhere), `x86_64`.
> **Status:** Phase 1 (protocol + `/dev/pulse` resource manager + stress client + multi-binary
> build) and Phase 2 (embedded HTTP/SSE cockpit on port 8080) are written but have **not been
> built or run on QNX yet**. Everything is labelled accordingly; see [Phase status](#phase-status).

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

---

## Project Overview

`QNX-Pulse` is a live inspector for the two things that decide whether a QNX system is
actually real-time: **how threads are scheduled** and **how late they really wake up**.

- **Problem:** QNX gives you the raw material (`/proc` under procnto, `pidin`, `tracelog`),
  but nothing ties a scheduled thread priority to the jitter that priority is supposed to
  buy. When a control loop misses its deadline, the answer is scattered across three tools
  and a guess.
- **Approach:** a small resource manager owns `/dev/pulse` and is the single collection
  point. Any thread can push a telemetry record to it with `devctl()`, the same process
  reads the live process/thread/priority census out of `/proc`, and one self-contained
  web view (Phase 2) renders both over port 8080.
- **QNX-native mechanism:** message passing and a resource manager, not sampling. The
  measurement itself is taken on the kernel's own time base with `ClockCycles()` scaled by
  `SYSPAGE_ENTRY(qtime)->cycles_per_sec`, so a reported "41 us late" is a real nanosecond
  number from the guest kernel, not a host-side estimate.

### Key features

| # | Feature | QNX 8.0 mechanism used |
| - | ------- | ---------------------- |
| 1 | Custom telemetry device `/dev/pulse`, readable with plain `cat` | `resmgr_attach`, `iofunc_func_init`, custom `io_devctl` + `io_read` |
| 2 | Clients submit events without sharing memory or files | `devctl()` -> `MsgSend`/`MsgReceive`/`MsgReply` in the resource manager loop |
| 3 | Live process / thread / priority census | `/proc/<pid>/as` + `DCMD_PROC_INFO` + `DCMD_PROC_TIDSTATUS` |
| 4 | Real wake-up jitter for `SCHED_FIFO` / `SCHED_RR` threads | `pthread_attr_setschedpolicy` + `clock_nanosleep(TIMER_ABSTIME)` + `ClockCycles` |
| 5 | Pulse transport proven before any UI exists | `ChannelCreate`, `ConnectAttach`, `MsgDeliverEvent`, `MsgReceivePulse` (`pulsed --self-test`) |
| 6 | UI served entirely from `pulsed` memory, no CDN and no files on QNX | generated `build/pulse_ui_asset.h` compiled into the daemon |
| 7 | HTTP + Server-Sent Events telemetry on port 8080 (8000 is `qconn`'s) | BSD sockets (`-lsocket`), one detached thread per client, 250 ms `text/event-stream` frames |
| 8 | Browser-triggered real-time faults inside the guest | `posix_spawn` of `pulse_stress` from `POST /api/stress` |

---

## Hackathon Category

- **Category:** **Developer Tooling & Host Tools**
- **Stacked awards:** **Best Use of QNX-specific Technologies** (resource manager, message
  passing, pulses, procnto observability) and **Best Codelab** (each phase is a
  copy-pasteable sequence: build, package, boot, self-test, inspect).
- **Team:** Muhammad Moosa Qureshi ([@Moosa-natiezen](https://github.com/Moosa-natiezen))
- **Repository:** <https://github.com/Moosa-natiezen/QNX-GlobalHackathon>

---

## QNX-Pulse System Architecture

```
                 QNX Neutrino 8.0 guest (x86_64, under QEMU)
 +---------------------------+          +---------------------------------------------+
 | pulse_stress              |          | pulsed                                      |
 |                           |          |                                             |
 |  SCHED_FIFO / SCHED_RR    | devctl() |  /dev/pulse      <- resmgr_attach()         |
 |  measurement thread       | DCMD_    |    io_devctl()   -> DCMD_PULSE_EMIT         |
 |                           | PULSE_   |                     DCMD_PULSE_SNAPSHOT     |
 |  ClockCycles() +          | EMIT     |    io_read()     -> `cat /dev/pulse`        |
 |  qtime->cycles_per_sec    | -------> |                                             |
 |  = jitter in nanoseconds  |          |  /proc inspector                            |
 +---------------------------+          |    /proc/<pid>/as + DCMD_PROC_INFO          |
                                        |    DCMD_PROC_TIDSTATUS -> prio + policy     |
                                        |                                             |
                                        |  Phase 2: HTTP + SSE on :8080, UI bytes     |
                                        |  compiled into the binary (generated header)|
                                        +----------------------+----------------------+
                                                               |
 host side                                                     |
 browser  <============== QEMU hostfwd tcp::8080-:8080 =======+
```

Data flow in one line: a thread measures its own lateness, ships a `pulse_event_t` to a
resource manager, and the resource manager mixes those events with the kernel's own view
of every process and thread.

---

## QNX 8.0 API Evidence

Every row is a real QNX surface this project depends on, and where it lives in the tree.
Nothing here is a host-only substitute.

| QNX 8.0 API | Where | What it proves |
| ----------- | ----- | -------------- |
| `resmgr_attach`, `iofunc_func_init`, `io_devctl`, `io_read` | `src/pulsed.c` | `/dev/pulse` is a genuine entry in the process manager namespace, not a file the app invents |
| `MsgSend` / `MsgReceive` / `MsgReply` | client side: `devctl()` in `src/pulse_stress.c` (device control is `ConnectAttach` + `MsgSend` + `MsgReceive`). server side: `dispatch_block()` / `dispatch_handler()` in `src/pulsed.c` | client and server talk through the kernel, with no shared memory or file hand-off |
| `MsgReceivePulse` (+ `ChannelCreate`, `ConnectAttach`, `MsgDeliverEvent`) | `pulsed --self-test` | the pulse event path works on this kernel before any client is trusted |
| `_PULSE_CODE_COIDDEATH` | **not implemented yet.** Client exit is still attributed from the client-reported `PULSE_EVT_CLIENT_EXIT` record, and an abandoned SSE stream ends its HTTP worker thread | kernel-side client-death attribution (remaining Phase 2 item) |
| BSD sockets (`socket`, `bind`, `listen`, `accept`, `send`, `recv`) | HTTP threads in `src/pulsed.c`, linked with `-lsocket` | the cockpit is served by the daemon itself on QNX, not by a host-side proxy |
| `posix_spawn` | `POST /api/stress` handler in `src/pulsed.c` | a browser click really starts a `SCHED_FIFO` workload inside the guest |
| `DCMD_PROC_INFO` | `/proc` walk in `src/pulsed.c` | process and thread counts come from procnto, not from `ps` parsing |
| `DCMD_PROC_TIDSTATUS` | `/proc` walk in `src/pulsed.c`, walking TIDs until `ESRCH` | per-thread `real_priority` and scheduling `policy` (`SCHED_FIFO` / `SCHED_RR` / other) |
| `ClockCycles` + `SYSPAGE_ENTRY(qtime)->cycles_per_sec` | `src/pulse_stress.c` (measurement), `src/pulsed.c` (uptime, summary) | latency is measured in the guest kernel's cycle counter and converted to ns without host involvement |
| `pthread_attr_setinheritsched`, `pthread_attr_setschedpolicy`, `pthread_attr_setschedparam`, `SchedGet` | `src/pulse_stress.c` | a real-time thread is created with an explicitly requested `SCHED_FIFO`/`SCHED_RR` policy and priority instead of inheriting the creator's |

The shared wire format for all of this is `include/pulse_protocol.h`: event record,
summary counters, and the `__DIOT`/`__DIOF` devctl commands that carry them.

---

## Phase status

Honest accounting, because a scaffold is not a demo.

| Piece | State |
| ----- | ----- |
| `include/pulse_protocol.h` | written: event struct, summary counters, `DCMD_PULSE_EMIT` (`__DIOT`), `DCMD_PULSE_SNAPSHOT` (`__DIOF`) |
| `src/pulsed.c` (Phase 1) | written: `/dev/pulse` resource manager, `/proc` + `DCMD_PROC_TIDSTATUS` census, `--once`, `--self-test`, daemon mode |
| `src/pulsed.c` (Phase 2) | written: `GET /`, `/api/snapshot`, `/api/events` (SSE), `POST /api/stress`, `--port N`, `--no-http`, `pthread_mutex_t`-guarded telemetry, cached `/proc` census |
| `src/pulsed.c` (Phase 2b) | written: extended per-connection OCB holding `ctp->info.pid`/`scoid`, `close_ocb` callout feeding a synthesized `client_exit` record (`client_crash`, `attribution` in the JSON) for clients that die without a clean exit |
| `src/pulse_stress.c` | written: `SCHED_FIFO`/`SCHED_RR` jitter thread, `--mode normal|burst|inversion|crash`, `devctl()` reporting, summary stats |
| `web/index.html` | written: self-contained dark cockpit (inline CSS/JS/canvas, no CDN, no web fonts), embedded at build time |
| `Makefile` | three binaries, generated UI header, `-lsocket` for `pulsed`, `make package` writing 0755 members; recipe selection checked with `make -n` in the POSIX and `cmd.exe` branches |
| `qcc` build of the two new binaries | **UNVERIFIED: no QNX SDP 8.0 in the authoring environment.** The C sources were type-checked against stub headers with `gcc -fsyntax-only -Wall -Wextra` only |
| any QNX/QEMU run | **UNVERIFIED: not executed, no evidence captured yet** |
| client-death attribution (Phase 2b) | **UNVERIFIED: written, never built or run on QNX.** QNX delivers `_PULSE_CODE_COIDDEATH` to the *client* whose server connection died; on the server side the equivalent kernel event is the disconnect the resmgr library turns into the `close_ocb` callout, which is what `pulsed` hooks. The attribution rules are unit-checked on the host only |

Anything not executed is labelled **UNVERIFIED** here and must stay labelled until the log
is committed under `docs/evidence/`.

---

## QNX Environment Specs

| Item | Value |
| ---- | ----- |
| Target OS | QNX Neutrino RTOS 8.0 (QNX SDP 8.0 / QNX Everywhere) |
| SDP version | `QNX_SDP_VERSION` as printed by `scripts/verify-env.sh` / `scripts\win\verify-env.ps1` |
| Target architecture | `x86_64` (`gcc_ntox86_64`); `aarch64` via `make QNX_ARCH=gcc_ntoaarch64` |
| Compiler | `qcc` (`-Vgcc_ntox86_64`) |
| Language | C (gnu11, the qcc default); no third-party runtime dependencies |
| Build system | GNU Make driven by the QNX env (`Makefile` selects its recipes from the shell make actually uses) |
| Emulation | `qemu-system-x86_64`, image built locally with `mkqnximage` (never committed) |
| Host OS used | Windows 11 (PowerShell path) and Linux/WSL (POSIX path); both script sets are kept in sync |

```bash
# Paste verbatim output of your SDK environment check
# source "$QNX_SDP_DIR/qnxsdp-env.sh"
# echo "$QNX_TARGET | $QNX_HOST | $QNX_SDP_VERSION"; qcc --version | head -1
```

---

## Step-by-Step Build & QEMU Run

### 0. Prerequisites

```bash
export QNX_SDP_DIR="${QNX_SDP_DIR:-$HOME/qnx800}"     # QNX SDP 8.0 installed locally
export QNX_TARGET_IMAGE="/absolute/path/to/local/qnx800-qemu.img"   # not in this repo
command -v qemu-system-x86_64 make git
```

### 1. Build all three binaries

```bash
source "$QNX_SDP_DIR/qnxsdp-env.sh"
make                       # -> build/hello_qnx, build/pulsed, build/pulse_stress

file build/pulsed          # expect: ELF 64-bit ... for QNX Neutrino
```

`make` builds `src/hello_qnx.c` (toolchain smoke test, kept intact) and the two QNX-Pulse
binaries, each with
`qcc -Vgcc_ntox86_64 -g -O2 -Wall -Wextra -D_QNX_SOURCE -Iinclude`.

The cockpit is embedded, never fetched: before compiling `pulsed`, `make` runs
`scripts/gen_ui_asset.py` to turn `web/index.html` into `build/pulse_ui_asset.h`, then
compiles `pulsed` with `-Ibuild -lsocket`. Python 3 is a **build-host** convenience only;
nothing Python-related runs on QNX. `make` probes `py -3`, `python3` and `python` with a
trivial import before using one, so the non-executable Microsoft Store `python3` stub on
Windows is skipped instead of failing the build (override with `make PYTHON=...`).

With no working interpreter, `make` writes the header with a tiny **C99 helper**
(`scripts/gen_ui_asset.c`, only `<stdio.h>` and `<stdlib.h>`) that it compiles with the
first host compiler it finds — `gcc`, then `cc`, then `clang` (`make HOST_CC=...`
overrides; `make PYTHON=` forces this path). That path needs no `python`, `od`, `wc`,
`awk`, `cmp` or `dd` at all, which matters because the `/usr/bin/sh` bundled with a
Windows QNX toolchain ships none of them and its `od` rejects GNU `-An -v -tx1`. On a
Windows host without a C compiler, `scripts/gen_ui_asset.ps1` does the same job in
PowerShell via `[System.IO.File]::ReadAllBytes`. Both fallbacks emit the same byte list
and the same declared length as the Python generator — `PULSE_UI_HTML_LEN` is C's
`sizeof(PULSE_UI_HTML) - 1u`, so nothing counts bytes at build time — and differ only in
the generated-by comment line. The generated header is build output: it is git-ignored
and regenerated on every change to the HTML.

### 2. Package the payload

```bash
make package               # -> build/payload.tar [hello_qnx pulsed pulse_stress]
```

The tar holds bare file names, so the guest untars it straight into a directory. Every
member is written with mode **0755** by `scripts/package_payload.py` (which re-reads the
archive to prove it), so extraction yields executable binaries on QNX without a manual
`chmod +x` — including on a Windows host, where the cross-compiled files have no exec bit
at all. If no working Python interpreter is found, the recipe falls back to plain
`tar -cf` and warns.

With `build/payload.tar` present, `scripts/run-qemu.sh` (and `scripts\win\run-qemu.ps1`)
attaches it as a second raw IDE disk automatically and prints
`payload: build/payload.tar (guest /dev/hd1)`. Use `--no-payload` to suppress it.

### 3. Boot QNX 8.0 under QEMU

```bash
./scripts/run-qemu.sh -n   # dry run: print the exact qemu command line
./scripts/run-qemu.sh      # headless boot, serial console, ssh on 2222, app port 8080
```

### 4. Deploy and run in the guest

```bash
tar -xf /dev/hd1 -C /data/home/root      # members are already 0755
```

```bash
# 1. Prove /proc inspection, ClockCycles and the pulse path (no daemon needed)
/data/home/root/pulsed --self-test

# 2. Prove the resource manager registers, then exit (ls in a second shell during it)
/data/home/root/pulsed --once
ls -l /dev/pulse

# 3. Serve for real, then measure
/data/home/root/pulsed &
/data/home/root/pulse_stress --iterations 500 --period-us 1000 --priority 20
cat /dev/pulse

# 4. Cross-check against the tools QNX already ships
pidin | head -20
sin

# 5. Cockpit: pulsed now serves the UI from its own memory on 0.0.0.0:8080
#    (port 8000 is taken by qconn, which QNX 8.0 images start by default)
#    In the host browser: http://127.0.0.1:8080/   (QEMU hostfwd tcp::8080-:8080)
#    Or from the host shell, without a browser:
curl -s  http://127.0.0.1:8080/api/snapshot | head -c 400; echo
curl -sN http://127.0.0.1:8080/api/events | head -3
curl -s -X POST 'http://127.0.0.1:8080/api/stress?mode=burst'
# Phase 2b: the spawned client SIGKILLs itself with /dev/pulse still open, so the
# kernel destroys the connection and pulsed attributes the death to its pid.
curl -s -X POST 'http://127.0.0.1:8080/api/stress?mode=crash'
curl -s http://127.0.0.1:8080/api/snapshot | tr ',' '\n' | grep -E 'client_crash|last_crash_pid'

# CLI-only runs never bind a socket:
/data/home/root/pulsed --no-http &
/data/home/root/pulsed --port 9000 &   # explicit override on top of the 8080 default
```

| Endpoint | Purpose |
| -------- | ------- |
| `GET /` | the cockpit, served from `PULSE_UI_HTML` (no file access on QNX) |
| `GET /api/snapshot` | one JSON document with a fresh `/proc` scan |
| `GET /api/events` | `text/event-stream`, one JSON frame every 250 ms |
| `POST /api/stress?mode=normal|burst|inversion|crash` | `posix_spawn` of `pulse_stress` next to `pulsed` (or `/data/home/root/pulse_stress`); `crash` SIGKILLs the client mid-stream to exercise Phase 2b attribution |

Expected shape of the output (values come from the guest, not from this document):

```text
pulsed --self-test (protocol v1, event 64 B, summary 96 B)
  /proc     : 14 processes, 37 threads (fifo 2, rr 1, other 34, max prio 63)
  clock     : delay(50) took ... cycles = ... ns
  pulse     : code 3 value 42 (ok)
  accounting: 1 event(s), latency min 1234 ns, max 1234 ns

RESULT: OK -- /proc, ClockCycles and pulse paths work
```

> **UNVERIFIED:** the block above shows the intended shape only. No QNX 8.0 run has been
> captured yet, so nothing here may be quoted as measured output.

### 5. Native Windows host (PowerShell)

Path B: QNX SDP 8.0 **for Windows** (`qnxsdp-env.bat`) plus Windows QEMU. The Linux
`scripts/*.sh` helpers stay as they are; the PowerShell equivalents live in `scripts\win\`.

```powershell
# one command: env -> make -> payload.tar -> image -> headless QEMU boot -> serial smoke test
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
| `scripts\win\verify-env.ps1` | find `qnxsdp-env.bat`, import `QNX_HOST`/`QNX_TARGET`, add QEMU to `PATH`, check `qcc.exe`, `mkqnximage`, `make`, `qemu-system-x86_64.exe` |
| `scripts\win\build-qnx-image.ps1` | `mkqnximage --type=qemu --arch=x86_64 --build` -> `images\qnx800-x86_64.vmdk` |
| `scripts\win\run-qemu.ps1` | boot the image with user-mode networking (ssh on 2222, guest app on 8080), auto-attach `build\payload.tar` as `/dev/hd1`, `-Headless` for a TCP serial console |
| `scripts\win\smoke-test.ps1` | build + `build\payload.tar` + image + headless boot; untars and runs the payload over the serial console (no sshd) |

The `Makefile` picks its recipes from the shell GNU make actually uses, not from the OS
alone: on Windows make runs Git for Windows' `/usr/bin/sh` whenever `sh.exe` is in `PATH`
(and `cmd.exe` otherwise), so it emits `mkdir -p`/`rm -rf`/`command -v` for a POSIX shell
and `if not exist ... mkdir`/`rmdir /s /q`/`where` for `cmd.exe`. `make package` works in
both because `tar` is a single command line with the same arguments in either shell.

---

## Evidence (committed under `docs/evidence/`)

- [ ] `build.log` - cross-compile output, ending in `file build/pulsed` -> `for QNX Neutrino`
- [ ] `qemu-boot.log` - serial console from `procnto-smp` boot to shell prompt
- [ ] `selftest.log` - `pulsed --self-test` output
- [ ] `stress.log` - `pulse_stress` run plus `cat /dev/pulse`
- [ ] `pidin.txt` / `sin.txt` - process and namespace snapshots showing `/dev/pulse`
- [ ] `qnx-version.txt` - guest `uname -a` / procnto banner

None of these exist yet: **UNVERIFIED**.

---

## Demo Video

- **Video:** `<https://youtu.be/... or https://drive.google.com/...>`
- **Length:** `<mm:ss>`
- **What it shows:** `<demo flow in 3-5 bullets>`

---

## Repository Layout

```
AGENTS.md      agent guardrails + locked QNX-Pulse architecture (section 8)
include/       pulse_protocol.h - shared /dev/pulse wire format
src/           pulsed.c (resmgr + /proc + HTTP/SSE), pulse_stress.c, hello_qnx.c
scripts/       build + QEMU helpers (.sh and win/*.ps1 in sync) + Python build helpers
cmake/         QNX toolchain files
docs/          design notes and docs/evidence/
web/           index.html - cockpit, embedded into pulsed at build time
```

## License

MIT - see [LICENSE](LICENSE).
