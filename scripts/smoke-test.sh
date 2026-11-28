#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# scripts/smoke-test.sh — one-command local end-to-end QNX 8.0 verification.
#
#   git pull && ./scripts/smoke-test.sh
#
# What it does, in order:
#   1. source scripts/verify-env.sh when QNX_HOST/QNX_TARGET are not already set
#   2. ./scripts/verify-env.sh --strict   (SDK, qcc, mkqnximage, qemu-system-x86_64)
#   3. make -> build/hello_qnx, print `file build/hello_qnx`, then package it as
#      build/payload.tar (`tar -cf build/payload.tar -C build hello_qnx`)
#   4. reuse images/qnx800-x86_64.vmdk, or build it with scripts/build-qnx-image.sh
#   5. boot scripts/run-qemu.sh headless on a FIFO (/tmp/qnx-serial.in) with the
#      serial console logged to /tmp/qnx-serial.log, and attach payload.tar as a
#      second raw IDE drive (-drive file=build/payload.tar,format=raw,if=ide,index=1
#      -> /dev/hd1), wait for 'Startup complete' (a '#' on its own appears
#      mid-boot, before the root shell is ready)
#   6. over the serial console: untar /dev/hd1 into /data/home/root, chmod +x and
#      run hello_qnx, then wait for SMOKE_RC=<n>, print the guest's output and
#      fail unless SMOKE_RC=0
#
# No sshd, ssh client or port forwarding is involved: the serial console that
# already works is enough for local single-host development.
#
# Configuration:
#   QNX_IMAGE_PATH    image to boot            [images/qnx800-x86_64.vmdk]
#   QNX_BOOT_TIMEOUT  seconds to wait for 'Startup complete' [180]
#   QNX_RUN_TIMEOUT   seconds to wait for SMOKE_RC=            [90]
#
# Flags:
#   --rebuild-image     rebuild the image first (build-qnx-image.sh --clean)
#   --timeout SECONDS   override QNX_BOOT_TIMEOUT
#   -n|--dry-run        print every command, touch nothing, exit 0
#   -h|--help
#
# Exit codes: 0 ok | 2 bad usage | 3 QNX env missing | 4 verify-env failed
#             5 build produced no QNX binary | 6 image build failed
#             7 no 'Startup complete' / QEMU died
#             8 payload tar could not be packaged
#             9 guest program failed (SMOKE_RC non-zero or no reply)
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

TIMEOUT="${QNX_BOOT_TIMEOUT:-180}"
RUN_TIMEOUT="${QNX_RUN_TIMEOUT:-90}"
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
  QNX_BOOT_TIMEOUT    seconds to wait for 'Startup complete'  [180]
  QNX_RUN_TIMEOUT     seconds to wait for the guest's SMOKE_RC=  [90]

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
case "$RUN_TIMEOUT" in
    ''|*[!0-9]*) die 2 "QNX_RUN_TIMEOUT must be a whole number of seconds (got '$RUN_TIMEOUT')" ;;
esac
[ "$RUN_TIMEOUT" -gt 0 ] || die 2 "QNX_RUN_TIMEOUT must be greater than zero"

# The payload rides into the guest as a second raw IDE disk: index=1 -> /dev/hd1.
PAYLOAD="build/payload.tar"
PAYLOAD_DRIVE="file=$PAYLOAD,format=raw,if=ide,index=1"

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

# --- 3b. payload tar -------------------------------------------------------
# hello_qnx is packaged on its own so the guest can untar the raw drive at
# /data/home/root without any network service running in the VM.
if [ "$DRY_RUN" -eq 1 ]; then
    dry "tar -cf $PAYLOAD -C build hello_qnx"
else
    command -v tar >/dev/null 2>&1 || die 8 "tar not found in PATH — it is needed to build $PAYLOAD"
    info "packaging: tar -cf $PAYLOAD -C build hello_qnx"
    tar -cf "$PAYLOAD" -C build hello_qnx || die 8 "tar failed — could not create $PAYLOAD"
    [ -f "$PAYLOAD" ] || die 8 "tar finished but $PAYLOAD is missing"
    info "payload: $PAYLOAD ($(wc -c < "$PAYLOAD" | tr -d ' ') bytes)"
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
# run-qemu.sh appends QNX_EXTRA_ARGS to the qemu command line verbatim, which is
# how the payload drive gets attached without changing run-qemu.sh itself.
PAYLOAD_EXTRA_ARGS="-drive $PAYLOAD_DRIVE"
if [ "$DRY_RUN" -eq 1 ]; then
    dry "rm -f $SERIAL_IN $SERIAL_LOG && mkfifo $SERIAL_IN"
    dry "QNX_EXTRA_ARGS=\"$PAYLOAD_EXTRA_ARGS\" ./scripts/run-qemu.sh < $SERIAL_IN > $SERIAL_LOG 2>&1 &   # pid -> $PID_FILE"
    dry "exec 3<>$SERIAL_IN   # read-write open: never blocks, never sends EOF"
    dry "wait up to ${TIMEOUT}s for 'Startup complete' in $SERIAL_LOG"
    dry "send newline and wait 1000 ms for the root shell prompt"
else
    rm -f "$SERIAL_IN" "$SERIAL_LOG"
    mkfifo "$SERIAL_IN" || die 7 "could not create the serial FIFO $SERIAL_IN"
    QNX_EXTRA_ARGS="$PAYLOAD_EXTRA_ARGS" ./scripts/run-qemu.sh < "$SERIAL_IN" > "$SERIAL_LOG" 2>&1 &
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

# --- 6. deploy and run over the serial console -----------------------------
step "untar the payload drive in the guest and run hello_qnx"
# payload.tar sits on the second IDE disk (/dev/hd1): no sshd, no credentials
# and no port forwarding — the root shell on the serial console is enough.
DEPLOY_CMD='mkdir -p /data/home/root && tar -xf /dev/hd1 -C /data/home/root && chmod +x /data/home/root/hello_qnx && /data/home/root/hello_qnx; echo "SMOKE_RC=$?"'

# The emulated 16550 UART has a small receive FIFO, so a long line written in
# one go can reach the guest's shell corrupted. Trickle it in small chunks and
# then terminate the line.
send_serial_line() {
    local text="$1" i=0 take
    while [ "$i" -lt "${#text}" ]; do
        take="${text:$i:48}"
        printf '%s' "$take" >&3
        i=$((i + ${#take}))
        [ "$i" -lt "${#text}" ] && sleep 0.02
    done
    printf '\n' >&3
}

if [ "$DRY_RUN" -eq 1 ]; then
    dry "guest> $DEPLOY_CMD"
    dry "read $SERIAL_LOG until SMOKE_RC=<n> appears (timeout ${RUN_TIMEOUT}s)"
    dry "fail unless SMOKE_RC=0, and print the captured hello_qnx output"
    step "done (dry run: nothing was executed)"
else
    info "guest> $DEPLOY_CMD"
    send_serial_line "$DEPLOY_CMD"

    _deadline=$((SECONDS + RUN_TIMEOUT))
    _smoke=""
    while [ "$SECONDS" -lt "$_deadline" ]; do
        _smoke="$(grep -o 'SMOKE_RC=[0-9][0-9]*' "$SERIAL_LOG" 2>/dev/null | tail -1)"
        [ -n "$_smoke" ] && break
        if ! kill -0 "$QEMU_PID" 2>/dev/null; then
            tail -30 "$SERIAL_LOG" >&2 2>/dev/null
            die 7 "QEMU exited before the guest reported SMOKE_RC= (see $SERIAL_LOG)"
        fi
        sleep 1
    done
    if [ -z "$_smoke" ]; then
        tail -30 "$SERIAL_LOG" >&2 2>/dev/null
        die 9 "no SMOKE_RC= after ${RUN_TIMEOUT}s — does the guest ship tar, and did the payload drive attach as /dev/hd1? (serial log: $SERIAL_LOG)"
    fi
    _guest_rc="${_smoke#SMOKE_RC=}"

    # Everything between the echoed command and the SMOKE_RC line is the
    # program's own output; what comes before is boot chatter and the prompt.
    info "hello_qnx output from the QNX 8.0 guest:"
    printf '   ---- guest output ----\n'
    awk -v marker='hello_qnx; echo' '
        !seen && index($0, marker) { seen = 1; next }
        /SMOKE_RC=/ { exit }
        seen { print }
    ' "$SERIAL_LOG" \
        | tr -d '\r' \
        | sed -e '/^[[:space:]]*$/d' -e '/^[[:space:]]*#[[:space:]]*$/d' -e 's/^/   | /'
    printf '   ----------------------\n'

    [ "$_guest_rc" -eq 0 ] || die 9 "hello_qnx exited $_guest_rc inside the guest (SMOKE_RC=$_guest_rc)"
    step "PASS — hello_qnx built for QNX 8.0, booted under QEMU, and ran in the guest"
fi
