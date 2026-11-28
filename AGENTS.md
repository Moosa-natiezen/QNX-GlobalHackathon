# AGENTS.md — QNX Global Hackathon Baseline (QNX SDP 8.0)

This file is the operating contract for every agent or human working in this repository.
It is intentionally implementation-agnostic: the repository is a **harness** for the QNX
Global Hackathon. No project idea, feature, or application code lives here yet.

---

## 1. Scope of the baseline

- This repo currently contains **only** the environment scaffold: agent guardrails,
  hackathon compliance files, and empty `src/`, `scripts/`, `cmake/`, `docs/` trees.
- Do not add an application, a demo, or a project idea until the maintainer explicitly
  asks for one.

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

## 6. Definition of done for a feature (applies later, not to this baseline)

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
src/                      application sources            (empty placeholder)
scripts/                  build / QEMU launch helpers     (empty placeholder)
cmake/                    QNX toolchain files             (empty placeholder)
docs/                     design notes + evidence         (empty placeholder)
```
