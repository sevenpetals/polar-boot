#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Drive the polar-boot monitor on QEMU through the serial console and check
each command's output. Usage: qemu-monitor-test.py build/polar-boot.elf"""
import os, random, re, struct, subprocess, sys, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from serial_upload import upload
from serial_download import download, crc32

ELF = sys.argv[1] if len(sys.argv) > 1 else "build/polar-boot.bin"
os.environ["PATH"] = "/opt/homebrew/bin:" + os.environ.get("PATH", "")
PROMPT = b"polar-boot> "
EL = int(os.environ.get("EL", "2"))
VHE = os.environ.get("VHE") == "1"

proc = subprocess.Popen(
    ["qemu-system-aarch64", "-M", f"virt,virtualization={'on' if EL == 2 else 'off'},gic-version=3", "-cpu", "max",
     "-m", "1G", "-nographic", "-monitor", "none", "-no-reboot", "-kernel", ELF],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
buf = bytearray()
lock = threading.Lock()

def reader():
    while True:
        b = proc.stdout.read(1)
        if not b: break
        with lock: buf.extend(b)
threading.Thread(target=reader, daemon=True).start()

def wait_for(pat: bytes, timeout=10.0) -> bytes:
    """Wait until `pat` appears; return and consume everything up to and including it."""
    end = time.time() + timeout
    while time.time() < end:
        with lock:
            i = buf.find(pat)
            if i >= 0:
                out = bytes(buf[:i + len(pat)]); del buf[:i + len(pat)]
                return out
        time.sleep(0.02)
    with lock: pending = bytes(buf)
    raise TimeoutError(f"timeout waiting for {pat!r}; pending: {pending[-4000:]!r}")

def cmd(line: str, timeout=10.0) -> str:
    proc.stdin.write(line.encode() + b"\r"); proc.stdin.flush()
    out = wait_for(PROMPT, timeout)
    return out.decode(errors="replace").replace("\r", "")

def write(b):
    proc.stdin.write(b)
    proc.stdin.flush()

failures = []
def check(name, out, *patterns):
    for p in patterns:
        if not re.search(p, out, re.M):
            failures.append(f"{name}: missing /{p}/")
            print(f"FAIL {name}: missing /{p}/\n{out}")
            return
    print(f"ok   {name}")

try:
    wait_for(PROMPT, 15)
    check("help", cmd("help"), r"^  md <addr>", r"^  v2p <va>")
    # No Apple tree on QEMU: the PCIe bring-up has nothing to do and says so
    # rather than touching addresses that mean something else here.
    check("pcie-none", cmd("pcie"), r"^pcie: no Apple device tree")
    # Same for the display coprocessor: no tree, no takeover, no stray MMIO.
    check("dcp-none", cmd("dcp"), r"^dcp: no Apple device tree")
    check("dcp-power-no-smc", cmd("dcp power on"), r"^dcp: the SMC is not up")
    check("smc-write-no-smc", cmd("smc write pcIO 0100800000000f00"), r"^smc: not up yet")
    # USB-C DP alt mode is M6-only: on anything else it refuses before it
    # touches a PD controller, a PHY or a DCPEXT.
    check("dcp-dp-none", cmd("dcp dp 2"), r"^dp: USB-C DP alt mode is only known on t8152")
    check("dcp-dpcd-usage", cmd("dcp dpcd"), r"usage: dcp dpcd")
    check("version", cmd("version"), r"polar-boot 0\.1")
    # QEMU's console is a PL011, which has no s5l divisor: the command is wired
    # and reports so rather than silently doing nothing. The real rate change is
    # exercised on hardware (hardware_test.py), where the backend is the s5l.
    check("baud", cmd("baud 1500000"), r"baud -> 1500000", r"no divisor")
    # usb bring-up is a state toggle, not another positional boot flag; it
    # answers even without an Apple tree (QEMU).
    check("usb-boot-off", cmd("usb boot off"), r"usb boot: off")
    check("usb-boot-on",  cmd("usb boot on"),  r"usb boot: on")
    if VHE: check("regs", cmd("regs"), r"SCTLR_EL2 = 0x0000000030d01805", r"TTBR0_EL2 = 0x000000004", r"TTBR1_EL2 = 0x0000000000000000")
    elif EL == 2: check("regs", cmd("regs"), r"SCTLR_EL2 = 0x0000000030c51835", r"TTBR0_EL2 = 0x000000004")
    else: check("regs", cmd("regs"), r"^EL1:", r"SCTLR_EL1 = 0x0000000030d5183d", r"TTBR0_EL1 = 0x000000004")
    check("cpu", cmd("cpu"), r"MIDR_EL1  = 0x00000000000f0510", r"PARange   = 48 bits")
    check("mem", cmd("mem"), r"ram       0x0000000040000000 \+ 0x0000000040000000", r"free / \d+ pages")
    if VHE: check("mmu", cmd("mmu"), r"MMU: enabled", r"TCR_EL2   = 0x000000054090b510", r"\(VHE\)")
    else: check("mmu", cmd("mmu"), r"MMU: enabled", r"TCR_EL2   = 0x000000008085b510" if EL == 2 else r"TCR_EL1   = 0x000000054090b510")
    check("mw", cmd("mw 0x40100000 0x1122334455667788"), r"0x0000000040100000 <- 0x1122334455667788")
    check("mr", cmd("mr 0x40100000"), r"0x0000000040100000: 0x1122334455667788")
    check("mw.b", cmd("mw.b 0x40100008 0x41"), r"<- 0x41")
    check("md", cmd("md 0x40100000 16"), r"0x0000000040100000: 88 77 66 55 44 33 22 11  41 00 00 00 00 00 00 00  \|\.wfUD3\"\.A\.{7}\|")
    check("v2p-uart", cmd("v2p 0x9000000"), r"0x0000000009000000 -> 0x0000000009000000  L2 device RW XN")
    check("v2p-text", cmd("v2p 0x40200000"), r"L3 normal RW X$")   # relocatable Image at RAM+2MB
    check("walk", cmd("walk 0x40000000"), r"L0\[0\] = 0x\w+  table", r"L3\[0\] = 0x\w+  page")
    # Map an alias: VA 0x1_0000_0000 -> the page we just wrote, read it back through the alias.
    check("map", cmd("map 0x100000000 0x40100000 0x4000 ro"), r"^mapped")
    check("v2p-alias", cmd("v2p 0x100000000"), r"0x0000000100000000 -> 0x0000000040100000  L3 normal RO XN")
    check("mr-alias", cmd("mr 0x100000000"), r"0x0000000100000000: 0x1122334455667788")
    check("unmap", cmd("unmap 0x100000000 0x4000"), r"^unmapped")
    check("v2p-gone", cmd("v2p 0x100000000"), r"0x0000000100000000 -> unmapped")
    check("brk", cmd("brk"), r"EC=0x3c.*BRK", r"^back from brk")
    if EL == 2:
        check("el1", cmd("el1 0x7"),
              r"^EL1: hello, CurrentEL = EL1, arg = 0x0007", r"^EL1: SCTLR_EL1 = 0x0000000030d01805",
              r"^EL2: hypercall ping from EL1", r"^EL1: ping returned 0x42", r"^EL1: via hypercall putByte",
              r"^  vector  = 4 sync \(current EL, SPx\)\n  EL      = EL1\n  ESR     = 0x00000000f2000000  EC=0x3c",
              r"^EL1: BRK resumed at EL1", r"^EL2: hypercall exit, code 0x0008",
              r"^EL2: back in monitor, exit code 0x0008, hypercalls so far 29")
        check("vm", cmd("vm", timeout=20),
              r"^EL2: VM1 VTTBR=0x000100004\w+ VTCR=0x000000008002b598",
              r"^Guest: hello from EL1, RAM at IPA 0x0080000000",
              r"^Guest: RAM\[0\] readback 0x1122334455667788",
              r"^Guest: MMIO read gave 0xa5a51234",
              r"^Guest: MMIO ldp gave 0x00000000a5a51234 0xcafef00d00000001",
              r"^EL2: hypercall exit, code 0x0077",
              r"^EL2: VM exit 1 \(hypercall exit, code 0x0077\)",
              r"^EL2: MMIO reads 2, writes 2",
              r"^EL2: guest RAM\[0\] = 0x1122334455667788  RAM\[1\] = 0xffffffff7fffffff",
              r"^EL2: MMIO backing \[\+0x08\] = 0xcafef00d00000001  \[\+0x10\] = 0x000000000000005a")
        hcr_re = r"HCR_EL2   = 0x00000004880000\w\w" if VHE else r"HCR_EL2   = 0x00000000800000\w\w"
        check("regs-after-vm", cmd("regs"), hcr_re, r"VTTBR_EL2 = 0x0000000000000000")
        check("regs-after-el1", cmd("regs"), hcr_re)
    else:
        check("el1-refused", cmd("el1"), r"needs EL2")
        check("vm-refused", cmd("vm"), r"needs EL2")
    check("irq", cmd("irq"), r"controller = GICv3", r"timer      = off", r"CNTFRQ     = \d+ Hz")
    check("timer-start", cmd("timer 100"), r"^timer at 100 Hz")
    time.sleep(1.0)
    out = cmd("irq")
    check("timer-ticks", out, r"timer      = 100 Hz, INTID \d+", r"ticks      = \d+")
    ticks = int(re.search(r"ticks      = (\d+)", out).group(1))
    if not 50 <= ticks <= 200:
        failures.append(f"timer: {ticks} ticks in ~1 s")
        print(f"FAIL timer: {ticks} ticks in ~1 s")
    else:
        print(f"ok   timer ({ticks} ticks in ~1 s)")
    check("timer-off", cmd("timer off"), r"^timer off")
    heap_before = cmd("heap")
    check("heap", heap_before, r"^  class   used   free", r"slab pages \d+, large pages (\d+) in (\d+) allocations")
    m = re.search(r"large pages (\d+) in (\d+) allocations", heap_before)
    base_large = (m.group(1), m.group(2)) if m else ("0", "0")
    check("heap-test", cmd("heap test", timeout=60), r"^heap test OK")
    check("heap-after", cmd("heap"), rf"slab pages \d+, large pages {base_large[0]} in {base_large[1]} allocations")
    data = random.Random(1234).randbytes(512 * 1024)
    out = upload(write, wait_for, data, 0x6000_0000)
    check("load-512k", out, r"loaded 524288 bytes at 0x0000000060000000, crc 0x[0-9a-f]{8} OK")
    first, last = struct.unpack_from("<Q", data, 0)[0], struct.unpack_from("<Q", data, len(data) - 8)[0]
    check("load-readback", cmd("mr 0x60000000") + cmd("mr 0x6007fff8"), f"0x0000000060000000: 0x{first:016x}", f"0x000000006007fff8: 0x{last:016x}")
    write(b"load 0x60100000 1024 0x12345678\r"); wait_for(b"ready", 10); write(bytes(1024)); wait_for(b".", 10)
    check("load-mismatch", wait_for(PROMPT, 10).decode(errors="replace"), r"crc 0x[0-9a-f]{8} MISMATCH \(expected 0x12345678\)")
    write(b"load 0x60100000 100\r"); wait_for(b"ready", 10); write(b"0123456789")
    check("load-timeout", wait_for(PROMPT, 15).decode(errors="replace"), r"load: timeout after 10 bytes")
    # The tree QEMU handed us, and the one `boot` would hand a payload. There
    # is no panel on virt, so no framebuffer node here — see the hardware test.
    check("fdt", cmd("fdt"), r"^  /chosen", r"^    stdout-path\s+/\S+")
    check("fdt-node", cmd("fdt /"), r"^    #address-cells\s+<0x0000000\d>", r"^    chosen \{")
    out = cmd("bootargs console=ttyAMA0 polarboot=1") + cmd("fdt prepare")
    check("fdt-prepare", out, r"^prepared at 0x\w+  size 0x\w+", r"^    bootargs\s+console=ttyAMA0 polarboot=1")
    # and back out again: the same bytes, by CRC on both sides
    def read_exactly(n, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with lock:
                if len(buf) >= n:
                    out = bytes(buf[:n]); del buf[:n]; return out
            time.sleep(0.002)
        with lock:
            return bytes(buf)
    try:
        back = download(write, read_exactly, wait_for, 0x6000_0000, len(data))
        if back == data:
            print("ok   save-round-trip")
        else:
            failures.append("save-round-trip: bytes differ")
            print("FAIL save-round-trip: bytes differ")
    except Exception as e:
        failures.append(f"save-round-trip: {e}")
        print(f"FAIL save-round-trip: {e}")
    check("save-usage", cmd("save"), r"usage: save <addr> <size>")
    check("unknown", cmd("frobnicate"), r"unknown command: frobnicate")
    check("usage", cmd("md"), r"usage: md <addr>")
    if EL == 1:
        # QEMU virt gives EL1 a PSCI conduit; -no-reboot makes the reset quit.
        write(b"reboot\r")
        deadline = time.time() + 20
        while time.time() < deadline and proc.poll() is None:
            time.sleep(0.1)
        with lock:
            tail = bytes(buf).decode(errors="replace").replace("\r", "")
        check("reboot", tail, r"rebooting via PSCI")
        if proc.poll() is None:
            failures.append("reboot: QEMU still running")
            print("FAIL reboot: QEMU still running")
        else:
            print("ok   reboot (QEMU exited)")
finally:
    proc.kill()

if failures:
    print(f"\n{len(failures)} FAILED"); sys.exit(1)
print("\nPASS (monitor)")
