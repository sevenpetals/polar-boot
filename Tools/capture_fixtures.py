#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Capture one coherent set of device-tree fixtures from the machine.

    Tools/capture_fixtures.py --out ~/polar-boot-assets/j313 \
        --input-dtb /path/to/t8103-j313.dtb

Run it from m1n1's proxyclient directory (it imports m1n1.setup). What comes
back:

    adt.bin      Apple's own tree, as iBoot left it
    input.dtb    the tree handed to kboot_prepare_dt — a copy of the input,
                 kept so the comparison is against what was actually used
    m1n1.dtb     the tree m1n1 prepares from it: the golden file
    facts.txt    what a fixup needs and cannot read from either tree —
                 including the two kinds of answer that live in hardware
                 rather than in a tree: the ATC PHY's fuse words, and the
                 display IOMMUs' page tables digested into
                 `mapping <iommu> <stream> <paddr> <iova> <size>` lines. With
                 those recorded, the host can check the properties that
                 otherwise only a hardware run can see.
    manifest.txt sha256 of each, and the machine it came from

One session, one manifest, because three files from three boots differ in
every per-boot carveout address and an allowlist written to paper over that
hides a real regression for good. The comparator refuses to run on a set
whose hashes do not match.

Fixtures stay out of the repository: an ADT carries the machine's serial
number, its MAC addresses and its Wi-Fi calibration.
"""
import hashlib, os, re, struct, subprocess, sys, termios, threading, time

sys.path.insert(0, ".")


def arg(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


OUT = os.path.expanduser(arg("--out", "~/polar-boot-assets/fixtures"))
INPUT_DTB = os.path.expanduser(arg("--input-dtb", ""))
CONSOLE = arg("--console", "/dev/cu.usbserial-0")
RESET = arg("--reset")
# Only these IOMMUs are read. Reading a powered-down DART's registers hangs the
# machine, so "record all of them" is not on offer; the display ones are on
# because the screen is on.
DARTS = arg("--darts", "dart-dcp,dart-disp0").split(",")


def watch_console(path):
    """m1n1 prints where it put the prepared tree, and only there."""
    buf = bytearray()
    try:
        fd = os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    except OSError as e:
        print(f"cannot watch {path}: {e}")
        return buf
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0
    a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    a[6][termios.VMIN] = a[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, a)
    os.set_blocking(fd, True)

    def pump():
        while True:
            try:
                b = os.read(fd, 4096)
            except OSError:
                break
            if b:
                buf.extend(b)
            else:
                time.sleep(0.02)
    threading.Thread(target=pump, daemon=True).start()
    return buf


def record_fuses(p_, chip_id):
    """The ATC PHY's calibration is in the fuse block and nowhere else. Record
    the words m1n1's tables read, so the host can work out the same
    `apple,tunable-common-a` we do."""
    # Six words, not four: the last row of port 1's table reads a pair
    # starting at the end of the block, so the word past it is part of the
    # answer.
    blocks = {0x8103: (0x23d2bc430, 6)}          # t8103: both ports' fuses
    if chip_id not in blocks:
        print(f"no fuse block known for chip {chip_id:#x}; not recording any")
        return []
    base, words = blocks[chip_id]
    out = []
    for i in range(words):
        address = base + i * 4
        out.append(f"register {address:#x} {p_.read32(address):#x}")
    print(f"recorded {words} fuse words at {base:#x}")
    return out


def fdt_nodes(blob):
    """Every node in a flattened tree, as path -> {property: bytes}. Small
    because it only has to walk what m1n1 just produced, and worth having here
    rather than shelling out to dtc: the memory we want to read is only live
    while this session is."""
    magic, total, off_struct, off_strings = struct.unpack_from(">IIII", blob, 0)
    size_strings, size_struct = struct.unpack_from(">II", blob, 32)
    if magic != 0xd00dfeed:
        raise ValueError(f"not a flattened tree: magic {magic:#x}")
    strings = blob[off_strings:off_strings + size_strings]
    out, path, at = {}, [], off_struct
    end = off_struct + size_struct
    while at < end:
        (token,) = struct.unpack_from(">I", blob, at)
        at += 4
        if token == 1:                                  # BEGIN_NODE
            name = blob[at:blob.index(b"\0", at)].decode(errors="replace")
            at += (len(name) + 4) & ~3
            path.append(name)
            out["/" + "/".join(p for p in path if p)] = {}
        elif token == 2:                                # END_NODE
            path.pop()
        elif token == 3:                                # PROP
            length, name_off = struct.unpack_from(">II", blob, at)
            at += 8
            name = strings[name_off:strings.index(b"\0", name_off)].decode()
            out["/" + "/".join(p for p in path if p)][name] = blob[at:at + length]
            at += (length + 3) & ~3
        elif token == 9:                                # END
            break
    return out


def record_gpu_identity(u, p_, chip_id):
    """Which part this is, which the GPU init data needs and no tree carries.

    Three MMIO reads off `/arm-io/sgx` reg[0], the block already powered because
    m1n1 turned it on to build its own init data in the same session: the
    revision (`id_version >> 8` through m1n1's table), the core count, and which
    cores are fused on. All three are per-part.

    Reading them needs the base, and the base is not the raw `reg` value — it is
    relative to `/arm-io`'s ranges. `u.adt` resolves that for us, which is the
    difference between this working and a data abort that looks like a
    powered-down block."""
    offsets = {0x8103: (0xd04000, 0xd04010, 0xd01500)}
    if chip_id not in offsets:
        print(f"no GPU register map known for chip {chip_id:#x}; not recording any")
        return []
    try:
        base = u.adt["/arm-io/sgx"].get_reg(0)[0]
    except Exception as e:
        print(f"cannot find the sgx base: {e}")
        return []
    out = []
    for offset in offsets[chip_id]:
        address = base + offset
        out.append(f"register {address:#x} {p_.read32(address):#x}")
    print(f"recorded 3 GPU identity registers at {base:#x}")
    return out


def record_gpu_initdata(iface, prepared, files):
    """m1n1's GPU init data, as bytes. There is no golden copy of this anywhere
    in m1n1 — no fixture, no test, no dump tool — so the only authoritative
    version for this machine is the one it just built, still sitting at the
    addresses its own tree names. Port against this, not against a hope."""
    lines = []
    try:
        nodes = fdt_nodes(prepared)
    except Exception as e:
        print(f"cannot read the prepared tree: {e}")
        return lines
    for name, file in (("globals", "gpu-globals.bin"),
                       ("hw-cal-a", "gpu-hw-cal-a.bin"),
                       ("hw-cal-b", "gpu-hw-cal-b.bin")):
        node = nodes.get(f"/reserved-memory/{name}")
        if not node or "reg" not in node or len(node["reg"]) < 16:
            print(f"  {name}: not in the prepared tree")
            continue
        address, size = struct.unpack(">QQ", node["reg"][:16])
        if not address or not size or size > 1 << 20:
            continue
        files[file] = iface.readmem(address, size)
        lines.append(f"gpu-initdata {name} {address:#x} {size:#x} {file}")
        print(f"  {name}: {size:#x} bytes at {address:#x} -> {file}")
    # and the struct sizes m1n1 recorded, which are what the layout has to
    # reproduce before any of the contents matter
    gpu = next((n for p, n in nodes.items() if p.endswith("/gpu@206400000")), None)
    for prop in ("debug,globals-size", "debug,hw-cal-a-size", "debug,hw-cal-b-size"):
        if gpu and prop in gpu and len(gpu[prop]) == 4:
            (value,) = struct.unpack(">I", gpu[prop])
            lines.append(f"gpu-size {prop} {value:#x}")
            print(f"  {prop} = {value:#x}")
    return lines


def record_manifests(u, iface, files):
    """The SEP's manifests: the ADT gives an address and a length, and the bytes
    are in iBoot's own region above the top of usable RAM — not in any tree, and
    not in the memory we hand a payload. Record them so the host can check the
    properties we build from them."""
    lines = []
    try:
        node = u.adt["/chosen/boot-object-manifests"]
    except (KeyError, AttributeError):
        print("no /chosen/boot-object-manifests in the ADT")
        return lines
    for key, name in (("lpol", "sep-lpol.bin"), ("ibot", "sep-ibot.bin")):
        raw = getattr(node, key, None)
        if raw is None:
            continue
        # proxyclient hands back parsed values where it can — a pair of u64s for
        # a 16-byte property — and raw bytes where it cannot.
        if isinstance(raw, (bytes, bytearray)):
            address, length = struct.unpack("<QQ", bytes(raw)[:16])
        else:
            values = list(raw) if hasattr(raw, "__iter__") else [raw]
            if len(values) < 2:
                continue
            address, length = int(values[0]), int(values[1])
        if not address or not length or length > 64 * 1024:
            continue
        files[name] = iface.readmem(address, length)
        lines.append(f"bytes {address:#x} {length} {name}")
        print(f"  {key}: {length} bytes at {address:#x} -> {name}")
    return lines


def record_dart(u, p_, iface, name):
    """One IOMMU's page tables, digested: every contiguous run where an IOVA
    and a physical address advance together. This is the reverse lookup a
    display fixup needs (m1n1's `dart_search`), recorded rather than answered,
    so the host is checking our arithmetic and not our expectations."""
    try:
        node = u.adt[f"/arm-io/{name}"]
    except (KeyError, AttributeError):
        node = None
    if node is None:
        print(f"  {name}: not in the ADT")
        return []
    base = node.get_reg(0)[0]
    compat = " ".join(node.compatible)
    if "dart,t8020" not in compat and "dart,t6000" not in compat:
        print(f"  {name}: {compat} is not a layout this records")
        return []

    PAGE = 0x4000
    lines, runs = [], 0
    for stream in range(16):
        tcr = p_.read32(base + 0x100 + stream * 4)
        if not (tcr & (1 << 7)) or (tcr & (1 << 8)):     # translation off, or bypassed
            continue
        for index in range(4):
            ttbr = p_.read32(base + 0x200 + (4 * stream + index) * 4)
            if not (ttbr & (1 << 31)):
                continue
            l1 = (ttbr & 0x7fffffff) << 12
            level1 = iface.readmem(l1, PAGE)
            run = None
            for i1 in range(PAGE // 8):
                e1 = int.from_bytes(level1[i1 * 8:i1 * 8 + 8], "little")
                if not (e1 & 1):
                    continue
                level2 = iface.readmem(e1 & 0xffffffc000, PAGE)
                for i2 in range(PAGE // 8):
                    e2 = int.from_bytes(level2[i2 * 8:i2 * 8 + 8], "little")
                    iova = (index << 36) | (i1 << 25) | (i2 << 14)
                    paddr = e2 & 0xffffffc000
                    if not (e2 & 1):
                        continue
                    if run and run[1] + run[2] == iova and run[0] + run[2] == paddr:
                        run = (run[0], run[1], run[2] + PAGE)
                    else:
                        if run:
                            lines.append(f"mapping {base:#x} {stream} {run[0]:#x} {run[1]:#x} {run[2]:#x}")
                            runs += 1
                        run = (paddr, iova, PAGE)
            if run:
                lines.append(f"mapping {base:#x} {stream} {run[0]:#x} {run[1]:#x} {run[2]:#x}")
                runs += 1
    print(f"  {name} at {base:#x}: {runs} mapped runs")
    return lines


def main():
    if not INPUT_DTB or not os.path.exists(INPUT_DTB):
        print("--input-dtb must name the device tree to prepare")
        return 2
    os.makedirs(OUT, exist_ok=True)

    if RESET:
        print(f"--- reset: {RESET} ---")
        subprocess.run(RESET, shell=True, capture_output=True)
        time.sleep(12)

    console = watch_console(CONSOLE)
    time.sleep(0.5)
    console.clear()

    import m1n1.setup as m1n1                                  # the proxy session
    u, p_, iface = m1n1.u, m1n1.p, m1n1.iface

    files = {}

    # Apple's tree. Take the bytes proxyclient already fetched and parsed rather
    # than re-reading them: `u.adt` is what every accessor below reads, so a
    # second read that disagreed with it would poison the whole set quietly.
    # (`virt_base` can come back looking negative — 0xfffffffffe078000 on one
    # boot — and the address arithmetic has to wrap the way C does. proxyclient
    # does that in proxyutils.py; we just take its answer.)
    adt_phys = (u.ba.devtree - u.ba.virt_base + u.ba.phys_base) & 0xffff_ffff_ffff_ffff
    adt_size = u.ba.devtree_size
    print(f"ADT at {adt_phys:#x}, {adt_size} bytes")
    files["adt.bin"] = bytes(u.adt_data)
    if len(files["adt.bin"]) != adt_size:
        print(f"ADT is {len(files['adt.bin'])} bytes, boot_args says {adt_size}")
        return 1
    # And check it before anything downstream trusts it: a tree that parses to
    # one node, or whose walk runs off the end, is a set not worth writing. This
    # has happened — a bad address gave 376 KB that passed every sanity check
    # except being a device tree.
    try:
        import m1n1.adt as adtmod
        parsed = adtmod.load_adt(files["adt.bin"])
        nodes = sum(1 for _ in parsed.walk_tree()) if hasattr(parsed, "walk_tree") else 0
        assert parsed["/chosen"] is not None and parsed["/arm-io/sgx"] is not None
        print(f"ADT parses: /chosen and /arm-io/sgx are there")
    except Exception as e:
        print(f"the ADT we captured does not parse: {e}")
        return 1

    # The input, byte for byte as m1n1 will see it.
    files["input.dtb"] = open(INPUT_DTB, "rb").read()
    dtb_addr = u.malloc(len(files["input.dtb"]))
    iface.writemem(dtb_addr, files["input.dtb"])

    # And what m1n1 makes of it.
    mark = len(console)
    if p_.kboot_prepare_dt(dtb_addr):
        print("kboot_prepare_dt failed")
        return 1
    time.sleep(1.5)
    text = bytes(console[mark:]).decode(errors="replace")
    found = re.findall(r"FDT prepared at (0x[0-9a-f]+)", text)
    if not found:
        print("m1n1 did not say where it put the tree; is --console right?")
        open(os.path.join(OUT, "prepare-console.txt"), "w").write(text)
        return 1
    prepared = int(found[-1], 16)
    total = int.from_bytes(iface.readmem(prepared, 8)[4:8], "big")
    print(f"prepared tree at {prepared:#x}, {total} bytes")
    files["m1n1.dtb"] = iface.readmem(prepared, total)

    # What a fixup needs and neither tree carries.
    root = u.adt                                   # the root node itself
    model = getattr(root, "model", "?")
    facts = [
        f"model {model}",
        f"chip-id {getattr(root, 'chip_id', 0):#x}",
        f"board-id {getattr(root, 'board_id', 0):#x}",
        f"ram {u.ba.phys_base:#x} {u.ba.mem_size:#x}",
        f"ram-actual {u.ba.mem_size_actual:#x}",
        f"virt-base {u.ba.virt_base:#x}",
        f"framebuffer {u.ba.video.base:#x} {u.ba.video.width} {u.ba.video.height} "
        f"{u.ba.video.stride} {u.ba.video.depth:#x}",
        f"adt {adt_phys:#x} {adt_size}",
        f"prepared {prepared:#x} {total}",
    ]
    chip_id = getattr(u.adt["/chosen"], "chip_id", 0)
    facts.append(f"chosen-chip-id {chip_id:#x}")
    facts += record_fuses(p_, chip_id)
    facts += record_gpu_identity(u, p_, chip_id)
    print("recording the SEP manifests:")
    facts += record_manifests(u, iface, files)
    print("recording the GPU init data m1n1 built:")
    facts += record_gpu_initdata(iface, files["m1n1.dtb"], files)
    print("recording IOMMU page tables:")
    for name in DARTS:
        facts += record_dart(u, p_, iface, name.strip())
    files["facts.txt"] = ("\n".join(facts) + "\n").encode()

    lines = [f"captured {time.strftime('%Y-%m-%d %H:%M:%S')}", f"model {model}"]
    for name, data in files.items():
        path = os.path.join(OUT, name)
        with open(path, "wb") as f:
            f.write(data)
        lines.append(f"{hashlib.sha256(data).hexdigest()}  {name}  {len(data)}")
        print(f"  {name}: {len(data)} bytes")
    with open(os.path.join(OUT, "manifest.txt"), "w") as f:
        f.write("\n".join(lines) + "\n")
    print(f"--- wrote {OUT} ---")
    return 0


if __name__ == "__main__":
    sys.exit(main())
