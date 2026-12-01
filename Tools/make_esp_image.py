#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Build a GPT disk image with a FAT32 EFI system partition, for host tests.

    Tools/make_esp_image.py build --out /tmp/esp --sector 512
    Tools/make_esp_image.py build --out /tmp/esp --sector 4096 --no-populate

The point of this script is to be an *oracle* rather than a mirror. The
filesystem is made by macOS's own `newfs_msdos` on an attached device, and at
512 bytes per sector macOS also mounts it and writes the files — so the
directory entries, long-filename chains and cluster allocation are the operating
system's work, not ours. A Swift reader that agrees with it agrees with
something independent.

At 4096 bytes per sector macOS will make the filesystem but will not mount it
(its msdos driver only handles 512), so that variant is structure-only. That is
still worth having: 4096 is what the internal SSD actually reports, and it is
the sector size the GPT code has to get right.

The GPT itself is built here, because `hdiutil` has no way to choose a sector
size and the real disk's is 4096.

Alongside the image it writes `manifest.json`: the partition GUIDs, and every
file's size and CRC32 as computed on the host. That is what the tests assert
against — never against this script's own idea of the layout.
"""

import argparse
import binascii
import json
import os
import plistlib
import struct
import subprocess
import sys
import time
import uuid

ESP_TYPE_GUID = uuid.UUID("C12A7328-F81F-11D2-BA4B-00A0C93EC93B")

# Files written into the filesystem. Chosen to exercise the reader rather than
# to be realistic: a short 8.3 name, a name that forces a long-filename chain,
# a file in a subdirectory, and one large enough to span many clusters.
CONTENTS = [
    ("loader.efi", 300_000),
    ("EFI/BOOT/BOOTAA64.EFI", 137),
    ("m1n1/boot.bin", 5),
    ("a-long-file-name-needing-lfn.txt", 11),
]


def run(*args, check=True):
    return subprocess.run(args, capture_output=True, text=True, check=check)


def attach(image, mount=False):
    """Attach a raw image and return (device, mountpoint or None)."""
    args = ["hdiutil", "attach", "-imagekey", "diskimage-class=CRawDiskImage",
            "-plist"]
    if not mount:
        args.append("-nomount")
    args.append(image)
    out = subprocess.run(args, capture_output=True, check=True).stdout
    entities = plistlib.loads(out)["system-entities"]
    device = mountpoint = None
    for entity in entities:
        if entity.get("mount-point"):
            device, mountpoint = entity["dev-entry"], entity["mount-point"]
            break
    if device is None:
        device = entities[0]["dev-entry"]
    return device, mountpoint


def detach(device):
    for _ in range(5):
        if subprocess.run(["hdiutil", "detach", device],
                          capture_output=True).returncode == 0:
            return
        time.sleep(0.5)


def make_filesystem(path, size_bytes, sector):
    """A FAT32 made by newfs_msdos, so its layout is not our invention."""
    with open(path, "wb") as handle:
        handle.truncate(size_bytes)
    device, _ = attach(path)
    try:
        done = run("newfs_msdos", "-F", "32", "-S", str(sector), "-c", "1",
                   "-v", "TESTESP", device, check=False)
        if done.returncode != 0:
            raise SystemExit(f"newfs_msdos failed: {done.stderr.strip()}")
        # newfs_msdos prints the geometry it chose; keep it, it is the ground
        # truth the BPB parser is checked against.
        summary = (done.stderr + done.stdout).strip().splitlines()[-1]
    finally:
        detach(device)
    return summary


def populate(path):
    """Let macOS write the files, so the directory entries are genuine."""
    device, mountpoint = attach(path, mount=True)
    if mountpoint is None:
        detach(device)
        return None
    files = {}
    try:
        for name, size in CONTENTS:
            target = os.path.join(mountpoint, name)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            # Deterministic bytes: a fixture that changes every run cannot be
            # told apart from a reader that changed.
            body = bytes((i * 7 + 13) & 0xff for i in range(size))
            with open(target, "wb") as handle:
                handle.write(body)
            files[name] = {"size": size,
                           "crc32": binascii.crc32(body) & 0xffffffff}
        subprocess.run(["sync"], check=False)
    finally:
        detach(device)
    return files


def crc32(data):
    return binascii.crc32(data) & 0xffffffff


def build_gpt(image, fs_bytes, sector, disk_guid, part_guid):
    """Wrap a filesystem image in a GPT with one ESP.

    Written by hand because `hdiutil` cannot choose a sector size, and the
    machine this is for reports 4096.
    """
    entries_bytes = 128 * 128
    entry_sectors = (entries_bytes + sector - 1) // sector
    first_usable = 2 + entry_sectors
    part_sectors = fs_bytes // sector
    last_usable = first_usable + part_sectors - 1
    total = last_usable + 1 + entry_sectors + 1      # + backup entries + header

    disk = bytearray(total * sector)

    # Protective MBR: one 0xEE partition covering the disk, clamped as the spec
    # requires when the disk does not fit in 32 bits of sectors.
    mbr = bytearray(sector)
    mbr[0x1BE] = 0x00
    mbr[0x1BF:0x1C2] = b"\x00\x02\x00"
    mbr[0x1C2] = 0xEE
    mbr[0x1C3:0x1C6] = b"\xff\xff\xff"
    struct.pack_into("<II", mbr, 0x1C6, 1, min(total - 1, 0xFFFFFFFF))
    mbr[0x1FE:0x200] = b"\x55\xAA"
    disk[0:sector] = mbr

    entries = bytearray(entries_bytes)
    struct.pack_into("<16s16sQQQ", entries, 0,
                     ESP_TYPE_GUID.bytes_le, part_guid.bytes_le,
                     first_usable, last_usable, 0)
    # The name field is 72 bytes at offset 56. Assign a slice of exactly that
    # length: a bytearray slice assignment of a different length *resizes* the
    # array, which silently shortened the entry array and made both the CRC and
    # the image wrong.
    name = "EFI SYSTEM".encode("utf-16-le")
    entries[56:56 + 72] = name + bytes(72 - len(name))
    entries_crc = crc32(bytes(entries))

    def header(my_lba, alternate_lba, entry_lba):
        head = bytearray(92)
        struct.pack_into("<8sIIIIQQQQ16sQIII", head, 0,
                         b"EFI PART", 0x00010000, 92, 0, 0,
                         my_lba, alternate_lba, first_usable, last_usable,
                         disk_guid.bytes_le, entry_lba, 128, 128, entries_crc)
        struct.pack_into("<I", head, 16, crc32(bytes(head)))
        return bytes(head)

    disk[sector:sector + 92] = header(1, total - 1, 2)
    disk[2 * sector:2 * sector + entries_bytes] = entries

    backup_entry_lba = total - 1 - entry_sectors
    disk[backup_entry_lba * sector:backup_entry_lba * sector + entries_bytes] = entries
    disk[(total - 1) * sector:(total - 1) * sector + 92] = header(
        total - 1, 1, backup_entry_lba)

    with open(image, "wb") as handle:
        handle.write(disk)
    return first_usable, part_sectors, total


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    build = sub.add_parser("build")
    build.add_argument("--out", required=True, help="directory for the image + manifest")
    build.add_argument("--sector", type=int, default=512, choices=(512, 4096))
    build.add_argument("--megabytes", type=int, default=0,
                       help="filesystem size; default is the smallest FAT32 allows")
    build.add_argument("--no-populate", action="store_true",
                       help="skip writing files (macOS cannot mount 4096-byte sectors)")
    args = parser.parse_args()

    if sys.platform != "darwin":
        raise SystemExit("this uses newfs_msdos and hdiutil, so it needs macOS")

    os.makedirs(args.out, exist_ok=True)
    # FAT32 needs at least 65525 clusters; at one sector per cluster that is the
    # floor, and it is why the 4096-byte variant is a third of a gigabyte.
    megabytes = args.megabytes or (320 if args.sector == 4096 else 64)
    fs_path = os.path.join(args.out, f"fat{args.sector}.img")
    image = os.path.join(args.out, f"esp{args.sector}.img")

    summary = make_filesystem(fs_path, megabytes * 1024 * 1024, args.sector)
    print(f"newfs_msdos: {summary}")

    files = None
    if not args.no_populate and args.sector == 512:
        files = populate(fs_path)
        if files is None:
            print("could not mount to populate; the image is structure-only")
    elif args.sector == 4096:
        print("4096-byte sectors: macOS will not mount this, so no files are "
              "written. The BPB and the GPT are still genuine.")

    with open(fs_path, "rb") as handle:
        fs_bytes = handle.read()

    disk_guid = uuid.UUID("11111111-2222-3333-4444-555555555555")
    part_guid = uuid.UUID("AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
    first, count, total = build_gpt(image, len(fs_bytes), args.sector,
                                    disk_guid, part_guid)
    with open(image, "r+b") as handle:
        handle.seek(first * args.sector)
        handle.write(fs_bytes)
    os.unlink(fs_path)

    manifest = {
        "image": os.path.basename(image),
        "sector_size": args.sector,
        "total_sectors": total,
        "disk_guid": str(disk_guid).upper(),
        "partition": {
            "index": 0,
            "type_guid": str(ESP_TYPE_GUID).upper(),
            "unique_guid": str(part_guid).upper(),
            "first_lba": first,
            "last_lba": first + count - 1,
            "name": "EFI SYSTEM",
        },
        "newfs": summary,
        "files": files or {},
    }
    with open(os.path.join(args.out, f"manifest{args.sector}.json"), "w") as handle:
        json.dump(manifest, handle, indent=1)
    print(f"wrote {image} ({total * args.sector} bytes), "
          f"partition at LBA {first}..{first + count - 1}")
    for name, facts in (files or {}).items():
        print(f"  {name:<36} {facts['size']:>7} bytes  crc32={facts['crc32']:08x}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
