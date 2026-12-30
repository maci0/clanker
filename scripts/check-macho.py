#!/usr/bin/env python3
"""Check a macOS release binary on a host that cannot run it.

The release matrix cross-compiles both macOS targets on Linux. This reads the
Mach-O file and refuses one that is not a 64-bit position-independent
executable for the named target, asks for a different minimum macOS version,
links anything but libSystem, or (arm64) has no valid ad-hoc signature. The
arm64 kernel kills an unsigned process, and one whose pages do not match the
signature's hashes, so every page hash is recomputed here.

Usage: scripts/check-macho.py TARGET FILE    TARGET: aarch64-macos, x86_64-macos
Exit 0: every check passed. Exit 1: names what failed. Exit 2: bad usage.
"""

import hashlib
import struct
import sys
from pathlib import Path

CPU_TYPES = {"aarch64-macos": 0x0100000C, "x86_64-macos": 0x01000007}
# README.md states the same minimum. Raising it is a breaking change.
MIN_MACOS = (15, 0)
ALLOWED_DYLIBS = {"/usr/lib/libSystem.B.dylib"}

MH_MAGIC_64 = 0xFEEDFACF
MH_EXECUTE = 2
MH_PIE = 0x200000
LC_CODE_SIGNATURE = 0x1D
LC_BUILD_VERSION = 0x32
# LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB, LC_LAZY_LOAD_DYLIB,
# LC_LOAD_UPWARD_DYLIB
DYLIB_COMMANDS = {0xC, 0x80000018, 0x8000001F, 0x20, 0x80000023}
PLATFORM_MACOS = 1

CS_SUPERBLOB = 0xFADE0CC0
CS_CODE_DIRECTORY = 0xFADE0C02
CS_ADHOC = 0x2
CS_HASH_SHA256 = 2


class MachoError(ValueError):
    """The file is not a release binary for the requested target."""


def check_signature(data: bytes, offset: int, size: int) -> int:
    """Verify the ad-hoc signature's page hashes and return how many matched."""
    blob = data[offset : offset + size]
    magic, _, count = struct.unpack_from(">III", blob, 0)
    if magic != CS_SUPERBLOB:
        raise MachoError(f"code signature has magic {magic:#x}")
    for i in range(count):
        _, start = struct.unpack_from(">II", blob, 12 + 8 * i)
        if struct.unpack_from(">I", blob, start)[0] == CS_CODE_DIRECTORY:
            break
    else:
        raise MachoError("code signature has no code directory")
    flags, hashes, _, _, slots, limit = struct.unpack_from(">IIIIII", blob, start + 12)
    hash_size, hash_type, _, page_shift = struct.unpack_from(">BBBB", blob, start + 36)
    if not flags & CS_ADHOC:
        raise MachoError(f"code signature is not ad-hoc (flags {flags:#x})")
    if (hash_type, hash_size) != (CS_HASH_SHA256, 32):
        raise MachoError(f"code signature uses hash type {hash_type}")
    page = 1 << page_shift
    if limit != offset or slots != (limit + page - 1) // page:
        raise MachoError("code signature does not cover the whole file")
    for slot in range(slots):
        want_at = start + hashes + slot * hash_size
        want = blob[want_at : want_at + hash_size]
        got = hashlib.sha256(data[slot * page : min((slot + 1) * page, limit)]).digest()
        if got != want:
            raise MachoError(f"code signature hash of page {slot} does not match")
    return slots


def check(target: str, data: bytes) -> str:
    """Return a one-line summary, or raise MachoError."""
    try:
        return check_fields(target, data)
    except struct.error as err:
        raise MachoError(f"truncated Mach-O file: {err}") from err


def check_fields(target: str, data: bytes) -> str:
    magic, cpu, _, kind, ncmds, _, flags = struct.unpack_from("<IIIIIII", data, 0)
    if magic != MH_MAGIC_64:
        raise MachoError(f"not a 64-bit Mach-O file (magic {magic:#x})")
    if cpu != CPU_TYPES[target]:
        raise MachoError(f"CPU type {cpu:#x} is not {target}")
    if kind != MH_EXECUTE or not flags & MH_PIE:
        raise MachoError(f"not a position-independent executable (type {kind}, flags {flags:#x})")

    minimum = None
    dylibs = set()
    signature = None
    at = 32
    for _ in range(ncmds):
        command, size = struct.unpack_from("<II", data, at)
        if size < 8:
            raise MachoError(f"load command {command:#x} has size {size}")
        if command == LC_BUILD_VERSION:
            platform, encoded = struct.unpack_from("<II", data, at + 8)
            if platform != PLATFORM_MACOS:
                raise MachoError(f"built for platform {platform}, not macOS")
            minimum = (encoded >> 16, encoded >> 8 & 0xFF)
        elif command in DYLIB_COMMANDS:
            name_at = struct.unpack_from("<I", data, at + 8)[0]
            dylibs.add(data[at + name_at : at + size].split(b"\0", 1)[0].decode("utf-8", "replace"))
        elif command == LC_CODE_SIGNATURE:
            signature = struct.unpack_from("<II", data, at + 8)
        at += size

    if minimum != MIN_MACOS:
        raise MachoError(f"minimum macOS is {minimum}, expected {MIN_MACOS}")
    if dylibs != ALLOWED_DYLIBS:
        raise MachoError(f"links {sorted(dylibs)}, expected {sorted(ALLOWED_DYLIBS)}")
    if signature:
        signed = f"ad-hoc signature valid over {check_signature(data, *signature)} pages"
    elif target == "aarch64-macos":
        raise MachoError("no code signature; the arm64 kernel refuses to run it")
    else:
        signed = "unsigned"
    return f"{target}, macOS {minimum[0]}.{minimum[1]} or later, links libSystem only, {signed}"


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in CPU_TYPES:
        print(f"usage: {argv[0]} {{{'|'.join(CPU_TYPES)}}} FILE", file=sys.stderr)
        return 2
    try:
        summary = check(argv[1], Path(argv[2]).read_bytes())
    except (MachoError, OSError) as err:
        print(f"check-macho: {argv[2]}: {err}", file=sys.stderr)
        return 1
    print(f"check-macho: {argv[2]}: {summary}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
