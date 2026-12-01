# AGENTS.md — QNX Global Hackathon Baseline (QNX SDP 8.0)

This file is the operating contract for every agent or human working in this repository.
The project is **locked** to **QNX-Pulse** (section 8); the guardrails in sections 2-6 still
govern every change to it. Anything in this repository is judged by QNX 8.0 reality, not by
how plausible it looks on a host.

---

## 1. Scope

- The repository holds the environment scaffold (guardrails, compliance files, build and
  QEMU helpers) plus the **QNX-Pulse Phase 1 + Phase 2** implementation described in
  section 8.
- **Scope now covers both phases:** shared protocol header, `/dev/pulse` resource manager,
  `/proc` inspector, stress client, the multi-binary `make` pipeline, and the embedded
  HTTP/SSE cockpit on port 8080 (`web/index.html` compiled into `pulsed`).   The maintainer asked for Phase 2 explicitly, and Phase 1, 2 and 2b are now verified on
  QNX Neutrino 8.0.0 (`x86pc` `x86_64`) — see `docs/evidence/qnx-8.0.0-run.md`.
- `src/hello_qnx.c` is the toolchain smoke test and must keep working; keep it intact and
  in the payload. `scripts/` is shared tooling: change it minimally and keep every `.sh`
  file and its `scripts/win/*.ps1` counterpart consistent.

---

## 2. Hard target constraints

Every artifact produced later must satisfy all of the following. If a request would
violate one, stop and surface the conflict instead of silently building for the host.

| Constraint   | Required value |
| ------------ | -------------- |
| Target OS    | QNX Neutrino RTOS **8.0** (QNX SDP 8.0 / QNX Everywhere) |
| Target arch  | `x86_64` (`ntox86_64-`) by default; `aarch64` (`ntoaarch64-`) only when explicitly stated |
| Compiler     | `qcc` (wrapper) or the target triplet GCC: `ntox86_64-gcc`, `ntoaarch64-gcc` |
| SDK env      | `source "$QNX_SDP_DIR/qnxsdp-env.sh"` — must set `QNX_TARGET`, `QNX_HOST`, `QNX_SDP_VERSION` |
| Build system | CMake with a toolchain file in `cmake/`, or GNU Make driven by the QNX env |

Rules:

1. **No host-only builds presented as QNX builds.** A "successful build" means it ran with
   `qcc`/`nto*-gcc`. A Linux/glibc build is not evidence.
2. **No glibc/Linux-only surface.** Do not use `epoll`, `signalfd`, `eventfd`, `/proc/self/exe`
   semantics, `memfd_create`, `systemd`, or Linux-specific `/dev` nodes. Use the QNX-native
   equivalent (`ionotify`, pulses, `MsgReceive`, `dispatch_*`, `/proc/<pid>/`, etc.).
3. **Do not invent QNX APIs.** Confirm every symbol against the SDK headers before use:
   `grep -r "MsgSend" "$QNX_TARGET/usr/include/sys/neutrino.h"`.
4. **Third-party code** must have a QNX 8.0 port or be compiled from source with the QNX
   toolchain. Record which, in `docs/`.
5. **`-D_QNX_SOURCE`** (or the equivalent CMake define) is required when using QNX-specific
   POSIX extensions. Do not mask it as a generic POSIX build.

---

## 3. Evidence of QNX 8.0 use (required for every feature)

Each feature must demonstrate **at least one** real QNX interaction, captured as reproducible
evidence in `docs/`:

- **Message passing** — `ChannelCreate`, `ConnectAttach`, `MsgSend`, `MsgReceive`,
  `MsgReply`, `MsgError`, pulses via `MsgDeliverEvent`.
- **Resource manager** — `resmgr_attach`, `dispatch_create`, `resmgr_io_funcs_t`,
  registered paths under the process manager namespace (`/dev/...`).
- **procnto services** — observable process manager state (`/proc`, `pidin`, `sin`),
  `procnto-smp` scheduling, `esh`/`on -T` service startup, `slay`, `waitfor`.
- **Verified POSIX-on-QNX build** — a cross-compiled binary that runs under QEMU and whose
  captured output (console log + `pidin`/`sin` snapshot) is committed under `docs/evidence/`.

A feature is **not** accepted if its evidence is a claim without captured command output.
Label anything untested as `UNVERIFIED` in prose — never present it as working.

### Reproducible command format

Every build/run note in `README.md` or `docs/` must be copy-pasteable and state the
working directory:

```bash
# Build (host, after sourcing the SDK env)
source "$QNX_SDP_DIR/qnxsdp-env.sh"
cmake -S . -B build -DCMAKE_TOOLCHAIN_FILE=cmake/qnx-x86_64.cmake -DQNX_TARGET_ARCH=x86_64
cmake --build build -j"$(nproc)"
# -> build/<target>  (ELF 64-bit, QNX Neutrino, see `file build/<target>`)
```

```bash
# Run (QEMU, QNX 8.0 target image — see README "Step-by-Step Build & QEMU Run")
./scripts/qemu-run.sh --target x86_64 --image "$QNX_TARGET_IMAGE" --payload build/<target>
```

Target-architecture sanity check that must appear in evidence:

```bash
file build/<target>     # expect: ELF 64-bit ... for QNX Neutrino
ntox86_64-objdump -p build/<target> | head
```

---

## 4. Git discipline

- **Atomic commits**: one logical change per commit; imperative subject
  (`feat:`, `fix:`, `docs:`, `chore:`, `build:`); body explains *why*.
- **Never commit** large binaries or licensed material:
  `.vmdk`, `.qcow2`, `.raw`, `.img`, `.iso` disk/VM images, QNX license keys
  (`*.lic`, `~/.com.qnx.license`, any `license*` key blob), SDK installers/ISOs, `.env*`.
  These are all covered by `.gitignore`; do not "fix" an ignore rule to force one in.
- Before each commit: `git status`, `git diff --stat`, and confirm no file over ~5 MB.
- Generated build output (`build/`, `out/`, `output/`) stays untracked, always.
- Do not rewrite history, force-push, or touch branches that are not this worktree's branch.

---

## 5. Secrets & licensing hygiene

- QNX license keys and SDK credentials are referenced through environment variables only
  (`QNX_LICENSE_KEY_FILE`, etc.). Never inline them in source, scripts, or docs.
- Logs pasted into `docs/evidence/` must be scrubbed of absolute home paths, license
  strings, and credentials.
- `.env` files are local-only; `.env.example` (values redacted) is the committable form.

---

## 6. Definition of done for a feature

1. Cross-compiled for QNX 8.0 with the recorded toolchain, zero warnings policy documented.
2. Uses a QNX-native API surface per section 3, verified against SDK headers.
3. `README.md` sections updated: build command, QEMU run command, evidence link.
4. Evidence committed under `docs/evidence/` (build log, run log, `pidin`/`sin` snapshot).
5. `git status` clean; commit is atomic and follows section 4.

---

## 7. Repository map

```
AGENTS.md                 agent guardrails (this file)
README.md                 hackathon submission template (placeholders to fill)
LICENSE                   MIT — detected by GitHub "About"
.gitignore                build output, VM images, IDE caches, secrets
.freebuff/                Forge/Freebuff workflow notes (see .freebuff/README.md)
include/                  pulse_protocol.h - shared /dev/pulse wire format
src/pulsed.c              /dev/pulse resource manager + /proc inspector
src/pulse_stress.c        SCHED_FIFO/SCHED_RR jitter and fault client
src/hello_qnx.c           QNX 8.0 toolchain smoke test (kept intact)
scripts/                  build / QEMU launch helpers     (.sh + win/*.ps1 pairs)
cmake/                    QNX toolchain files
web/                      index.html cockpit, embedded at build time
scripts/*.py              build-time helpers (UI -> C header, 0755 payload tar)
docs/                     design notes + docs/evidence/
```

---

## 8. Locked project architecture -- QNX-Pulse

**QNX-Pulse** -- *Live Microkernel IPC, Thread Priority & Real-Time Jitter Inspector for
QNX Neutrino 8.0*. This is the hackathon submission; the scope below does not drift.

| Item | Locked value |
| ---- | ------------ |
| Main category | **Developer Tooling & Host Tools** |
| Stacked awards | **Best Use of QNX-specific Technologies**, **Best Codelab** |
| Target | QNX Neutrino RTOS 8.0, `x86_64`, `qcc -Vgcc_ntox86_64` |
| Language | C (gnu11), no third-party runtime dependencies |

### 8.1 Binaries

| Binary | Source | Role |
| ------ | ------ | ---- |
| `pulsed` | `src/pulsed.c` | Custom `/dev/pulse` resource manager (`resmgr_attach`, `io_devctl`, `io_read`), `/proc` thread and IPC inspector (`DCMD_PROC_INFO`, `DCMD_PROC_TIDSTATUS`), and -- in Phase 2 -- an embedded port 8080 HTTP/SSE server that serves the UI from memory |
| `pulse_stress` | `src/pulse_stress.c` | Real-time `SCHED_FIFO`/`SCHED_RR` workload and fault generator: `ClockCycles()` + `SYSPAGE_ENTRY(qtime)->cycles_per_sec` jitter in nanoseconds, records submitted with `devctl(DCMD_PULSE_EMIT)` |
| `hello_qnx` | `src/hello_qnx.c` | Toolchain smoke test. Kept intact and shipped in the payload; not part of the product |

Both product binaries share `include/pulse_protocol.h`. The wire format is defined there
and nowhere else -- never duplicate a struct or a `devctl()` command constant.

### 8.2 Hard constraint: the UI is embedded, never fetched

`web/index.html` is converted into a generated C header **at build time** (a `make` rule
that runs `scripts/gen_ui_asset.py` and emits `build/pulse_ui_asset.h` as a
`const unsigned char[]` plus its length) and compiled into `pulsed`.

Therefore:

- No CDN `<script>`/`<link>`, no web fonts, no remote images, no request to anything
  outside the guest.
- No runtime file access on QNX: `pulsed` serves the entire UI from its own memory. The
  QEMU guest has no repository on disk and `build/payload.tar` contains binaries only.
- All CSS and JS is inline in `web/index.html`, so one generated header carries the whole
  UI.
- The generated header is build output: it lives under `build/`, stays untracked, and is
  regenerated by `make`. Never commit it, and never check in a hand-edited copy.

### 8.3 Phases

| Phase | Scope | State |
| ----- | ----- | ----- |
| 1 | Protocol header, `/dev/pulse` resmgr, `/proc` inspector, `pulse_stress`, multi-binary `make` and `make package` | verified on QNX Neutrino 8.0.0 (`x86pc` `x86_64`); see `docs/evidence/qnx-8.0.0-run.md` |
| 2 | Generated `pulse_ui_asset.h`, HTTP + SSE on port 8080 (`/`, `/api/snapshot`, `/api/events`, `POST /api/stress`), `pulse_stress --mode normal|burst|inversion|crash`, live browser view | verified on QNX Neutrino 8.0.0 (`x86pc` `x86_64`); see `docs/evidence/qnx-8.0.0-run.md` |
| 2b | Client-death attribution: extended per-connection OCB (`ctp->info.pid` + `scoid`), `close_ocb` callout, synthesized `client_exit` record with the dead pid, `client_crash` counter, `pulse_stress --mode crash`, cockpit trigger. QNX delivers `_PULSE_CODE_COIDDEATH` to the *client* whose server connection died; the server-side counterpart hooked here is the disconnect the resmgr library turns into `close_ocb` | verified on QNX Neutrino 8.0.0 (`x86pc` `x86_64`); see `docs/evidence/qnx-8.0.0-run.md` |

Nothing in Phase 1 may be presented as working until its output is captured from a real
QNX 8.0 run under `docs/evidence/`.
