#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Assemble a boot.bin: the image, then whatever is appended to it.

m1n1's README says to build one with `cat`, and that is all this does — the
value is in refusing the four ways a concatenation silently produces something
that parses as less than you put in. Every one of them is quiet: the machine
boots and something you appended is simply not there.

  1. **The image must be exactly image_size long.** The payload area starts at
     `__image_end`, which is where the loader will place it in memory. A short
     file puts the payload on top of .bss and the stack instead, and the first
     thing the image does is zero .bss over it. `Tools/padimage.py` already does
     the padding; this checks it was done.
  2. **A kernel ends the scan.** `load_kernel` in m1n1's payload.c is handed
     size 0 for an in-line payload and returns NULL, because — its words —
     "kernel blobs unfortunately do not have an accurate file size header". So a
     kernel goes last, and anything after it is not ignored, it is unreachable.
  3. **A device tree's header must agree with its file size.** The scan advances
     by `fdt_totalsize`, so a tree with trailing bytes desynchronises everything
     after it, and a tree whose header is too large eats its neighbour.
  4. **A variable needs its newline, and both of m1n1's length limits.** A name
     longer than 64 bytes or a value longer than 1024 is not read as a variable
     at all; it is read as an unknown magic, and the scan stops there.

Compression is deliberately not supported. m1n1 carries tinf and minilzlib to
inflate gzip and XZ; uncompressed costs a fraction of a second of extra read and
saves carrying an inflater, so nothing here produces a compressed payload.

Usage:
  Tools/mkboot.py build/polar-boot.bin -o build/boot.bin \\
      --var chainload=b5289046-...;m1n1/boot.bin \\
      --dtb t8103-j313.dtb --kernel u-boot.bin
"""
import argparse, struct, sys

MAX_VAR_NAME = 64      # m1n1 src/payload.c
MAX_VAR_SIZE = 1024


def die(msg):
    sys.exit(f"mkboot: {msg}")


def check_image(data, path):
    if data[0x38:0x3c] != b"ARM\x64":
        die(f"{path} is not an AArch64 Image (no magic at 0x38) — "
            "hand over the .bin, never the .macho")
    image_size = struct.unpack_from("<Q", data, 0x10)[0]
    if len(data) != image_size:
        die(f"{path} is {len(data):#x} bytes but its header says image_size "
            f"{image_size:#x}. The payload must start at exactly image_size or "
            "it lands on .bss and the stack; run Tools/padimage.py on it.")
    return image_size


def check_variable(v):
    if "=" not in v:
        die(f"variable {v!r} has no '='")
    name, value = v.split("=", 1)
    if "\n" in v:
        die(f"variable {v!r} contains a newline, which terminates it early")
    # m1n1 looks for the '=' within MAX_VAR_NAME+1 bytes and the '\n' within
    # MAX_VAR_SIZE+1 after it. Past either, it is not a variable at all.
    if len(name) > MAX_VAR_NAME:
        die(f"variable name {name!r} is {len(name)} bytes; m1n1 stops looking "
            f"for '=' after {MAX_VAR_NAME}")
    if len(value) > MAX_VAR_SIZE:
        die(f"value of {name!r} is {len(value)} bytes; m1n1 stops looking for "
            f"the newline after {MAX_VAR_SIZE}")
    return (v + "\n").encode()


def check_dtb(data, path):
    if data[:4] != b"\xd0\x0d\xfe\xed":
        die(f"{path} is not a flattened device tree")
    total = struct.unpack_from(">I", data, 4)[0]
    if total != len(data):
        die(f"{path} is {len(data)} bytes but its fdt_totalsize says {total}. "
            "The scan advances by the header's value, so everything after this "
            "tree would be read at the wrong offset.")
    return data


def main():
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("image", help="the padded AArch64 Image (build/polar-boot.bin)")
    ap.add_argument("-o", "--out", required=True)
    ap.add_argument("--var", action="append", default=[], metavar="NAME=VALUE",
                    help="a payload variable; repeatable. Always emitted before "
                         "any kernel, because a kernel ends the scan.")
    ap.add_argument("--dtb", action="append", default=[], metavar="FILE",
                    help="an uncompressed device tree; repeatable")
    ap.add_argument("--kernel", metavar="FILE",
                    help="an uncompressed AArch64 Image, placed last")
    args = ap.parse_args()

    image = open(args.image, "rb").read()
    image_size = check_image(image, args.image)

    out = bytearray(image)
    parts = []

    for v in args.var:
        out += check_variable(v)
        parts.append(("variable", v, len(v) + 1))

    for path in args.dtb:
        data = check_dtb(open(path, "rb").read(), path)
        out += data
        parts.append(("devicetree", path, len(data)))

    if args.kernel:
        data = open(args.kernel, "rb").read()
        if data[0x38:0x3c] != b"ARM\x64":
            die(f"{args.kernel} has no ARM64 Image magic at 0x38")
        if data[:2] == b"\x1f\x8b" or data[:6] == b"\xfd7zXZ\x00":
            die(f"{args.kernel} is compressed; we carry no inflater")
        out += data
        parts.append(("kernel", args.kernel, len(data)))
    else:
        # Only when nothing follows: bytes after a kernel are part of the kernel
        # as far as the scan is concerned, so a terminator there is dead weight.
        out += b"\0\0\0\0"

    # Make the *output* header's image_size cover the whole object — image plus
    # everything appended — and pad the file to match. iBoot on t8142 (J813,
    # mBoot-18000.120.36) sizes the boot-object's memory region from this field
    # and panics in dmem_regioning.c when the file is larger than it says
    # ("kernelcache layout and header are not coherent"). m1n1's stage 1 and the
    # M1's iBoot tolerated a header smaller than the file — the newer iBoot does
    # not. Padding to 16 KB keeps the region page-aligned.
    #
    # This does NOT move the payloads: they still begin at the input image_size
    # (`__image_end` in memory), which is where the image's own scanner looks.
    # Only the loader's copy length grows, which is exactly what carries the
    # payloads into RAM.
    padded_size = (len(out) + 0x3fff) & ~0x3fff
    out += bytes(padded_size - len(out))
    struct.pack_into("<Q", out, 0x10, padded_size)

    open(args.out, "wb").write(out)

    print(f"{args.out}: {len(out):#x} bytes (header image_size set to {padded_size:#x})")
    print(f"  image      {args.image}  {image_size:#x}")
    at = image_size
    for kind, what, size in parts:
        print(f"  {kind:<10} +{at - image_size:#08x}  {size:#x}  {what}")
        at += size
    if not args.kernel:
        print(f"  terminator +{at - image_size:#08x}  0x4")


if __name__ == "__main__":
    main()
