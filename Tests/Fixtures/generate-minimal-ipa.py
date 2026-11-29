#!/usr/bin/env python3
"""Generate Tests/Fixtures/minimal-valid.ipa — a minimal, UNSIGNED,
structurally valid IPA for the Phase 2 signing-path tests.

Contents:
  Payload/Minimal.app/Info.plist  (deflated, method 8 — exercises the
                                   deflate path; CFBundleIdentifier
                                   com.example.minimal, CFBundleExecutable
                                   Minimal, CFBundleName Minimal,
                                   CFBundleVersion 1,
                                   CFBundleShortVersionString 1.0)
  Payload/Minimal.app/Minimal     (hand-built minimal arm64 Mach-O,
                                   stored — see build_macho() below)

The Mach-O is built byte by byte (no toolchain needed):
  MH_MAGIC_64, cputype ARM64 (0x0100000C), MH_EXECUTE, 4 load commands:
    LC_SEGMENT_64 __TEXT (1 section __text: 4-byte `ret`, 0xC0035FD6)
    LC_SEGMENT_64 __LINKEDIT (empty)
    LC_LOAD_DYLIB /usr/lib/libSystem.B.dylib
    LC_MAIN (entryoff = __text offset)
  Header (32) + load commands (304) = 336 bytes; the __text section
  starts at offset 400, leaving exactly 64 bytes of free space for a
  future LC_CODE_SIGNATURE (>= 16 required by zsign). There is NO
  LC_CODE_SIGNATURE — this is an unsigned input, so VerificationEngine
  must report it as failed.

The script verifies its own output by parsing it back (ZIP entries,
Mach-O header fields, plist values) and prints the SHA-256. Run from
the repo root:  python3 Tests/Fixtures/generate-minimal-ipa.py

Python stdlib only. Deterministic output (fixed ZIP timestamps).
"""

import hashlib
import plistlib
import struct
import sys
import zipfile
from pathlib import Path

# Mach-O constants
MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
MH_EXECUTE = 0x2
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0xC
LC_MAIN = 0x80000028

FIXED_DATE = (2026, 11, 28, 0, 0, 0)  # deterministic ZIP timestamps


def build_macho() -> bytes:
    """Minimal arm64 Mach-O. Returns exactly 404 bytes."""
    # --- __text section (4 bytes: `ret`) ---
    text_offset = 400
    text_bytes = struct.pack("<I", 0xC0035FD6)  # `ret`

    # --- segment_command_64 __TEXT (72) + section_64 __text (80) ---
    text_segment = struct.pack(
        "<II16sQQQQIIII",
        LC_SEGMENT_64, 72 + 80, b"__TEXT\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        0x100000000, 0x1000, 0, text_offset + len(text_bytes), 7, 5, 1, 0,
    )
    text_section = struct.pack(
        "<16s16sQQIIIIIIII",
        b"__text\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        b"__TEXT\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        0x100000000 + text_offset, 4, text_offset, 2, 0, 0,
        0x80000400, 0, 0, 0,
    )

    # --- segment_command_64 __LINKEDIT (72, no sections) ---
    linkedit_segment = struct.pack(
        "<II16sQQQQIIII",
        LC_SEGMENT_64, 72, b"__LINKEDIT\x00\x00\x00\x00\x00\x00",
        0x100001000, 0, text_offset + len(text_bytes), 0, 7, 1, 0, 0,
    )

    # --- LC_LOAD_DYLIB libSystem (24 + 32 name = 56) ---
    dylib_name = b"/usr/lib/libSystem.B.dylib\x00"
    dylib_name += b"\x00" * (32 - len(dylib_name))
    load_dylib = struct.pack("<IIIIII", LC_LOAD_DYLIB, 24 + 32, 24, 0, 0, 0) + dylib_name

    # --- LC_MAIN (24) ---
    lc_main = struct.pack("<IIQQ", LC_MAIN, 24, text_offset, 0)

    load_commands = text_segment + text_section + linkedit_segment + load_dylib + lc_main
    assert len(load_commands) == 304, f"sizeofcmds is {len(load_commands)}, expected 304"

    header = struct.pack(
        "<IIIIIIII",
        MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_EXECUTE, 4, len(load_commands), 0, 0,
    )
    assert len(header) == 32
    assert len(header) + len(load_commands) == 336
    assert text_offset - (len(header) + len(load_commands)) == 64, "free space must be 64 bytes"

    body = header + load_commands
    body += b"\x00" * (text_offset - len(body))
    body += text_bytes
    assert len(body) == 404
    return body


def build_plist() -> bytes:
    info = {
        "CFBundleIdentifier": "com.example.minimal",
        "CFBundleExecutable": "Minimal",
        "CFBundleName": "Minimal",
        "CFBundleVersion": "1",
        "CFBundleShortVersionString": "1.0",
    }
    return plistlib.dumps(info, fmt=plistlib.FMT_XML)


def write_ipa(path: Path) -> None:
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for directory in ("Payload/", "Payload/Minimal.app/"):
            info = zipfile.ZipInfo(directory, date_time=FIXED_DATE)
            info.external_attr = 0o40755 << 16
            zf.writestr(info, b"")
        plist_info = zipfile.ZipInfo("Payload/Minimal.app/Info.plist", date_time=FIXED_DATE)
        plist_info.compress_type = zipfile.ZIP_DEFLATED
        zf.writestr(plist_info, build_plist())
        macho_info = zipfile.ZipInfo("Payload/Minimal.app/Minimal", date_time=FIXED_DATE)
        macho_info.compress_type = zipfile.ZIP_STORED
        macho_info.external_attr = 0o100755 << 16
        zf.writestr(macho_info, build_macho())


def verify_ipa(path: Path) -> None:
    """Parse the IPA back and check every documented fact."""
    with zipfile.ZipFile(path) as zf:
        names = zf.namelist()
        assert "Payload/Minimal.app/Info.plist" in names, names
        assert "Payload/Minimal.app/Minimal" in names, names
        plist_entry = zf.getinfo("Payload/Minimal.app/Info.plist")
        assert plist_entry.compress_type == zipfile.ZIP_DEFLATED, "Info.plist must be method 8"
        plist = plistlib.loads(zf.read("Payload/Minimal.app/Info.plist"))
        assert plist["CFBundleIdentifier"] == "com.example.minimal", plist
        assert plist["CFBundleExecutable"] == "Minimal", plist
        assert plist["CFBundleName"] == "Minimal", plist
        assert plist["CFBundleVersion"] == "1", plist
        assert plist["CFBundleShortVersionString"] == "1.0", plist
        macho = zf.read("Payload/Minimal.app/Minimal")
    assert len(macho) == 404, len(macho)
    magic, cputype, _subtype, filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack("<IIIIIIII", macho[:32])
    assert magic == MH_MAGIC_64, hex(magic)
    assert cputype == CPU_TYPE_ARM64, hex(cputype)
    assert filetype == MH_EXECUTE, filetype
    assert ncmds == 4, ncmds
    assert sizeofcmds == 304, sizeofcmds
    # Walk the load commands: no LC_CODE_SIGNATURE (0x1d), and the
    # __text section offset leaves exactly 64 free bytes.
    offset = 32
    seen_text_offset = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack("<II", macho[offset:offset + 8])
        assert cmd != 0x1D, "fixture must be unsigned (no LC_CODE_SIGNATURE)"
        if cmd == LC_SEGMENT_64:
            segname = macho[offset + 8:offset + 24].rstrip(b"\x00")
            if segname == b"__TEXT":
                nsects = struct.unpack("<I", macho[offset + 64:offset + 68])[0]
                assert nsects == 1, nsects
                section = offset + 72
                sectname = macho[section:section + 16].rstrip(b"\x00")
                assert sectname == b"__text", sectname
                seen_text_offset = struct.unpack("<I", macho[section + 48:section + 52])[0]
        offset += cmdsize
    assert offset == 336, offset
    assert seen_text_offset == 400, seen_text_offset
    assert seen_text_offset - offset == 64, "free space must be 64 bytes"
    assert struct.unpack("<I", macho[400:404])[0] == 0xC0035FD6, "expected `ret` at __text"


def main() -> int:
    out = Path(__file__).resolve().parent / "minimal-valid.ipa"
    write_ipa(out)
    verify_ipa(out)
    digest = hashlib.sha256(out.read_bytes()).hexdigest()
    print(f"Wrote {out} ({out.stat().st_size} bytes)")
    print(f"SHA-256: {digest}")
    print("Verified: ZIP entries, method-8 Info.plist, plist values, "
          "arm64 MH_EXECUTE header, 4 load commands, 64 bytes free space, "
          "no LC_CODE_SIGNATURE, `ret` at __text.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
