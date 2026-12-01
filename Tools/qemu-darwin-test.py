#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Boot polar-boot.macho on jprx/qemu-sptm `-M darwin` (Apple-shaped machine built
from a real Apple device tree) and exercise the monitor over the s5l UART.
Env: QEMU_DARWIN (qemu-system-aarch64 from qemu-sptm), DARWIN_ASSETS (dir with
`dtree` from dt_fixup and `dummy.bin`)."""
import os, random, re, subprocess, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from serial_upload import upload

MACHO = sys.argv[1] if len(sys.argv) > 1 else "build/polar-boot.macho"
QEMU = os.environ.get("QEMU_DARWIN", os.path.expanduser("~/github/darwin-vm/qemu-sptm/build/qemu-system-aarch64"))
ASSETS = os.environ.get("DARWIN_ASSETS", os.path.expanduser("~/polar-boot-assets/darwin"))
PROMPT = b"polar-boot> "
dummy = os.path.join(ASSETS, "dummy.bin")
if not os.path.exists(dummy):
    with open(dummy, "wb") as f: f.write(bytes(16))

proc = subprocess.Popen(
    [QEMU, "-M", "darwin", "-bootkc", MACHO, "-dtree", os.path.join(ASSETS, "dtree"),
     "-tc", dummy, "-ramdisk", dummy, "-args", "polar-boot serial=3 -v",
     "-m", "2G", "-nographic", "-monitor", "none", "-no-reboot"],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
buf = bytearray(); lock = threading.Lock()
def reader():
    while True:
        b = proc.stdout.read(1)
        if not b: break
        with lock: buf.extend(b)
threading.Thread(target=reader, daemon=True).start()

def wait_for(pat: bytes, timeout=15.0) -> bytes:
    end = time.time() + timeout
    while time.time() < end:
        with lock:
            i = buf.find(pat)
            if i >= 0:
                out = bytes(buf[:i + len(pat)]); del buf[:i + len(pat)]; return out
        time.sleep(0.02)
    with lock: pending = bytes(buf)
    raise TimeoutError(f"timeout waiting for {pat!r}; pending: {pending[-3000:]!r}")

def cmd(line: str, timeout=15.0) -> str:
    proc.stdin.write(line.encode() + b"\r"); proc.stdin.flush()
    return wait_for(PROMPT, timeout).decode(errors="replace").replace("\r", "")

failures = []
def check(name, out, *patterns):
    for p in patterns:
        if not re.search(p, out, re.M):
            failures.append(f"{name}: missing /{p}/"); print(f"FAIL {name}: missing /{p}/\n{out}"); return
    print(f"ok   {name}")

try:
    banner = wait_for(PROMPT, 30).decode(errors="replace").replace("\r", "")
    check("banner", banner, r"^Hello Swift", r"^CurrentEL = EL2",
          r"^platform  = from iBoot boot_args \+ ADT", r"^model     = Macmini9,1",
          r"^cmdline   = polar-boot serial=3 -v", r"^uart      = 0x0000000235200000  apple s5l",
          r"^ram       = 0x0000000800000000 \+ 0x", r"^mmio      = 0x0200000000\+0x",
          r"^BRK resumed OK", r"^MMU enabled",
          # The watchdog probe must reach a verdict rather than hang. This
          # machine describes a `wdt` it does not implement and takes the
          # **failure** branch — checked by pinning the regex to the other one
          # and watching it go red — so it is the only coverage that branch has.
          r"^wdt       = (off \(iBoot left it armed\)|described but not implemented)")
    check("mem", cmd("mem"), r"ram       0x0000000800000000", r"image     0x0000000808000000 \.\.")
    check("v2p-uart", cmd("v2p 0x235200000"), r"0x0000000235200000 -> 0x0000000235200000  L2 device RW XN")
    check("walk", cmd("walk 0x808000000"), r"L1\[\d+\] = 0x\w+  table", r"L3\[\d+\] = 0x\w+  page")
    check("brk", cmd("brk"), r"EC=0x3c.*BRK", r"^back from brk")
    check("el1", cmd("el1 0x5"), r"^EL1: hello, CurrentEL = EL1", r"^EL2: back in monitor, exit code 0x0006")
    check("heap", cmd("heap"), r"^  class   used   free", r"slab pages \d+, large pages \d+ in \d+ allocations")
    check("heap-test", cmd("heap test", timeout=60), r"^heap test OK")
    check("heap-after", cmd("heap"), r"slab pages \d+, large pages 0 in 0 allocations")
    data = random.Random(99).randbytes(64 * 1024)
    def write(b): proc.stdin.write(b); proc.stdin.flush()
    check("load-64k", upload(write, wait_for, data, 0x8_2000_0000), r"loaded 65536 bytes at 0x0000000820000000, crc 0x[0-9a-f]{8} OK")
    check("vm", cmd("vm", timeout=30), r"^Guest: MMIO read gave 0xdeadbeef", r"^EL2: VM exit 1 \(hypercall exit, code 0x0077\)")
finally:
    proc.kill()

if failures: print(f"\n{len(failures)} FAILED"); sys.exit(1)
print("\nPASS (darwin)")
