#!/usr/bin/env python3
"""What npm has for tavily-mcp, against the version lib/wire.py pins.

  upstream.py                 one line for release.sh check
  upstream.py --latest        print the newest version on npm (a release, not a pre-release)
  upstream.py --exists V      exit 0 when npm has version V of the package; 1 when it
                              has not or cannot be asked

Exit codes (default mode): 0 the pin is the newest, 10 a newer version
exists, 2 npm could not be asked. Asking is `npm view tavily-mcp[@V] version`;
the tests put a stub named npm first on PATH.

Standard library only, Python 3.8 or newer.
"""
import os
import re
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from wire import PACKAGE, VERSION  # noqa: E402

FINAL = re.compile(r"\d+(\.\d+)*")


class NpmError(Exception):
    pass


def npm_view(spec):
    """What `npm view SPEC version` prints, one line; NpmError when npm cannot
    be run or has no answer."""
    try:
        done = subprocess.run(["npm", "view", spec, "version"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              universal_newlines=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as exc:
        raise NpmError(f"npm did not run: {type(exc).__name__}")
    lines = done.stdout.strip().splitlines()
    if done.returncode != 0 or not lines:
        reason = (done.stderr.strip().splitlines() or ["no answer"])[-1]
        raise NpmError(f"npm view {spec}: {reason}")
    return lines[-1].strip()


def key(version):
    """Release versions compare as numbers."""
    return tuple(int(p) for p in re.findall(r"\d+", version))


def is_final(version):
    return FINAL.fullmatch(version) is not None


def exists(version):
    # An exact version answers with itself; a range such as "0.2" would answer
    # with whatever matches, which is not what was asked for.
    return npm_view(f"{PACKAGE}@{version}") == version


def main(argv):
    try:
        if argv[:1] == ["--latest"] and len(argv) == 1:
            newest = npm_view(PACKAGE)
            if not is_final(newest):
                print(f"upstream.py: the latest tag of {PACKAGE} is {newest}, a pre-release — name a version", file=sys.stderr)
                return 1
            print(newest)
            return 0
        if argv[:1] == ["--exists"] and len(argv) == 2:
            return 0 if exists(argv[1]) else 1
        if argv:
            print(__doc__.strip(), file=sys.stderr)
            return 2
        newest = npm_view(PACKAGE)
    except NpmError as exc:
        if argv[:1] == ["--latest"]:
            print(f"upstream.py: {exc}", file=sys.stderr)
            return 2
        if argv[:1] == ["--exists"]:
            # No answer is "no": a version that cannot be confirmed is not pinned.
            print(f"upstream.py: {exc}", file=sys.stderr)
            return 1
        print(f"upstream:     not checked — npm unreadable ({exc})")
        return 2
    if not is_final(newest):
        print(f"upstream:     {newest} is a pre-release on npm, pinned {VERSION}")
        return 0
    if key(newest) > key(VERSION):
        print(f"upstream:     {newest} on npm, pinned {VERSION} — ./update.sh")
        return 10
    print(f"upstream:     {VERSION} is the newest on npm")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
