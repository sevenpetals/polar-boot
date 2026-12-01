#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Generate the Swift offset table for the GPU's init data, from m1n1's own model.

    cd ~/github/m1n1/proxyclient
    AGX_FWVER=V13_5 AGX_GPU=G13 python3 <this> ~/polar-boot-assets/j313 \
        > ~/github/polar-boot/Sources/Apple/GPUInitDataLayout.swift

    # or, to read it rather than compile it:
    ... <this> ~/polar-boot-assets/j313 --text

m1n1 builds the AGX firmware's three init-data buffers out of Rust structs whose
layout is 86 version gates deep: one misjudged `#[ver]` shifts every field after
it, and the symptom would be a buffer the firmware quietly rejects. Transcribing
644 field declarations by hand is the wrong way to get that right.

m1n1 also carries a second, independent model of the same layout in Python --
`m1n1/fw/agx/initdata.py`, `construct`-based, with the same gates; the Rust was
generated from it. So this walks that model with the gates resolved for this
machine (G13 / firmware 13.5) and emits offsets into a flat byte buffer, which is
what the port actually needs: it fills a zeroed region, it does not need structs.

The three sizes are a free checksum on the whole layout. If 0x421c / 0x1884 /
0x12394 come out, the gate set is right, because every gate is upstream of them.

Only the fields m1n1 *wrote* are emitted, which is the useful subset and about a
tenth of the whole: the buffers are memset first, so a field still zero in m1n1's
own dump is a field the port does not have to write to be byte-identical. That
filter is why the tool needs the fixture set.

The emitted Swift carries offsets and widths only. `--text` prints the same table
with the value m1n1 put in each field, which is the work list to port against and
to check a field at a time rather than as a hex stare -- but those values are
per-part (this unit's core count, revision and binning are in them), so they stay
in `~/polar-boot-assets`, where the rest of this machine's numbers already live,
and out of the repository.
"""
import os
import re
import struct
import sys

sys.path.insert(0, ".")
from construct import Array, Renamed, Subconstruct  # noqa: E402
from m1n1.constructutils import Ver  # noqa: E402
from m1n1.fw.agx.initdata import AGXHWDataA, AGXHWDataB, InitData_RegionC  # noqa: E402

BUFFERS = [
    ("HWDataA", AGXHWDataA, "gpu-hw-cal-a.bin"),
    ("HWDataB", AGXHWDataB, "gpu-hw-cal-b.bin"),
    ("Globals", InitData_RegionC, "gpu-globals.bin"),
]

# `construct` format string -> (how the port sees it, width in bytes)
SCALARS = {
    "<B": ("u8", 1), "<b": ("i8", 1),
    "<H": ("u16", 2), "<h": ("i16", 2),
    "<L": ("u32", 4), "<l": ("i32", 4),
    "<I": ("u32", 4), "<i": ("i32", 4),
    "<Q": ("u64", 8), "<q": ("i64", 8),
    "<f": ("f32", 4), "<d": ("f64", 8),
}


def unwrap(con):
    """Peel the adapters (Dec, Hex, RegAdapter, ...) down to something we know."""
    while True:
        if isinstance(con, Renamed):
            con = con.subcon
        elif hasattr(con, "_off") or isinstance(con, Array):
            return con                      # a nested struct, or an array
        elif isinstance(con, Subconstruct) and not hasattr(con, "fmtstr"):
            con = con.subcon
        else:
            return con


def leaves(con, path, off, out):
    """Flatten the model to (path, absolute offset, kind, width, count)."""
    con = unwrap(con)
    fmt = getattr(con, "fmtstr", None)
    if fmt in SCALARS:
        kind, width = SCALARS[fmt]
        out.append((path, off, kind, width, 1))
        return
    if isinstance(con, Array):
        inner = unwrap(con.subcon)
        ifmt = getattr(inner, "fmtstr", None)
        if ifmt in SCALARS:
            kind, width = SCALARS[ifmt]
            out.append((path, off, kind, width, con.count))
            return
        stride = con.subcon.sizeof()
        for i in range(con.count):
            leaves(con.subcon, f"{path}[{i}]", off + i * stride, out)
        return
    if hasattr(con, "_off") and hasattr(con, "subcon"):
        base = off
        for sub in con.subcon.subcons:
            try:
                size = sub.sizeof()
            except Exception:
                size = None
            if isinstance(sub, Ver):
                if not sub._active():        # gated out for this firmware
                    continue
                sub = sub.subcon
            name = getattr(sub, "name", None)
            if name and not name.startswith("_"):
                leaves(sub, f"{path}.{name}" if path else name, base, out)
            if size is None:
                break
            base += size
        return
    # Bytes / HexDump / Const: opaque to us, but recorded so nothing is dropped.
    try:
        out.append((path, off, "bytes", con.sizeof(), 1))
    except Exception:
        pass


def camel(name):
    parts = re.split(r"[._]+", re.sub(r"\[(\d+)\]", r"_\1", name))
    return parts[0] + "".join(p[:1].upper() + p[1:] for p in parts[1:] if p)


def values(blob, off, kind, width, count):
    """What m1n1 put there, as the port will have to spell it."""
    fmt = {"u8": "B", "i8": "b", "u16": "H", "i16": "h", "u32": "I", "i32": "i",
           "u64": "Q", "i64": "q", "f32": "f", "f64": "d"}.get(kind)
    if fmt is None:                          # an opaque blob: show it as bytes
        return blob[off:off + width]
    return list(struct.unpack_from("<" + fmt * count, blob, off))


def render(vs, kind):
    if isinstance(vs, (bytes, bytearray)):
        return " ".join(f"{b:02x}" for b in vs)
    if kind.startswith("f"):
        return ", ".join(repr(v) for v in vs)
    return ", ".join(hex(v) if v > 9 else str(v) for v in vs)


def main():
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    root = os.path.expanduser(sys.argv[1])
    text = "--text" in sys.argv

    if not text:
        print("// Generated by Tools/gpu_initdata_layout.py from m1n1's own `construct`")
        print("// model of the AGX init data -- do not edit by hand, re-run the tool.")
        print("//")
        print("// The AGX firmware's three init-data buffers are one flat layout, 86")
        print("// version gates deep, resolved here for G13 / firmware 13.5 (this J313).")
        print("// A port that fills a zeroed region wants the offsets, not the structs,")
        print("// so that is what this is. The sizes are the checksum: every gate is")
        print("// upstream of them, so matching m1n1's `debug,*-size` means the gates are")
        print("// right.")
        print("//")
        print("// Only the fields m1n1 actually writes appear -- the rest of each buffer")
        print("// stays zero and needs no code. What m1n1 puts *in* them is per-part, so")
        print("// it is not here: `--text` prints it from the fixture set.")
        print("")

    written = 0
    for label, cls, name in BUFFERS:
        path = os.path.join(root, name)
        size = cls.sizeof()
        if not os.path.exists(path):
            print(f"no {name} in {root} -- capture_fixtures.py records it", file=sys.stderr)
            return 1
        blob = open(path, "rb").read()
        if len(blob) < size:
            print(f"{name} is {len(blob):#x}, the model says {size:#x}", file=sys.stderr)
            return 1
        out = []
        leaves(cls, "", 0, out)
        live = []
        seen = set()
        for field in out:
            fpath, off, kind, width, count = field
            if any(blob[off:off + width * count]):
                sname = camel(fpath)
                if sname in seen:
                    continue
                seen.add(sname)
                live.append((sname, field))
        written += len(live)
        if text:
            print(f"\n=== {label} ({cls.name}): {len(live)} of {len(out)} fields "
                  f"written, in {size:#x} bytes ===")
            for sname, (fpath, off, kind, width, count) in live:
                vs = values(blob, off, kind, width, count)
                shown = render(vs, kind) if vs is not None else "?"
                print(f"  [{off:5x}] {fpath:<48} {kind}"
                      f"{('x%d' % count) if count > 1 else '  '}  {shown}")
            continue
        print(f"/// `{cls.name}` -- {len(live)} of {len(out)} fields are written.")
        print(f"enum {label}Layout {{")
        print(f"    static let size = {size:#x}")
        print("")
        for sname, (fpath, off, kind, width, count) in live:
            vs = values(blob, off, kind, width, count)
            note = f"{kind}" + (f" x{count}" if count > 1 else "")
            print(f"    static let {sname} = {off:#x}  // {note}")
        print("}")
        print("")
    print(f"// {written} fields in all.", file=sys.stderr if text else sys.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
