# `.freebuff/` — Forge / Freebuff agent workspace config

Status of this repository at scaffold time: **nothing was pre-existing**. There was no
`AGENTS.md`, no `.freebuff/` directory, no Forge CLI, and no Freebuff/Forge environment
variables in the workspace. This directory was created from scratch as the workflow half
of the agent setup.

## Layout

| Path | Purpose |
| ---- | ------- |
| `AGENTS.md` (repo root) | The authoritative guardrails. Freebuff/Codebuff agents read it automatically as project instructions. |
| `.freebuff/README.md` | This file — how the harness is wired. |
| `.freebuff/workflows/build-qnx8.md` | Reproducible cross-compile recipe (env, CMake, Make). |
| `.freebuff/workflows/qemu-run-evidence.md` | QEMU boot + run + evidence capture recipe. |
| `.freebuff/workflows/git-hygiene.md` | Commit/PR hygiene and the secret/large-binary pre-flight check. |

These files are **Markdown workflow references**, not a machine-parsed schema. There is no
documented on-disk config format for Freebuff project skills in this setup (project skills
are account-managed and read by name, not from disk), so nothing here pretends to be one.

## Reserved name

Do **not** create `.freebuff/project-id`. That path is Freebuff's own project marker and is
managed by the platform; overwriting it breaks workspace/chat association. Keep any
platform-generated identifiers (site IDs, etc.) elsewhere in the workspace.

## Agent bootstrap checklist

1. Read `AGENTS.md` fully before editing anything.
2. Confirm the SDK is present: `source "$QNX_SDP_DIR/qnxsdp-env.sh" && which qcc`.
3. If `qcc` is missing, stop and report it. Do not substitute a host GCC build and call it QNX.
4. Follow `.freebuff/workflows/build-qnx8.md` for builds and
   `.freebuff/workflows/git-hygiene.md` before every commit.
