#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Rewrite U-Boot's built-in environment in the binary, before it is loaded.

U-Boot reconfigures the UART to `baudrate` once it has relocated, so a
console that was fine for the banner goes quiet a line later unless the
environment agrees with the wire. m1n1's own freebsd.py does the same edit;
this is the same idea with the anchor U-Boot 2026.04 actually uses (it
dropped `distro_bootcmd` for bootstd, so `bootcmd=run distro_bootcmd` is no
longer in the blob and looking for it finds nothing).

The block is a fixed byte span of NUL-separated `key=value` entries ending in
a double NUL: the result must fit, which is what dropping entries is for.
"""


def span(blob):
    """(start, length) of the default environment block."""
    start = blob.find(b"bootcmd=")
    if start < 0:
        raise ValueError("no default environment in this binary")
    end = blob.find(b"\x00\x00", start)
    if end < 0:
        raise ValueError("unterminated environment block")
    return start, end - start


def entries(blob):
    start, length = span(blob)
    return [e.decode("ascii") for e in bytes(blob[start:start + length]).split(b"\x00") if e]


def patch(blob, updates=None, drop=()):
    """Set `updates` (a dict) and remove `drop` (keys), keeping the span."""
    updates = dict(updates or {})
    start, length = span(blob)
    kept = []
    for entry in entries(blob):
        key = entry.split("=", 1)[0]
        if key in updates or key in drop:
            continue
        kept.append(entry)
    kept += [f"{k}={v}" for k, v in updates.items() if k not in drop]
    new = b"\x00".join(e.encode("ascii") for e in kept)
    if len(new) > length:
        raise ValueError(f"new environment is {len(new)} bytes, only {length} available; "
                         f"drop something")
    out = bytearray(blob)
    out[start:start + length] = new.ljust(length, b"\x00")
    return bytes(out)


if __name__ == "__main__":
    import sys
    blob = open(sys.argv[1], "rb").read()
    if len(sys.argv) == 2:
        for e in entries(blob):
            print(e)
    else:
        args = sys.argv[3:]
        updates = dict(a.split("=", 1) for a in args if "=" in a)
        drop = [a for a in args if "=" not in a]
        open(sys.argv[2], "wb").write(patch(blob, updates, drop))
        print(f"wrote {sys.argv[2]}")
