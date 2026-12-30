"""Tests for scripts/check-macho.py.

The release matrix links both macOS binaries on Linux, where nothing can start
them, so this check is what refuses a wrong one there. Each case drives the
shipped script over a small Mach-O file that differs from a good one in one
field.
"""

import hashlib
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("check-macho.py")
ARM64 = 0x0100000C
X86_64 = 0x01000007
LIBSYSTEM = "/usr/lib/libSystem.B.dylib"
PAGE = 4096


def sign(body: bytes) -> bytes:
    """Ad-hoc signature blob over `body`: one code directory, SHA-256 pages."""
    pages = [body[i : i + PAGE] for i in range(0, len(body), PAGE)]
    hashes = b"".join(hashlib.sha256(page).digest() for page in pages)
    directory = struct.pack(
        ">IIIIIIIIIBBBBI",
        0xFADE0C02,
        44 + len(hashes),
        0x20400,
        0x2,
        44,
        0,
        0,
        len(pages),
        len(body),
        32,
        2,
        0,
        12,
        0,
    )
    blob = directory + hashes
    return struct.pack(">IIIII", 0xFADE0CC0, 20 + len(blob), 1, 0, 20) + blob


def macho(
    cpu: int = ARM64,
    *,
    minimum: int = 15 << 16,
    dylibs: tuple[str, ...] = (LIBSYSTEM,),
    signed: bool = True,
    flags: int = 0x200000,
) -> bytes:
    commands = [struct.pack("<IIIIII", 0x32, 24, 1, minimum, 0, 0)]
    for name in dylibs:
        text = name.encode() + b"\0"
        text += b"\0" * (-len(text) % 8)
        commands.append(struct.pack("<IIIIII", 0xC, 24 + len(text), 24, 0, 0, 0) + text)
    body_size = 2 * PAGE + 100
    if signed:
        commands.append(struct.pack("<IIII", 0x1D, 16, body_size, 0x1000))
    table = b"".join(commands)
    header = struct.pack("<IIIIIIII", 0xFEEDFACF, cpu, 0, 2, len(commands), len(table), flags, 0)
    body = (header + table).ljust(body_size, b"\x5a")
    return body + sign(body) if signed else body


class CheckMachoTest(unittest.TestCase):
    def run_check(self, data: bytes, target: str = "aarch64-macos") -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "clanker"
            path.write_bytes(data)
            return subprocess.run(
                [sys.executable, str(SCRIPT), target, str(path)],
                capture_output=True,
                text=True,
                check=False,
            )

    def assert_refused(self, data: bytes, reason: str, target: str = "aarch64-macos") -> None:
        result = self.run_check(data, target)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(reason, result.stderr)

    def test_signed_arm64_passes(self) -> None:
        result = self.run_check(macho())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("valid over 3 pages", result.stdout)

    def test_unsigned_x86_64_passes(self) -> None:
        result = self.run_check(macho(X86_64, signed=False), "x86_64-macos")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_unsigned_arm64_is_refused(self) -> None:
        self.assert_refused(macho(signed=False), "no code signature")

    def test_changed_page_is_refused(self) -> None:
        data = bytearray(macho())
        data[PAGE + 1] ^= 1
        self.assert_refused(bytes(data), "hash of page 1")

    def test_wrong_architecture_is_refused(self) -> None:
        self.assert_refused(macho(X86_64), "CPU type")

    def test_wrong_minimum_macos_is_refused(self) -> None:
        self.assert_refused(macho(minimum=26 << 16), "minimum macOS")

    def test_extra_library_is_refused(self) -> None:
        self.assert_refused(macho(dylibs=(LIBSYSTEM, "/opt/homebrew/lib/libfoo.dylib")), "libfoo")

    def test_fixed_address_executable_is_refused(self) -> None:
        self.assert_refused(macho(flags=0), "position-independent")

    def test_elf_and_truncated_files_are_refused(self) -> None:
        self.assert_refused(b"\x7fELF" + b"\0" * 64, "not a 64-bit Mach-O")
        self.assert_refused(macho()[:40], "truncated")


if __name__ == "__main__":
    unittest.main()
