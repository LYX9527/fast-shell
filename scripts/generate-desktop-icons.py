#!/usr/bin/env python3
"""
Generate Tauri v2 desktop icons (Windows multi-size icon.ico, macOS icon.icns, and PNGs)
from app/FastShell/Assets.xcassets/AppIcon.appiconset/.
"""
import pathlib
import shutil
import struct
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "app" / "FastShell" / "Assets.xcassets" / "AppIcon.appiconset"
OUT = ROOT / "desktop" / "src-tauri" / "icons"


def build_ico(png_entries: list[tuple[int, bytes]]) -> bytes:
    # ICO header: reserved=0 (u16), type=1 (u16), count (u16)
    count = len(png_entries)
    header = struct.pack("<HHH", 0, 1, count)
    dir_entries = []
    payloads = []
    offset = 6 + 16 * count
    for size, data in png_entries:
        dim = 0 if size >= 256 else size
        entry = struct.pack(
            "<BBBBHHII",
            dim,       # width
            dim,       # height
            0,         # palette colors
            0,         # reserved
            1,         # color planes
            32,        # bits per pixel
            len(data), # image size
            offset,    # offset
        )
        dir_entries.append(entry)
        payloads.append(data)
        offset += len(data)
    return header + b"".join(dir_entries) + b"".join(payloads)


def build_icns(png_entries: list[tuple[bytes, bytes]]) -> bytes:
    # Standard Apple ICNS container with PNG chunks (icp4, icp5, icp6, ic07, ic08, ic09, ic10)
    chunks = []
    for ostype, data in png_entries:
        chunks.append(ostype + struct.pack(">I", 8 + len(data)) + data)
    body = b"".join(chunks)
    return b"icns" + struct.pack(">I", 8 + len(body)) + body


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(SRC / "AppIcon-32.png", OUT / "32x32.png")
    shutil.copyfile(SRC / "AppIcon-128.png", OUT / "128x128.png")
    shutil.copyfile(SRC / "AppIcon-256.png", OUT / "128x128@2x.png")
    shutil.copyfile(SRC / "AppIcon-512.png", OUT / "icon.png")

    ico_sizes = [16, 32, 64, 128, 256]
    ico_entries = [(sz, (SRC / f"AppIcon-{sz}.png").read_bytes()) for sz in ico_sizes]
    (OUT / "icon.ico").write_bytes(build_ico(ico_entries))

    icns_types = [
        (b"icp4", 16),
        (b"icp5", 32),
        (b"icp6", 64),
        (b"ic07", 128),
        (b"ic08", 256),
        (b"ic09", 512),
        (b"ic10", 1024),
    ]
    icns_entries = [(tag, (SRC / f"AppIcon-{sz}.png").read_bytes()) for tag, sz in icns_types]
    (OUT / "icon.icns").write_bytes(build_icns(icns_entries))
    print(f"Generated Tauri icons in {OUT}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
