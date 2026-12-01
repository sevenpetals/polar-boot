#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Wrap polar-boot.bin (an AArch64 Linux Image) in a minimal Mach-O so iBoot-style
loaders accept it: one LC_SEGMENT_64 named __TEXT_EXEC covering image_size
(file padded to the full size so .bss/stack come pre-zeroed and loaders that
scan the segment don't run off the file) and an LC_UNIXTHREAD whose pc is the
image base (the Image header's first word is the boot branch).

Usage: mkmacho.py <in.bin> <out.macho> [--vmaddr 0xfffffe0008000000]"""
import struct, sys

MH_MAGIC_64, CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL, MH_EXECUTE = 0xfeedfacf, 0x0100000c, 0, 2
LC_SEGMENT_64, LC_UNIXTHREAD = 0x19, 0x5
ARM_THREAD_STATE64, ARM_THREAD_STATE64_COUNT = 6, 68
VM_PROT_RWX = 7
PAGE = 0x4000

def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    vmaddr = 0xfffffe0008000000
    if "--vmaddr" in sys.argv: vmaddr = int(sys.argv[sys.argv.index("--vmaddr") + 1], 0)
    src, dst = args[0], args[1]
    image = bytearray(open(src, "rb").read())
    assert image[0x38:0x3c] == b"ARM\x64", "input is not an AArch64 Image"
    image_size = struct.unpack_from("<Q", image, 0x10)[0]
    assert image_size >= len(image)
    image += bytes(image_size - len(image))                    # pre-zero .bss + stack

    seg = struct.pack("<II16sQQQQiiII", LC_SEGMENT_64, 72, b"__TEXT_EXEC", vmaddr, image_size,
                      PAGE, image_size, VM_PROT_RWX, VM_PROT_RWX, 0, 0)
    state = [0] * 32 + [vmaddr] + [0]                          # x0..x28, fp, lr, sp, pc, cpsr
    thread = struct.pack("<IIII", LC_UNIXTHREAD, 16 + 8 + ARM_THREAD_STATE64_COUNT * 4,
                         ARM_THREAD_STATE64, ARM_THREAD_STATE64_COUNT)
    thread += struct.pack("<33QI", *state[:33], 0)
    cmds = seg + thread
    header = struct.pack("<IiiIIIII", MH_MAGIC_64, CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL, MH_EXECUTE,
                         2, len(cmds), 0, 0)
    blob = header + cmds
    blob += bytes(PAGE - len(blob))
    open(dst, "wb").write(blob + image)
    print(f"{dst}: vmaddr {vmaddr:#x} image_size {image_size:#x} (loads at dram_base + {vmaddr & ((1 << 35) - 1):#x})")

if __name__ == "__main__":
    main()
