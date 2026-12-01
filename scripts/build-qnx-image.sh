#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# scripts/build-qnx-image.sh — build a lightweight QNX 8.0 x86_64 QEMU target
# image locally with mkqnximage, without downloading the 20 GB QNX desktop
# package. mkqnximage assembles the boot filesystem from the SDP's own runtime
# components plus an injected SSH public key.
#
#   source scripts/verify-env.sh
#   ./scripts/build-qnx-image.sh
#   ./scripts/run-qemu.sh
#
# Configuration:
#   QNX_VM_DIR      mkqnximage build directory   [<repo>/images/qnx800-vm]
#   QNX_SSH_PUBKEY  public key injected into the image
#                   [$HOME/.ssh/id_ed25519.pub, else id_rsa.pub, else generated]
#   QNX_IMAGE_OUT   published image path         [<repo>/images/qnx800-x86_64.vmdk]
#
# Flags:
#   --clean           wipe an existing build directory first (destroys the
#                     guest's /data — mkqnximage requires an empty target dir)
#   --vm-dir DIR      override QNX_VM_DIR
#   --ssh-ident PATH  override QNX_SSH_PUBKEY
#   -n|--dry-run      print what would run and exit
#   -h|--help
#
# Exit codes:
#   0 ok | 2 bad usage | 3 QNX SDP 8.0 environment missing | 4 mkqnximage missing
#   5 build directory not empty (use --clean) | 6 mkqnximage failed
#   7 build finished but no disk image was produced
# ---------------------------------------------------------------------------
set -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

QNX_VM_DIR="${QNX_VM_DIR:-$REPO_ROOT/images/qnx800-vm}"
QNX_SSH_PUBKEY="${QNX_SSH_PUBKEY:-}"
QNX_IMAGE_OUT="${QNX_IMAGE_OUT:-$REPO_ROOT/images/qnx800-x86_64.vmdk}"
SSH_EXPLICIT=0
DO_CLEAN=0
DRY_RUN=0

die() { local code="$1"; shift; printf 'error: %s\n' "$*" >&2; exit "$code"; }
note() { printf '  %s\n' "$*"; }
usage() { sed -n '3,32p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
    case "$1" in
        --clean)         DO_CLEAN=1; shift ;;
        --vm-dir)        [ $# -ge 2 ] || die 2 "--vm-dir needs a path"; QNX_VM_DIR="$2"; shift 2 ;;
        --ssh-ident)     [ $# -ge 2 ] || die 2 "--ssh-ident needs a path"; QNX_SSH_PUBKEY="$2"; SSH_EXPLICIT=1; shift 2 ;;
        -n|--dry-run)    DRY_RUN=1; shift ;;
        -h|--help)       usage; exit 0 ;;
        *)               usage >&2; die 2 "unknown argument: $1" ;;
    esac
done

[ -n "$QNX_SSH_PUBKEY" ] && SSH_EXPLICIT=1

printf '== QNX 8.0 QEMU target image build (mkqnximage) ==\n'

# --- 1. QNX SDP 8.0 environment --------------------------------------------
_missing=()
[ -n "${QNX_HOST:-}" ]   || _missing+=(QNX_HOST)
[ -n "${QNX_TARGET:-}" ] || _missing+=(QNX_TARGET)
if [ "${#_missing[@]}" -gt 0 ]; then
    printf 'error: %s not set — the QNX SDP 8.0 environment is not sourced.\n' "${_missing[*]}" >&2
    cat >&2 <<'EOF'
       fix:
         source scripts/verify-env.sh
         ./scripts/build-qnx-image.sh

       (verify-env.sh finds the SDK at $QNX_SDP_ROOT, ~/qnx800, /opt/qnx800, …)
EOF
    exit 3
fi
note "[ OK ] QNX_HOST=$QNX_HOST"
note "[ OK ] QNX_TARGET=$QNX_TARGET"

MKQNXIMAGE="$(command -v mkqnximage 2>/dev/null || true)"
if [ -z "$MKQNXIMAGE" ]; then
    cat >&2 <<'EOF'
error: mkqnximage not found in PATH.

mkqnximage ships with the QNX SDP 8.0 host tools, so this normally means the
environment is stale or only partially sourced:

  source scripts/verify-env.sh
  command -v mkqnximage      # expect $QNX_HOST/usr/bin/mkqnximage

If it is genuinely absent, reinstall the QNX SDP 8.0 host tools component
(mkqnximage is part of the base SDP, not the 20 GB desktop package).
EOF
    exit 4
fi
note "[ OK ] mkqnximage: $MKQNXIMAGE"

# --- 2. SSH key injected into the image ------------------------------------
if [ "$SSH_EXPLICIT" -eq 1 ] && [ ! -f "$QNX_SSH_PUBKEY" ]; then
    # Only a user-chosen path is an error; the default path may be generated.
    if [ "$QNX_SSH_PUBKEY" != "$HOME/.ssh/id_ed25519.pub" ]; then
        die 2 "SSH public key not found: $QNX_SSH_PUBKEY (pass --ssh-ident, or generate one with ssh-keygen -t ed25519)"
    fi
fi

if [ -z "$QNX_SSH_PUBKEY" ]; then
    for _cand in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
        [ -f "$_cand" ] && { QNX_SSH_PUBKEY="$_cand"; break; }
    done
fi

if [ ! -f "$QNX_SSH_PUBKEY" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        note "no SSH key found — a real run would generate ed25519 at $HOME/.ssh/id_ed25519"
        QNX_SSH_PUBKEY="$HOME/.ssh/id_ed25519.pub"
    else
        command -v ssh-keygen >/dev/null 2>&1 \
            || die 2 "no SSH key at $QNX_SSH_PUBKEY and ssh-keygen is not installed (install openssh-client or pass --ssh-ident)"
        [ -d "$HOME/.ssh" ] || { mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"; }
        note "no SSH key found — generating an ed25519 key at $HOME/.ssh/id_ed25519"
        ssh-keygen -q -t ed25519 -N "" -C "qnx800-qemu" -f "$HOME/.ssh/id_ed25519" \
            || die 2 "ssh-keygen failed; generate a key manually and pass --ssh-ident"
        QNX_SSH_PUBKEY="$HOME/.ssh/id_ed25519.pub"
    fi
fi
if [ "$DRY_RUN" -eq 1 ]; then
    note "[DRY ] SSH key: $QNX_SSH_PUBKEY (used only if it exists)"
else
    [ -f "$QNX_SSH_PUBKEY" ] || die 2 "SSH public key missing: $QNX_SSH_PUBKEY"
    note "[ OK ] SSH key: $QNX_SSH_PUBKEY"
fi

# --- 3. Build directory (mkqnximage requires an empty one) -----------------
_looks_like_mkqnximage() {
    [ -e "$1/output" ] || [ -e "$1/mkqnximage.config" ] || [ -e "$1/data" ] || [ -e "$1/scripts" ]
}

if [ -d "$QNX_VM_DIR" ] && [ -n "$(ls -A "$QNX_VM_DIR" 2>/dev/null)" ]; then
    if [ "$DO_CLEAN" -eq 0 ]; then
        cat >&2 <<EOF
error: build directory is not empty: $QNX_VM_DIR

mkqnximage needs an empty target directory. Choose one of:

  ./scripts/build-qnx-image.sh --clean        # wipe it and rebuild (deletes the guest /data)
  ./scripts/build-qnx-image.sh --vm-dir DIR   # build somewhere else
  rm -rf "$QNX_VM_DIR"                       # or remove it yourself
EOF
        exit 5
    fi
    case "$QNX_VM_DIR" in
        /|"$HOME"|"$HOME/"|"$REPO_ROOT"|"$REPO_ROOT/")
            die 2 "refusing to --clean $QNX_VM_DIR — that is not a build directory" ;;
    esac
    if ! _looks_like_mkqnximage "$QNX_VM_DIR"; then
        die 2 "refusing to --clean $QNX_VM_DIR — no mkqnximage output/, data/ or config there (delete it manually if you are sure)"
    fi
    note "wiping existing build directory ($QNX_VM_DIR)"
    [ "$DRY_RUN" -eq 1 ] || rm -rf "$QNX_VM_DIR"
fi

# A stale extent in images/ would be silently paired with the next descriptor,
# so --clean drops the published extents as well (images/ is gitignored).
IMAGE_DIR="$(dirname "$QNX_IMAGE_OUT")"
if [ "$DO_CLEAN" -eq 1 ]; then
    for _stale in "$IMAGE_DIR"/disk-qemu*; do
        [ -e "$_stale" ] || continue
        note "removing stale published extent: $(basename "$_stale")"
        [ "$DRY_RUN" -eq 1 ] || rm -f "$_stale"
    done
fi

[ "$DRY_RUN" -eq 1 ] || mkdir -p "$QNX_VM_DIR"

# --- 4. Local snippets: ship the sshd-auth helper ---------------------------
# QNX 8.0 OpenSSH keeps the privilege-separation helper at
# usr/libexec/sshd-auth, while the generated IFS only carries /system/bin/sshd.
# Without it sshd dies with "sshd-auth: No such file or directory". Map the
# helper into the image and recreate the /usr/libexec path at boot. Written only
# when the SDP actually ships it, so both the 8.0.0 and 8.0.2+ layouts build.
SSHD_AUTH_PATH="$QNX_TARGET/x86_64/usr/libexec/sshd-auth"
SNIPPET_DIR="$QNX_VM_DIR/local/snippets"

if [ "$DRY_RUN" -eq 1 ]; then
    note "[DRY ] mkdir -p $SNIPPET_DIR"
    note "[DRY ] if $SSHD_AUTH_PATH exists:"
    note "[DRY ]   local/snippets/system_files.custom: bin/sshd-auth=usr/libexec/sshd-auth"
    note "[DRY ]   local/snippets/ifs_env.custom:      procmgr_symlink /system/bin/sshd-auth /usr/libexec/sshd-auth"
else
    mkdir -p "$SNIPPET_DIR"
    if [ -f "$SSHD_AUTH_PATH" ]; then
        printf 'bin/sshd-auth=usr/libexec/sshd-auth\n' > "$SNIPPET_DIR/system_files.custom"
        printf 'procmgr_symlink /system/bin/sshd-auth /usr/libexec/sshd-auth\n' > "$SNIPPET_DIR/ifs_env.custom"
        note "[ OK ] sshd-auth snippets written to $SNIPPET_DIR"
    else
        note "[SKIP] $SSHD_AUTH_PATH not shipped by this SDP — no sshd-auth snippets needed"
    fi
fi

# --- 5. Build --------------------------------------------------------------
mkqnx_args=(--type=qemu --arch=x86_64 --ssh-ident="$QNX_SSH_PUBKEY" --build)

if [ "$DRY_RUN" -eq 1 ]; then
    printf '  cd %q\n' "$QNX_VM_DIR"
    printf '  %q' "$MKQNXIMAGE"
    printf ' %q' "${mkqnx_args[@]}"
    printf '\n  cp %q -> %q\n' "$QNX_VM_DIR/output/disk-qemu.vmdk" "$QNX_IMAGE_OUT"
    printf '  cp %q/disk-qemu* flat extent(s) (e.g. disk-qemu) -> %q\n' "$QNX_VM_DIR/output" "$IMAGE_DIR"
    exit 0
fi

note "building: mkqnximage ${mkqnx_args[*]}"
note "in:       $QNX_VM_DIR"
if ! ( cd "$QNX_VM_DIR" && "$MKQNXIMAGE" "${mkqnx_args[@]}" ); then
    printf '\nerror: mkqnximage failed.\n' >&2
    printf '       re-run with --clean to rebuild from scratch (this deletes the guest /data),\n' >&2
    printf '       and check the SDK components listed in the mkqnximage output above.\n' >&2
    exit 6
fi

# --- 6. Publish the disk image where run-qemu.sh looks for it --------------
_disk=""
for _cand in \
    "$QNX_VM_DIR/output/disk-qemu.vmdk" \
    "$QNX_VM_DIR/output/disk-qemu.img" \
    "$QNX_VM_DIR/disk-qemu.vmdk" \
    "$QNX_VM_DIR/disk-qemu.img"
do
    [ -f "$_cand" ] && { _disk="$_cand"; break; }
done

if [ -z "$_disk" ]; then
    printf 'error: mkqnximage finished but no disk image was produced.\n' >&2
    printf '       looked for output/disk-qemu.vmdk and output/disk-qemu.img under %s\n' "$QNX_VM_DIR" >&2
    ls -la "$QNX_VM_DIR/output" >&2 2>/dev/null || ls -la "$QNX_VM_DIR" >&2 2>/dev/null || true
    exit 7
fi

mkdir -p "$(dirname "$QNX_IMAGE_OUT")"
if cp -f "$_disk" "$QNX_IMAGE_OUT" 2>/dev/null; then
    _published="copied"
else
    ln -sfn "$_disk" "$QNX_IMAGE_OUT" || die 7 "could not publish the image to $QNX_IMAGE_OUT"
    _published="symlinked"
fi
note "[ OK ] $_disk $_published -> $QNX_IMAGE_OUT ($(du -h "$QNX_IMAGE_OUT" 2>/dev/null | cut -f1))"

# mkqnximage --type=qemu writes a *descriptor* VMDK, not a self-contained disk:
#   output/disk-qemu.vmdk  ->  "RW 12345678 FLAT \"disk-qemu\" 0"
#   output/disk-qemu       ->  the actual sectors
# Only the descriptor is named disk-qemu.vmdk, so publishing it alone leaves QEMU
# looking for a relative extent that never arrived:
#   Could not open '.../images/disk-qemu': No such file or directory
# The extents therefore travel with the descriptor, keeping the names the
# descriptor references.
_publish_extents() {
    _descriptor="$1"
    _destdir="$2"
    case "$_descriptor" in
        *.vmdk) ;;
        *) return 0 ;;          # a raw image has no extents
    esac
    _srcdir=$(dirname "$_descriptor")
    _base=$(basename "$_descriptor" .vmdk)
    _descriptor_name=$(basename "$_descriptor")
    _seen=""
    _copy_extent() {
        _name="$1"
        [ -n "$_name" ] || return 0
        # the descriptor itself is already published under the image name;
        # split extents (disk-qemu-s001.vmdk) still travel with it
        [ "$_name" = "$_descriptor_name" ] && return 0
        case "$_name" in
            */*|*\\*) return 0 ;;   # a path, not ours to copy
        esac
        case " $_seen " in *" $_name "*) return 0 ;; esac
        [ -f "$_srcdir/$_name" ] || return 0
        _seen="$_seen $_name"
        cp -f "$_srcdir/$_name" "$_destdir/$_name" \
            || die 7 "could not publish VMDK extent $_name to $_destdir"
        note "[ OK ] extent $_name copied -> $_destdir/$_name ($(du -h "$_destdir/$_name" 2>/dev/null | cut -f1))"
    }
    # 1. extents the descriptor names:  RW <sectors> FLAT "disk-qemu" 0
    _names=$(sed -n 's/.*"\([^"]*\)".*/\1/p' "$_descriptor" 2>/dev/null)
    _oldifs=$IFS
    IFS='
'
    for _name in $_names; do _copy_extent "$_name"; done
    IFS=$_oldifs
    # 2. flat/split extents it leaves unnamed (disk-qemu, disk-qemu-s001, ...)
    for _path in "$_srcdir/$_base"*; do
        [ -f "$_path" ] || continue
        _copy_extent "$(basename "$_path")"
    done
    return 0
}

_publish_extents "$_disk" "$IMAGE_DIR" || exit 7

# --- 7. Next steps ---------------------------------------------------------
cat <<EOF

== image ready ==
   build dir : $QNX_VM_DIR
   image     : $QNX_IMAGE_OUT

1) Boot it (run-qemu.sh auto-detects images/qnx800-x86_64.vmdk):
     ./scripts/run-qemu.sh

2) In the QNX console (# prompt), start sshd WITHOUT PAM. The stock QNX 8.0
   sshd aborts on startup when PAM is enabled, and it needs host keys in a
   writable place: /etc/ssh does not exist and /system/etc/ssh is read-only, so
   'ssh-keygen -A' fails with "Could not save your private key in
   /etc/ssh/ssh_host_..._key: No such file or directory" and sshd then dies
   with "Memory fault (core dumped)". Put the key in /data/home/root and point
   HostKey at it:

     [ -f /data/home/root/ssh_host_ed25519_key ] || ssh-keygen -t ed25519 -N "" -f /data/home/root/ssh_host_ed25519_key
     grep -v -i -E '^[[:space:]]*(UsePAM|HostKey|PubkeyAuthentication|StrictModes)[[:space:]]' /system/etc/ssh/sshd_config > /data/home/root/sshd_config
     printf 'UsePAM no\nHostKey /data/home/root/ssh_host_ed25519_key\nPubkeyAuthentication yes\nStrictModes no\n' >> /data/home/root/sshd_config
     /system/bin/sshd -f /data/home/root/sshd_config; echo "sshd_rc=\$?"

   sshd lives at /system/bin/sshd, not /usr/sbin/sshd. ssh-keygen lives at
   /system/bin/ssh-keygen.

3) From this host:
     ssh -p 2222 root@localhost
     scp -P 2222 build/hello_qnx root@localhost:/tmp/
     ssh -p 2222 root@localhost /tmp/hello_qnx
   The guest app port is forwarded too: http://localhost:8080/

Notes:
   - the VM disk is never committed (images/ is gitignored)
   - --clean deletes the guest's /data; back up anything you need first
EOF
