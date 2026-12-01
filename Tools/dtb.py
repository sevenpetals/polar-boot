#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Build the small flattened device trees the tests hand to a payload.

Not a dtc: just enough of DTB v17 to say where memory is, which UART to talk
on, and where the watchdog lives — which is all our own image needs when it
is booted as someone else's payload. `boot` adds /chosen/framebuffer itself.
"""
import struct


class DTB:
    def __init__(self, address_cells=2, size_cells=2):
        self.out = bytearray()
        self.strings = bytearray()
        self.cells = (address_cells, size_cells)
        self._begin("")
        self.prop_u32("#address-cells", address_cells)
        self.prop_u32("#size-cells", size_cells)

    def _begin(self, name):
        self.out.extend(struct.pack(">I", 1))
        self.out.extend(name.encode() + b"\0")
        while len(self.out) % 4:
            self.out.append(0)

    def _end(self):
        self.out.extend(struct.pack(">I", 2))

    def _string(self, name):
        key = name.encode() + b"\0"
        at = self.strings.find(key)
        if at < 0 or (at and self.strings[at - 1] != 0):
            at = len(self.strings)
            self.strings.extend(key)
        return at

    def prop(self, name, value=b""):
        self.out.extend(struct.pack(">III", 3, len(value), self._string(name)))
        self.out.extend(value)
        while len(self.out) % 4:
            self.out.append(0)

    def prop_u32(self, name, value):
        self.prop(name, struct.pack(">I", value))

    def prop_string(self, name, value):
        self.prop(name, value.encode() + b"\0")

    def _cells(self, address, size):
        a, s = self.cells
        return (struct.pack(">Q", address)[8 - 4 * a:] + struct.pack(">Q", size)[8 - 4 * s:])

    def node(self, name):
        """A child of the root, as a context manager."""
        return _Node(self, name)

    def memory(self, base, size):
        with self.node(f"memory@{base:x}"):
            self.prop_string("device_type", "memory")
            self.prop("reg", self._cells(base, size))

    def device(self, name, compatible, base, size):
        with self.node(f"{name}@{base:x}"):
            self.prop_string("compatible", compatible)
            self.prop("reg", self._cells(base, size))
        return f"/{name}@{base:x}"

    def chosen(self, stdout_path=None, bootargs=None):
        with self.node("chosen"):
            if stdout_path:
                self.prop_string("stdout-path", stdout_path)
            if bootargs:
                self.prop_string("bootargs", bootargs)

    def build(self):
        body = bytes(self.out) + struct.pack(">II", 2, 9)     # close the root, END
        rsv = bytes(16)
        struct_off = 40 + len(rsv)
        strings_off = struct_off + len(body)
        header = struct.pack(">10I", 0xd00dfeed, strings_off + len(self.strings), struct_off,
                             strings_off, 40, 17, 16, 0, len(self.strings), len(body))
        return header + rsv + body + bytes(self.strings)


class _Node:
    def __init__(self, dtb, name):
        self.dtb, self.name = dtb, name

    def __enter__(self):
        self.dtb._begin(self.name)
        return self.dtb

    def __exit__(self, *_):
        self.dtb._end()
        return False


# The machine on this desk: an M1 (t8103) MacBook Air. Addresses from the ADT,
# and the same ones the banner prints.
T8103 = dict(ram=(0x8_0000_0000, 0x2_0000_0000),
             uart=("serial", "apple,s5l-uart", 0x2_3520_0000, 0x4000),
             # Which of the two UARTs the debug cable reaches depends on the
             # cable: a dockchannel debug cable sees only dockchannel, and a payload told
             # only about the s5l one is silent on that desk.
             dockchannel=("dockchannel-uart", "apple,dockchannel-uart", 0x2_3D12_8000, 0x8000),
             wdt=("watchdog", "apple,wdt", 0x2_3D2B_0000, 0x4000))


def for_payload(machine=T8103, bootargs=None):
    """A tree our own image can boot on: memory, a console, a way to reboot."""
    d = DTB()
    stdout = d.device(*machine["uart"])
    if "dockchannel" in machine:
        d.device(*machine["dockchannel"])
    d.device(*machine["wdt"])
    d.memory(*machine["ram"])
    d.chosen(stdout_path=stdout, bootargs=bootargs)
    return d.build()


def minimal():
    """Only what the /chosen edits need: two-cell root, a /chosen, memory."""
    d = DTB()
    d.memory(*T8103["ram"])
    d.chosen()
    return d.build()


if __name__ == "__main__":
    import sys
    sys.stdout.buffer.write(for_payload() if "--payload" in sys.argv else minimal())
