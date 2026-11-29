#!/usr/bin/env python3
"""Write build/payload.tar with explicit 0755 modes for every guest binary.

`tar -cf` records whatever mode the host filesystem reports. On a Windows
host the cross-compiled binaries are not executable files at all, so the
archive can end up 0644 and `tar -xf /dev/hd1` leaves a pulsed that the QNX
guest refuses to run without a manual chmod. Building the archive with
tarfile lets us force the mode the guest needs.

The archive holds bare file names (no directory prefix), so the guest can
untar it straight into /data/home/root.

Usage:
    python3 scripts/package_payload.py --output build/payload.tar \
        --directory build --mode 755 hello_qnx pulsed pulse_stress
"""

from __future__ import annotations

import argparse
import os
import stat
import sys
import tarfile


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, help="tar file to write")
    parser.add_argument("--directory", required=True, help="directory holding the binaries")
    parser.add_argument("--mode", default="755", help="octal mode forced on every member")
    parser.add_argument("names", nargs="+", help="member file names, archived without a path")
    return parser.parse_args(argv)


def main(argv):
    args = parse_args(argv)

    try:
        mode = int(args.mode, 8)
    except ValueError:
        print("error: --mode must be octal, got %r" % args.mode, file=sys.stderr)
        return 1

    missing = [
        name
        for name in args.names
        if not os.path.isfile(os.path.join(args.directory, name))
    ]
    if missing:
        print("error: nothing to package, not built: %s" % ", ".join(missing), file=sys.stderr)
        return 1

    epoch = os.environ.get("SOURCE_DATE_EPOCH", "")
    try:
        mtime = int(epoch) if epoch.strip() else None
    except ValueError:
        mtime = None

    try:
        with tarfile.open(args.output, "w", format=tarfile.USTAR_FORMAT) as archive:
            for name in args.names:
                path = os.path.join(args.directory, name)
                info = archive.gettarinfo(path, arcname=name)
                info.mode = mode
                info.type = tarfile.REGTYPE
                info.uid = 0
                info.gid = 0
                info.uname = "root"
                info.gname = "root"
                if mtime is not None:
                    info.mtime = mtime
                with open(path, "rb") as handle:
                    archive.addfile(info, handle)
    except OSError as exc:
        print("error: cannot write %s: %s" % (args.output, exc), file=sys.stderr)
        return 1

    # Read the archive back: claiming 0755 is not the same as writing it.
    problems = []
    members = []
    try:
        with tarfile.open(args.output, "r") as archive:
            for member in archive.getmembers():
                members.append(member)
                if not member.isfile():
                    problems.append("%s: not a regular file" % member.name)
                elif member.mode != mode:
                    problems.append("%s: mode %s, expected %s"
                                    % (member.name, oct(member.mode), oct(mode)))
    except (OSError, tarfile.TarError) as exc:
        print("error: cannot verify %s: %s" % (args.output, exc), file=sys.stderr)
        return 1

    if problems:
        for problem in problems:
            print("error: %s" % problem, file=sys.stderr)
        return 1

    total = sum(member.size for member in members)
    print("payload: %s -- %d file(s), mode %s, %d bytes"
          % (args.output, len(members), oct(mode), total))
    for member in members:
        print("  %s %8d  %s"
              % (stat.filemode(stat.S_IFREG | member.mode), member.size, member.name))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
