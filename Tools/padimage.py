#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Pad an AArch64 Image file with zeros up to its header's image_size, so a
loader that only copies the file (m1n1's hypervisor, some flashers) does not
leave .bss/.stack overlapping whatever it places right after the image."""
import struct, sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
assert data[0x38:0x3c] == b"ARM\x64", "not an AArch64 Image"
size = struct.unpack_from("<Q", data, 0x10)[0]
if len(data) < size:
    data += bytes(size - len(data))
    open(path, "wb").write(data)
print(f"{path}: padded to image_size {size:#x}")
