# Workflow — commit and pre-push hygiene

## Pre-commit preflight

```bash
git status --short
git diff --stat
# 1) nothing large is staged (any file > ~5 MB is suspect)
git ls-files -s | awk '{print $4}' | xargs -r du -k 2>/dev/null | sort -rn | head -10
# 2) no VM images / license keys / env files are tracked
git ls-files | grep -Ei '\.(vmdk|qcow2|raw|img|iso)$|(^|/)\.env|\.lic$|license.*key' && echo "BLOCK: remove these from the index"
# 3) ignore rules actually cover the artifacts on disk
git status --ignored --short | head -20
```

If step 2 prints anything, stop: `git rm --cached <path>` and keep it ignored. Never
loosen `.gitignore` to make a binary committable.

## Commit shape

- One logical change; subject in imperative mood with a conventional prefix
  (`feat:`, `fix:`, `build:`, `docs:`, `chore:`).
- Body explains **why**; reference the hackathon requirement or QNX API when relevant.
- Build must be cross-compiled (see `build-qnx8.md`) before a `feat:`/`fix:` commit lands.
  Docs-only changes do not need a QNX build.

## Push

- Push only the branch this worktree owns. No force-push, no history rewrite.
- Confirm the remote before pushing: `git remote -v` must point at the hackathon repo.
- After pushing, verify `git status` is clean and the branch is level with its upstream.
