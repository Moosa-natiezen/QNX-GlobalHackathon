#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# scripts/smoke-test.sh — one-command local end-to-end QNX 8.0 verification.
#
#   git pull && ./scripts/smoke-test.sh
#
# What it does, in order:
#   1. source scripts/verify-env.sh when QNX_HOST/QNX_TARGET are not already set
#   2. ./scripts/verify-env.sh --strict   (SDK, qcc, mkqnximage, qemu-system-x86_64)
#   3. make -> build/hello_qnx, then print `file build/hello_qnx`
#   4. reuse images/qnx800-x86_64.vmdk, or build it with scripts/build-qnx-image.sh
#   5. boot scripts/run-qemu.sh headless on a FIFO (/tmp/qnx-serial.in) with the
#      serial console logged to /tmp/qnx-serial.log, wait for 'Startup complete'
#      (a '#' on its own appears mid-boot, before the root shell is ready)
#   6. in the guest: generate a writable Ed25519 host key in /data/home/root
#      (/etc/ssh does not exist and /system/etc/ssh is read-only, so
#      `ssh-keygen -A` cannot work), write a UsePAM no sshd_config whose HostKey
#      points at that key, then start
#      /system/bin/sshd -f /data/home/root/sshd_config and echo sshd_rc=$?
#   7. pipe build/hello_qnx over ssh (no scp -O / sftp-server dependency), then
#      chmod +x and run it, printing the guest's output
#
# Configuration:
#   QNX_IMAGE_PATH    image to boot            [images/qnx800-x86_64.vmdk]
#   QNX_SSH_PORT      forwarded ssh port      [2222]
#   QNX_BOOT_TIMEOUT  seconds to wait for 'Startup complete' [180]
#
# Flags:
#   --rebuild-image     rebuild the image first (build-qnx-image.sh --clean)
#   --timeout SECONDS   override QNX_BOOT_TIMEOUT
#   -n|--dry-run        print every command, touch nothing, exit 0
#   -h|--help
#
# Exit codes: 0 ok | 2 bad usage | 3 QNX env missing | 4 verify-env failed
#             5 build produced no QNX binary | 6 image build failed
#             7 no 'Startup complete' / QEMU died | 8 ssh unreachable or transfer failed
#             9 guest program failed
#
# A trap on EXIT/INT/TERM always terminates the QEMU child and removes
# /tmp/qnx-serial.* and /tmp/qnx.pid, so a failed run never leaves a VM behind.
# ---------------------------------------------------------------------------
set -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 3

SERIAL_IN="/tmp/qnx-serial.in"
SERIAL_LOG="/tmp/qnx-serial.log"
PID_FILE="/tmp/qnx.pid"

QNX_SSH_PORT="${QNX_SSH_PORT:-2222}"
TIMEOUT="${QNX_BOOT_TIMEOUT:-180}"
REBUILD=0
DRY_RUN=0
QEMU_PID=""
STEP=0

die() { local code="$1"; shift; printf '\nerror: %s\n' "$*" >&2; exit "$code"; }
step() { STEP=$((STEP + 1)); printf '\n== [%d] %s\n' "$STEP" "$*"; }
info() { printf '   %s\n' "$*"; }
dry() { printf '   [DRY ] %s\n' "$*"; }

usage() {
    cat <<'EOF'
scripts/smoke-test.sh — one-command local end-to-end QNX 8.0 verification

usage: ./scripts/smoke-test.sh [--rebuild-image] [--timeout SECONDS] [--dry-run] [-h]

  --rebuild-image     run scripts/build-qnx-image.sh --clean before booting
                      (otherwise an existing images/qnx800-x86_64.vmdk is reused)
  --timeout SECONDS   how long to wait for 'Startup complete' (default 180)
  -n, --dry-run       print every command without running anything, exit 0
  -h, --help          this text

environment:
  QNX_IMAGE_PATH      image to boot            [images/qnx800-x86_64.vmdk]
  QNX_SSH_PORT        forwarded ssh port       [2222]
  QNX_BOOT_TIMEOUT    seconds to wait for 'Startup complete'  [180]

Requires the QNX SDP 8.0 (QNX_HOST/QNX_TARGET, qcc, mkqnximage) and
qemu-system-x86_64 on this machine. Serial log: /tmp/qnx-serial.log
EOF
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM
    [ "$DRY_RUN" -eq 1 ] || info "cleanup: stopping QEMU and removing serial files"
    if [ -n "$QEMU_PID" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
        kill "$QEMU_PID" 2>/dev/null
        local i
        for i in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$QEMU_PID" 2>/dev/null || break
            sleep 0.2
        done
        if kill -0 "$QEMU_PID" 2>/dev/null; then
            kill -9 "$QEMU_PID" 2>/dev/null
        fi
        wait "$QEMU_PID" 2>/dev/null
        [ "$DRY_RUN" -eq 1 ] || info "cleanup: QEMU pid $QEMU_PID stopped"
    fi
    exec 3>&- 2>/dev/null
    rm -f /tmp/qnx-serial.in /tmp/qnx-serial.log /tmp/qnx-serial.out /tmp/qnx.pid
    exit "$status"
}
trap cleanup EXIT INT TERM

while [ $# -gt 0 ]; do
    case "$1" in
        --rebuild-image) REBUILD=1; shift ;;
        --timeout)
            [ $# -ge 2 ] || die 2 "--timeout needs a number of seconds"
            TIMEOUT="$2"
            shift 2 ;;
        -n|--dry-run) DRY_RUN=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *)            usage >&2; die 2 "unknown argument: $1" ;;
    esac
done
case "$TIMEOUT" in
    ''|*[!0-9]*) die 2 "--timeout must be a whole number of seconds (got '$TIMEOUT')" ;;
esac
[ "$TIMEOUT" -gt 0 ] || die 2 "--timeout must be greater than zero"

printf '== QNX 8.0 end-to-end smoke test ==\n'
info "repo:   $REPO_ROOT"
info "mode:   $([ "$DRY_RUN" -eq 1 ] && echo 'dry run (nothing is executed)' || echo 'live')"

# --- 1. environment --------------------------------------------------------
step "QNX SDP 8.0 environment"
if [ -z "${QNX_HOST:-}" ] || [ -z "${QNX_TARGET:-}" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        dry "source scripts/verify-env.sh   # QNX_HOST/QNX_TARGET were unset"
    else
        info "QNX_HOST/QNX_TARGET unset — sourcing scripts/verify-env.sh"
        # shellcheck disable=SC1091
        . "$REPO_ROOT/scripts/verify-env.sh"
    fi
fi
if [ -n "${QNX_HOST:-}" ] && [ -n "${QNX_TARGET:-}" ]; then
    info "QNX_HOST=$QNX_HOST"
    info "QNX_TARGET=$QNX_TARGET"
elif [ "$DRY_RUN" -eq 1 ]; then
    dry "QNX_HOST/QNX_TARGET would still be unset -> exit 3"
else
    die 3 "QNX_HOST/QNX_TARGET still unset — install the QNX SDP 8.0 (or set QNX_SDP_ROOT to the install root)"
fi

# --- 2. toolchain / qemu ---------------------------------------------------
step "verify-env.sh --strict"
if [ "$DRY_RUN" -eq 1 ]; then
    _rc=0
    ./scripts/verify-env.sh --strict >/dev/null 2>&1 || _rc=$?
    dry "./scripts/verify-env.sh --strict   # on this machine today: exit $_rc; a live run aborts unless 0"
else
    ./scripts/verify-env.sh --strict || die 4 "environment check failed (see the [FAIL] lines above)"
fi

# --- 3. cross-compile ------------------------------------------------------
step "cross-compile the smoke test (make)"
if [ "$DRY_RUN" -eq 1 ]; then
    dry "make"
    dry "test -f build/hello_qnx"
    dry "file build/hello_qnx   # expect: ELF 64-bit ... for QNX Neutrino"
else
    make || die 5 "make failed (see the compiler output above)"
    [ -f build/hello_qnx ] || die 5 "make finished but build/hello_qnx is missing"
    info "file build/hello_qnx:"
    file build/hello_qnx | sed 's/^/     /'
    file build/hello_qnx | grep -q 'QNX' \
        || die 5 "build/hello_qnx is not a QNX binary (see 'file' above) — it must be built with qcc, not host gcc"
fi

# --- 4. target image -------------------------------------------------------
step "QEMU target image"
IMAGE="${QNX_IMAGE_PATH:-$REPO_ROOT/images/qnx800-x86_64.vmdk}"
if [ "$REBUILD" -eq 1 ]; then
    _need_image=1; _why="--rebuild-image"
elif [ -f "$IMAGE" ]; then
    _need_image=0; _why=""
else
    _need_image=1; _why="not built yet"
fi

if [ "$_need_image" -eq 1 ]; then
    if [ "$REBUILD" -eq 1 ]; then _bargs=(--clean); else _bargs=(); fi
    if [ "$DRY_RUN" -eq 1 ]; then
        dry "./scripts/build-qnx-image.sh ${_bargs[*]}   # ($_why)"
        dry "test -f $IMAGE"
    else
        info "building the image ($_why) — this takes a few minutes"
        ./scripts/build-qnx-image.sh "${_bargs[@]}" || die 6 "image build failed (see output above)"
        [ -f "$IMAGE" ] || die 6 "image build finished but $IMAGE is missing"
    fi
else
    info "reusing $IMAGE"
fi
export QNX_IMAGE_PATH="$IMAGE"

# --- 5. boot ---------------------------------------------------------------
step "boot QEMU headless (serial console -> $SERIAL_LOG)"
_qemu_args=(--ssh-port "$QNX_SSH_PORT")
if [ "$DRY_RUN" -eq 1 ]; then
    dry "rm -f $SERIAL_IN $SERIAL_LOG && mkfifo $SERIAL_IN"
    dry "./scripts/run-qemu.sh ${_qemu_args[*]} < $SERIAL_IN > $SERIAL_LOG 2>&1 &   # pid -> $PID_FILE"
    dry "exec 3<>$SERIAL_IN   # read-write open: never blocks, never sends EOF"
    dry "wait up to ${TIMEOUT}s for 'Startup complete' in $SERIAL_LOG"
    dry "send newline and wait 1000 ms for the root shell prompt"
else
    rm -f "$SERIAL_IN" "$SERIAL_LOG"
    mkfifo "$SERIAL_IN" || die 7 "could not create the serial FIFO $SERIAL_IN"
    ./scripts/run-qemu.sh "${_qemu_args[@]}" < "$SERIAL_IN" > "$SERIAL_LOG" 2>&1 &
    QEMU_PID=$!
    printf '%s\n' "$QEMU_PID" > "$PID_FILE"
    info "QEMU pid $QEMU_PID"
    sleep 1
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
        tail -25 "$SERIAL_LOG" >&2 2>/dev/null
        die 7 "QEMU exited during startup (see $SERIAL_LOG)"
    fi
    # Read-write open: `exec 3>` would block forever if QEMU died before opening
    # its end, and a plain write end would also keep the console from seeing EOF.
    exec 3<>"$SERIAL_IN"

    # '#' alone is not readiness: QNX 8.0 prints "# ---> Starting devb" while it
    # is still booting, before /system, /data, networking or the root shell exist.
    # 'Startup complete' is printed once boot finishes and the shell is listening.
    info "waiting for 'Startup complete' (timeout ${TIMEOUT}s)"
    _deadline=$((SECONDS + TIMEOUT))
    _prompt=0
    while [ "$SECONDS" -lt "$_deadline" ]; do
        if grep -qF 'Startup complete' "$SERIAL_LOG" 2>/dev/null; then _prompt=1; break; fi
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            tail -30 "$SERIAL_LOG" >&2 2>/dev/null
            die 7 "QEMU exited before 'Startup complete' appeared (see $SERIAL_LOG)"
        fi
        sleep 2
    done
    if [ "$_prompt" -ne 1 ]; then
        tail -30 "$SERIAL_LOG" >&2 2>/dev/null
        die 7 "no 'Startup complete' after ${TIMEOUT}s — re-run with --timeout 300 (serial log: $SERIAL_LOG)"
    fi
    info "'Startup complete' seen after $((SECONDS - (_deadline - TIMEOUT)))s"

    # Boot is finished and the shell owns the serial line; a bare newline flushes
    # its prompt so the first command is read cleanly. Everything QEMU writes
    # lands in $SERIAL_LOG via the redirect, so there is nothing to drain here.
    printf '\n' >&3
    sleep 1
    info "root shell prompt ready"
fi

# --- 6. sshd in the guest --------------------------------------------------
step "start sshd in the guest without PAM"
# /etc/ssh does not exist on the QNX 8.0 target and /system/etc/ssh is
# read-only, so `ssh-keygen -A` fails with "Could not save your private key in
# /etc/ssh/...: No such file or directory". Generate the host key in the
# writable /data/home/root instead and point sshd at it explicitly — otherwise
# it falls back to the read-only /system/etc/ssh paths and dies with
# "Memory fault (core dumped)".
_guest_cmds=(
    '[ -f /data/home/root/ssh_host_ed25519_key ] || ssh-keygen -t ed25519 -N "" -f /data/home/root/ssh_host_ed25519_key'
    "grep -v -i -E '^[[:space:]]*(UsePAM|HostKey|PubkeyAuthentication|StrictModes)[[:space:]]' /system/etc/ssh/sshd_config > /data/home/root/sshd_config"
    "printf 'UsePAM no\nHostKey /data/home/root/ssh_host_ed25519_key\nPubkeyAuthentication yes\nStrictModes no\n' >> /data/home/root/sshd_config"
    '/system/bin/sshd -f /data/home/root/sshd_config; echo "sshd_rc=$?"'
)
if [ "$DRY_RUN" -eq 1 ]; then
    for _c in "${_guest_cmds[@]}"; do
        dry "guest> $_c"
        case "$_c" in
            *ssh-keygen*) dry "pause ~1500 ms for host key generation" ;;
        esac
    done
else
    for _c in "${_guest_cmds[@]}"; do
        info "guest> $_c"
        printf '%s\n' "$_c" >&3
        case "$_c" in
            # ssh-keygen is slow under TCG; sshd must not start before the host
            # key exists or it exits and port 22 never opens.
            *ssh-keygen*) sleep 1.5 ;;
            *) sleep 0.3 ;;
        esac
    done
fi

# --- 7. ssh reachability ---------------------------------------------------
step "wait for ssh on port $QNX_SSH_PORT"
SSH_OPTS=(-p "$QNX_SSH_PORT"
          -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null
          -o BatchMode=yes
          -o ConnectTimeout=3
          -o LogLevel=ERROR)
if [ "$DRY_RUN" -eq 1 ]; then
    dry "ssh ${SSH_OPTS[*]} root@localhost true   # retried for ~30s"
else
    _ssh_ok=0
    for _try in $(seq 1 15); do
        if ssh "${SSH_OPTS[@]}" root@localhost true </dev/null 2>/dev/null; then
            _ssh_ok=1
            break
        fi
        sleep 2
    done
    [ "$_ssh_ok" -eq 1 ] || die 8 "ssh never answered on port $QNX_SSH_PORT — is sshd running in the guest? (serial log: $SERIAL_LOG)"
    info "ssh is up"
fi

# --- 8. transfer and run ---------------------------------------------------
step "transfer build/hello_qnx into the guest and run it"
REMOTE_BIN="/data/home/root/hello_qnx"
if [ "$DRY_RUN" -eq 1 ]; then
    dry "cat build/hello_qnx | ssh ${SSH_OPTS[*]} root@localhost 'cat > $REMOTE_BIN && chmod +x $REMOTE_BIN'"
    dry "ssh ${SSH_OPTS[*]} root@localhost '$REMOTE_BIN'"
    step "done (dry run: nothing was executed)"
else
    cat build/hello_qnx | ssh "${SSH_OPTS[@]}" root@localhost \
        "cat > $REMOTE_BIN && chmod +x $REMOTE_BIN" \
        || die 8 "transfer of build/hello_qnx failed"
    info "running $REMOTE_BIN inside the QNX 8.0 guest:"
    printf '   ---- guest output ----\n'
    ssh "${SSH_OPTS[@]}" root@localhost "$REMOTE_BIN"
    _guest_rc=$?
    printf '   ----------------------\n'
    [ "$_guest_rc" -eq 0 ] || die 9 "$REMOTE_BIN exited $_guest_rc inside the guest"
    step "PASS — hello_qnx built for QNX 8.0, booted under QEMU, and ran in the guest"
fi
