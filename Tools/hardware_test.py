#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Run polar-boot on a real Apple Silicon Mac and exercise the monitor.

Two ways in:

  --mode hv          (default) run as a guest of the m1n1 hypervisor, via
                     proxyclient's tools/run_guest.py. We land at EL1 and our
                     UART accesses are trapped and forwarded to m1n1's
                     secondary USB CDC interface. m1n1 stays in charge.

  --usb              also run the USB-C host checks (t8142). They write the
                     PHY, the DWC3 and the PD controllers, so a later --boot
                     inherits that state; that is the point, but it is opt-in.

  --dp 2|4           also light a USB-C DP monitor on that M6 rear port
                     and check DPCD 0x205 bit 0.
  --usb-console      also start our own USB gadget (`usb gadget start 0`),
                     wait for its tty (/dev/cu.usbmodemPB*) and drive the
                     monitor over it: a command, then a 1 MB `load` timed
                     against the same load over the UART.

  --mode chainload   m1n1 hands the machine over (tools/chainload.py). We own
                     it at EL2 with VHE, talking to the real s5l UART, which
                     on these machines comes out of the debug cable.

Both finish with `reboot`, so the next run needs no hands.

  Tools/hardware_test.py --mode hv \
      --proxy /dev/cu.usbmodemXXXX1 --console /dev/cu.usbmodemXXXX3 build/polar-boot.bin
  Tools/hardware_test.py --mode chainload \
      --proxy /dev/cu.usbmodemXXXX1 --console /dev/cu.usbmodem21302 build/polar-boot.bin

Pass the same device as both when m1n1's USB gadget is not enumerated and its
proxy comes out of the debug cable: we then own the port and lend it to
proxyclient through a pty, so nothing of ours is eaten by the loader.
"""
import datetime, fcntl, glob, hashlib, json, os, pty, random, re, shutil, signal, struct, subprocess, sys, tempfile, termios, threading, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dtb as devicetree

PROMPT = b"polar-boot> "
FLAGS = ("--m1n1", "--proxy", "--console", "--timeout", "--mode", "--toolchain", "--baud", "--dp",
         "--boot", "--boot-dtb", "--boot-initrd", "--boot-seconds", "--boot-baud", "--reset",
         "--real-dtb", "--commands", "--python", "--json")
# Hand the tree over untouched, for telling "our edits" apart from "our
# handover" when a payload of someone else's will not start.
BOOT_ASIS = "--boot-asis" in sys.argv
# Leave the watchdog disarmed across the handover. The default keeps it armed so
# that a payload which wedges before its console comes up resets back into m1n1
# on its own — but nothing in U-Boot or FreeBSD pets it, so a chain that takes
# longer than the timeout gets shot in the back. With --reset available the
# insurance is not needed, and this is the only way to watch a long boot.
BOOT_NOWDT = "--boot-nowdt" in sys.argv
# --generic: skip the checks that only make sense on the J313 they were written
# against — the SIO DART mapping, m1n1's pcie_init, the SMC and DCP RTKit
# handshakes. On another machine those are not "fails", they are the wrong
# addresses, and the DART one can take the guest down before a --boot ever
# happens. The generic checks and any --commands / --boot still run.
GENERIC = "--generic" in sys.argv
# --usb: run the USB-C host checks. Off by default because they are the only
# checks that deliberately change hardware state a later --boot inherits.
USB = "--usb" in sys.argv
# --usb-console: our CDC-ACM gadget on usb-drd0, the port m1n1's own gadget
# used. Its serial is the machine's prefixed with PB, so the tty can never be
# mistaken for m1n1's proxy (`/dev/cu.usbmodem<serial>1`).
USB_CONSOLE = "--usb-console" in sys.argv
# --dp <2|4>: light a USB-C DP monitor on that M6 rear receptacle and check
# the sink's own verdict (DPCD 0x205 bit 0). M6 (t8152) only; takes the
# DCPEXT, which answers one takeover per boot, so it is never in a default run.
DP_PORT = sys.argv[sys.argv.index("--dp") + 1] if "--dp" in sys.argv else None
USB_CONSOLE_GLOB = "/dev/cu.usbmodemPB*"
# Hand the machine to a second copy of ourselves the way m1n1 stage 1 hands it
# to us — boot_args in x0, no device tree — instead of the way a Linux payload
# is started. The two cannot share a run: one handover per run, and the DTB path
# is the default because it is what a real payload uses.
SELF_CHAINLOAD = "--self-chainload" in sys.argv
# Hand the machine to a boot.bin instead of to a bare payload: Tools/mkboot.py
# appends --boot (a kernel) and --boot-dtb (a tree) to *our own image*, and the
# whole thing is chainloaded at +0x800. The second instance then finds the kernel
# and the tree inside itself and boots them, with nothing sent over the console
# after the handover. That is a dress rehearsal for the same file sitting on the
# ESP, which is the only way to test it without writing one.
BOOT_APPENDED = "--boot-appended" in sys.argv

def arg(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default

IMAGE = [a for i, a in enumerate(sys.argv[1:], 1)
         if not a.startswith("--") and sys.argv[i - 1] not in FLAGS][-1]
MODE = arg("--mode", "hv")
M1N1 = arg("--m1n1", os.path.expanduser("~/github/m1n1"))
PROXY = arg("--proxy", "/dev/cu.usbmodemXXXX1")
CONSOLE = arg("--console", "/dev/cu.usbmodemXXXX3")
BOOT_TIMEOUT = float(arg("--timeout", "300"))
# Only matters on the debug cable, where a real UART is on the far side: a
# USB gadget port ignores the line speed entirely. m1n1 runs its s5l UART at
# 1500000 and proxyclient negotiates up to the same, so pin ours there.
BAUD = int(arg("--baud", "1500000"))
# Hand the machine to something else once the checks pass: a payload and the
# device tree it wants (U-Boot and t8103-j313*.dtb, say). Nothing comes back,
# so `boot ... keepwdt` leaves the alarm armed and the machine resets into
# m1n1 on its own when the capture is over.
BOOT = arg("--boot")
BOOT_DTB = arg("--boot-dtb")
# The tree this machine is really handed, for checking the fixups that have
# nothing to do on the minimal tree built here: the coprocessor carveouts, the
# GPU's shared regions, the CPU pruning. On the desk that has the fixture set
# this is ~/polar-boot-assets/j313/input.dtb.
REAL_DTB = arg("--real-dtb")
# Arbitrary monitor commands, run after the checks and before any handover, for
# probing something new by hand on the real machine without inventing a check
# for it first: --commands "power isp on; mr 0x22b800000; power isp off"
COMMANDS = arg("--commands")
BOOT_INITRD = arg("--boot-initrd")
BOOT_SECONDS = float(arg("--boot-seconds", "60"))
# U-Boot reconfigures the UART to its environment's baudrate once it has
# relocated, so a capture that stays at the speed m1n1 left goes deaf right
# after "DRAM:". Switch the port over partway through the capture.
BOOT_BAUD = int(arg("--boot-baud", "0"))
# Optional external reset command if the machine does not reboot cleanly on
# its own (for example via a hardware debug probe or smart power switch):
#   --reset "/path/to/reset-target.sh"
RESET = arg("--reset")

# A structured record of the run, written from the `finally:` below so that a
# run which dies partway through still reports what it reached. Without this the
# driver exits 1 for everything and "the device was missing", "the guest never
# reached its prompt" and "check 41 failed" are indistinguishable — which is the
# difference between a test runner that can triage and one that cannot.
checks = []
failures = []
phase = "setup"
# Which machine the run was against. The SMBIOS check fills this in when it
# runs; failing that, m1n1's USB gadget advertises the target Mac's own serial
# and macOS names the port after it, so `/dev/cu.usbmodem<serial><n>` yields the
# same string without asking the machine anything.
machine = {}


def _serial_from_device(path):
    found = re.match(r"/dev/cu\.usbmodem([A-Za-z0-9]+?)\d?$", path or "")
    return found.group(1) if found else None

def record(name, result, detail=None):
    """One check's outcome. `seq` matters: three different checks are all
    called `reboot`, so the position is part of the identity."""
    checks.append({"seq": len(checks), "name": name, "result": result,
                   "detail": detail, "phase": phase})

REPORT = arg("--json")
STARTED = time.time()
if IMAGE and not os.path.exists(IMAGE):
    sys.exit(f"no image at {IMAGE}")
_reported = False

_terminated = None


def _terminate(signum, _frame):
    """Turn a signal into a normal unwind so the `finally:` still runs.

    Python's default SIGTERM handling ends the process without unwinding, which
    would throw away the record of everything the run had reached — exactly the
    case the record exists for, since a scheduler killing an overrunning job is
    the most common way a run dies.
    """
    global _terminated
    _terminated = signum
    raise SystemExit(f"terminated by signal {signum}")


for _sig in (signal.SIGTERM, signal.SIGINT):
    signal.signal(_sig, _terminate)


def write_report(outcome):
    """Write the run record, once, whatever happened.

    Called from the `finally:` and from the early exits, so a run that never
    reached the monitor still says so. `outcome` is what the driver knows about
    itself; deciding whether it was a flake or a regression is the scheduler's
    job, and it needs `phase` plus an empty `checks` to tell them apart.
    """
    global _reported
    if not REPORT or _reported:
        return
    _reported = True
    # IMAGE is the path string, not a list — it ends in [-1].
    image = IMAGE
    digest = size = None
    if image and os.path.exists(image):
        with open(image, "rb") as handle:
            data = handle.read()
        digest, size = hashlib.sha256(data).hexdigest(), len(data)
    report = {
        "schema": 1,
        "driver": "hardware_test.py",
        "mode": MODE,
        "outcome": outcome,
        "phase": phase,
        "started_at": datetime.datetime.fromtimestamp(
            STARTED, datetime.timezone.utc).isoformat(),
        "duration_s": round(time.time() - STARTED, 1),
        "argv": sys.argv[1:],
        "image": image,
        "image_sha256": digest,
        "image_bytes": size,
        "devices": {"proxy": PROXY, "console": CONSOLE, "baud": BAUD},
        "machine": {
            "serial": machine.get("serial") or _serial_from_device(PROXY),
            "serial_from": ("smbios" if machine.get("serial")
                            else ("device-name" if _serial_from_device(PROXY) else None)),
            "model": machine.get("model"),
        },
        "real_dtb": REAL_DTB,
        "checks": checks,
        "checks_total": len(checks),
        "checks_failed": sum(1 for c in checks if c["result"] == "fail"),
        "failures": failures,
    }
    try:
        with open(REPORT, "w") as handle:
            json.dump(report, handle, indent=1)
        print(f"--- run record written to {REPORT} ---")
    except OSError as error:
        print(f"could not write {REPORT}: {error}")


def reset_target(why):
    if not RESET:
        print(f"--- {why}; no --reset given, the machine stays as it is ---")
        return False
    print(f"--- {why}; resetting: {RESET} ---")
    r = subprocess.run(RESET, shell=True, capture_output=True, text=True)
    print((r.stdout or r.stderr).strip()[-300:])
    return r.returncode == 0
# chainload.py assembles a small stub, so it needs a cross-capable clang;
# the Swift toolchain we build with has one, plus ld.lld and llvm-objcopy.
def default_toolchain():
    root = os.path.expanduser("~/Library/Developer/Toolchains")
    for name in ("swift-6.2-RELEASE.xctoolchain", "swift-latest.xctoolchain"):
        p = os.path.join(root, name, "usr/bin/")
        if os.path.exists(p + "clang"):
            return p
    return ""
def toolchain_with_nm(path):
    """m1n1 assembles its chainload stub with clang, ld.lld, llvm-objcopy and
    llvm-nm. The Swift toolchains ship the first three; macOS's own `nm` is
    llvm-nm under another name. Rather than ask for a hand-built toolchain,
    link a directory that has all four."""
    if not path or os.path.exists(path + "llvm-nm"):
        return path
    nm = shutil.which("nm")
    if not nm:
        return path
    shim = os.path.expanduser("~/.cache/polar-boot/toolchain/")
    os.makedirs(shim, exist_ok=True)
    for tool in ("clang", "clang++", "ld.lld", "llvm-objcopy", "llvm-objdump", "llvm-ar"):
        source, link = path + tool, shim + tool
        if os.path.exists(source) and not os.path.lexists(link):
            os.symlink(source, link)
    if not os.path.lexists(shim + "llvm-nm"):
        os.symlink(nm, shim + "llvm-nm")
    print(f"toolchain: {path} has no llvm-nm; using {shim} instead")
    return shim

def proxy_python():
    """A python that can run m1n1's proxyclient, which needs `construct` and
    `pyserial`. Which interpreter has them is a property of the desk and not of
    this script: on one host only /usr/bin/python3 did, on the next only
    homebrew's. So ask, rather than hardcode — and say which one was picked, so a
    surprise is visible rather than silent."""
    wanted = arg("--python")
    for candidate in (wanted, "/opt/homebrew/bin/python3", "/usr/bin/python3",
                      shutil.which("python3")):
        if not candidate or not os.path.exists(candidate):
            continue
        probe = subprocess.run([candidate, "-c", "import construct, serial"],
                               capture_output=True)
        if probe.returncode == 0:
            if candidate != "/usr/bin/python3":
                print(f"proxyclient: using {candidate}")
            return candidate
    print("proxyclient: no python with construct + pyserial; trying /usr/bin/python3")
    return "/usr/bin/python3"

PYTHON = proxy_python()
TOOLCHAIN = toolchain_with_nm(arg("--toolchain", default_toolchain()))
assert MODE in ("hv", "chainload"), f"unknown mode {MODE}"

class Channel:
    """A byte stream we read from and (maybe) write to, keeping a transcript."""
    def __init__(self, name, read_fd, write_fn, tee=None):
        self.name, self.buf, self.full = name, bytearray(), bytearray()
        self.lock, self.write, self.tee = threading.Lock(), write_fn, tee
        threading.Thread(target=self._pump, args=(read_fd,), daemon=True).start()

    def _pump(self, fd):
        while True:
            try:
                b = os.read(fd, 4096)
            except OSError:
                break
            if not b:
                time.sleep(0.05)
                continue
            with self.lock:
                self.buf.extend(b)
                self.full.extend(b)
            if self.tee is not None:
                self.tee(b)

    def find(self, pat):
        with self.lock:
            return self.buf.find(pat)

    def take(self, upto):
        with self.lock:
            out = bytes(self.buf[:upto])
            del self.buf[:upto]
            return out

    def transcript(self):
        with self.lock:
            return bytes(self.full).decode(errors="replace").replace("\r", "")

IOSSIOSPEED = 0x80045402                 # macOS: any speed, not just the table

def set_baud(fd, baud):
    try:
        fcntl.ioctl(fd, IOSSIOSPEED, struct.pack("I", baud), 1)
    except OSError:
        pass                                 # a pty, or a port that has no wire

def make_raw(fd):
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0
    a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    a[6][termios.VMIN] = 0
    a[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, a)
    os.set_blocking(fd, True)
    return fd

def open_raw(path):
    return make_raw(os.open(path, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK))

# The machine may still belong to whatever the last run handed it to, in
# which case m1n1 is gone and so is the port we chainload through. With a
# reset command that is a recoverable state, not a reason to stop.
if MODE == "chainload" and not os.path.exists(PROXY) and RESET:
    reset_target(f"{PROXY} is not there, so m1n1 is not running")
    deadline = time.time() + 90
    while time.time() < deadline and not os.path.exists(PROXY):
        time.sleep(0.5)
    if os.path.exists(PROXY):
        print(f"--- m1n1 is back after {90 - (deadline - time.time()):.1f} s ---")
        time.sleep(2)
    else:
        print("--- m1n1 did not come back ---")
        sys.exit(1)

console_fd = open_raw(CONSOLE)
# The debug cable is a real UART on the far side and does care: at the wrong
# speed the console is silent in a way that looks exactly like a dead image.
# A USB gadget port ignores this.
set_baud(console_fd, BAUD)
def console_write(b):
    v = memoryview(b)
    while v:
        v = v[os.write(console_fd, v):]

# One cable. m1n1 speaks its proxy protocol on the same UART our image later
# uses as a console, so proxyclient cannot have the port to itself: we hold
# it, copy everything the target says into our transcript *and* into a pty we
# hand proxyclient, and pass its writes back out. Cutting the loader's half
# after the handover is what keeps its retries out of our command line.
SINGLE = os.path.realpath(PROXY) == os.path.realpath(CONSOLE)
bridge = {"to_target": True}
if SINGLE:
    master_fd, slave_fd = pty.openpty()
    make_raw(master_fd); make_raw(slave_fd)
    PROXY = os.ttyname(slave_fd)        # kept open here, so the pty survives
    # The wire speed is ours to pin, because the pty proxyclient sees has no
    # speed at all: every baudrate it sets there is a no-op that never
    # reaches the UART. Pin the real port and neutralise its attempts (they
    # raise ENOTTY on a pty and would otherwise kill the loader mid-chainload).
    print(f"one cable: {CONSOLE} at {BAUD} is both; lending it to proxyclient as {PROXY}")
    def to_target():
        while True:
            try:
                b = os.read(master_fd, 4096)
            except OSError:
                time.sleep(0.05); continue
            if b and bridge["to_target"]:
                console_write(b)
            elif not b:
                time.sleep(0.02)
    threading.Thread(target=to_target, daemon=True).start()
    console = Channel("console", console_fd, console_write, tee=lambda b: os.write(master_fd, b))
else:
    console = Channel("console", console_fd, console_write)
mon = None

if MODE == "chainload":
    # Once m1n1 vectors into us it is gone, so an image that wedges before
    # its console comes up would need the power button. Arm the watchdog
    # first: we only pet it after our own `wdt` command arms one, so a good
    # run takes it over and a bad one reboots back into m1n1.
    here = os.path.dirname(os.path.abspath(__file__))
    arm = subprocess.run([PYTHON, *([os.path.join(here, "pty_shim.py")] if SINGLE else []),
                          os.path.join(here, "arm_watchdog.py"), "170"],
                         cwd=os.path.join(M1N1, "proxyclient"),
                         env=dict(os.environ, M1N1DEVICE=PROXY),
                         capture_output=True, text=True)
    print(arm.stdout.strip() or arm.stderr.strip()[-300:])

tool = ["tools/run_guest.py", "-r", "-E", "0"] if MODE == "hv" else ["tools/chainload.py", "-r", "-E", "0"]
launch = [PYTHON, *tool, os.path.abspath(IMAGE)]
if SINGLE:
    launch = [PYTHON, os.path.abspath(os.path.join(os.path.dirname(__file__), "pty_shim.py")),
              *tool, os.path.abspath(IMAGE)]
loader = subprocess.Popen(
    launch,
    cwd=os.path.join(M1N1, "proxyclient"),
    env=dict(os.environ, M1N1DEVICE=PROXY, PYTHONUNBUFFERED="1",
             TOOLCHAIN=TOOLCHAIN, LLDDIR=TOOLCHAIN, ARCH="aarch64-none-elf", USE_CLANG="1"),
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
def loader_write(b):
    loader.stdin.write(b)
    loader.stdin.flush()
proxy = Channel("proxy", loader.stdout.fileno(), loader_write)

def dump():
    os.makedirs("build", exist_ok=True)
    for ch in (console, proxy):
        with open(f"build/hw-{MODE}-{ch.name}.log", "w") as f:
            f.write(ch.transcript())
    if mon is not None:
        print(f"--- {mon.name} transcript ---\n{mon.transcript()}")
    else:
        print(f"--- proxy tail ---\n{proxy.transcript()[-2500:]}")
        print(f"--- console tail ---\n{console.transcript()[-2500:]}")

phase = "handover"
handoff = b"Jumping to entrypoint" if MODE == "hv" else b"Entry point"
deadline = time.time() + BOOT_TIMEOUT
announced = False
banner = ""
while time.time() < deadline:
    if not announced and handoff in proxy.buf:
        announced = True
        print(f"{MODE}: handed over to the guest")
    for ch in ((console,) if SINGLE else (console, proxy)):
        i = ch.find(PROMPT)
        if i >= 0:
            mon = ch
            banner = ch.take(i + len(PROMPT)).decode(errors="replace").replace("\r", "")
            break
    if mon is not None:
        break
    if MODE == "hv" and loader.poll() is not None:
        break
    time.sleep(0.1)

if mon is None:
    print("no monitor prompt on either channel")
    # We may be blind rather than dead: ask for a reset anyway so the machine
    # is usable again without someone holding the power button.
    for ch in (console, proxy):
        try:
            ch.write(b"reboot\r")
        except OSError:
            pass
    time.sleep(3)
    dump()
    loader.kill()
    reset_target("the guest never reached its prompt")
    # Zero checks reached. This is the shape of the known-transient chainload
    # flake, and it is the one case a CI runner may safely retry.
    write_report("no-prompt")
    sys.exit(1)
print(f"monitor is on the {mon.name} channel\n{banner}")
phase = "checks"

def wait_for(pat: bytes, timeout: float) -> bytes:
    end = time.time() + timeout
    while time.time() < end:
        i = mon.find(pat)
        if i >= 0:
            return mon.take(i + len(pat))
        time.sleep(0.01)
    raise TimeoutError(f"timeout waiting for {pat!r}; pending: {mon.transcript()[-1500:]!r}")

def cmd(line: str, timeout=60.0) -> str:
    mon.write(line.encode() + b"\r")
    return wait_for(PROMPT, timeout).decode(errors="replace").replace("\r", "")

if SINGLE:
    # The loader is now talking to a machine that is no longer m1n1, and its
    # retries would land as junk on our command line. Cut it loose, drop
    # whatever it managed to send, and re-sync on a fresh prompt.
    bridge["to_target"] = False
    loader.kill()
    time.sleep(0.5)
    mon.take(1 << 30)
    cmd("")

def check(name, out, *patterns):
    for p in patterns:
        if not re.search(p, out, re.M):
            failures.append(f"{name}: missing /{p}/")
            record(name, "fail", f"missing /{p}/")
            print(f"FAIL {name}: missing /{p}/\n{out}")
            return
    record(name, "ok")
    print(f"ok   {name}")

try:
    el = "EL1" if MODE == "hv" else "EL2"
    check("banner", banner,
          r"^Hello Swift", rf"^CurrentEL = {el}",
          r"^platform  = from iBoot boot_args \+ ADT",
          r"^uart      = 0x0000000235200000  apple s5l",
          r"^wdt       = 0x\w+  \(reboot available\)",
          r"^heap      = ready", r"^BRK resumed OK", r"^MMU enabled")
    if MODE == "chainload":
        # Insurance for the rest of the run: if the console wedges, the
        # machine reboots itself instead of waiting for the power button.
        check("wdt", cmd("wdt 120"), r"^wdt armed, 120 s")
    check("cpu", cmd("cpu"), r"MIDR_EL1  = 0x\w+", r"CNTFRQ    = 24000000 Hz", r"PARange   = \d+ bits")
    check("regs", cmd("regs"), rf"^{el}:", rf"SCTLR_{el} = 0x\w+", rf"TTBR0_{el} = 0x\w+")
    check("mem", cmd("mem"), r"ram       0x\w+", r"free / \d+ pages")
    if MODE == "chainload":
        check("mmu", cmd("mmu"), r"MMU: enabled", r"TCR_EL2", r"\(VHE\)")
        check("el1-vhe", cmd("el1"), r"not supported under VHE")
    else:
        check("mmu", cmd("mmu"), r"MMU: enabled", r"TCR_EL1")
        check("el1-refused", cmd("el1"), r"needs EL2")
    check("v2p-uart", cmd("v2p 0x235200000"), r"0x0000000235200000 -> 0x0000000235200000  L2 device RW XN")
    scratch = int(re.search(r"allocator (0x\w+)", cmd("mem")).group(1), 16) + 0x10_0000
    check("mw", cmd(f"mw {scratch:#x} 0x1122334455667788"), r"<- 0x1122334455667788")
    check("mr", cmd(f"mr {scratch:#x}"), r": 0x1122334455667788")
    # Width matters on device memory, where a 64-bit read reaches two registers.
    check("mr-word", cmd(f"mr.w {scratch:#x}"), r": 0x55667788")
    check("mr-byte", cmd(f"mr.b {scratch:#x}"), r": 0x88")
    check("md", cmd(f"md {scratch:#x} 16"), r"88 77 66 55 44 33 22 11")
    check("brk", cmd("brk"), r"EC=0x3c.*BRK", r"^back from brk")
    # Device interrupts go through the AIC; the timer is hardwired to FIQ.
    check("irq", cmd("irq"), r"controller = Apple AIC v1", r"AIC v1 at 0x\w+, \d+ interrupts",
          r"timer      = off", r"CNTFRQ     = 24000000 Hz")
    check("timer-start", cmd("timer 100"), r"^timer at 100 Hz")
    time.sleep(1.0)
    out = cmd("irq")
    ticks = int(re.search(r"ticks      = (\d+)", out).group(1))
    fiqs = int(re.search(r"irq / fiq  = \d+ / (\d+)", out).group(1))
    # The dump prints the two counters a moment apart, so one more FIQ can
    # land in between; what matters is that every tick arrived as a FIQ.
    if not 50 <= ticks <= 200 or not 0 <= fiqs - ticks <= 2:
        failures.append(f"timer: {ticks} ticks / {fiqs} fiqs in ~1 s")
        record("timer", "fail", f"{ticks} ticks / {fiqs} fiqs in ~1 s")
        print(f"FAIL timer: {ticks} ticks / {fiqs} fiqs in ~1 s\n{out}")
    else:
        record("timer", "ok", f"{ticks} ticks, all as FIQ, in ~1 s")
        print(f"ok   timer ({ticks} ticks, all as FIQ, in ~1 s)")
    check("timer-off", cmd("timer off"), r"^timer off")

    if MODE == "chainload":
        # Software-triggered interrupt: proves the path from the AIC to our
        # handler without depending on any device being configured right.
        check("aic-delivery", cmd("irq test"), r"^irq test: 1 interrupt delivered")
        # Enabling the console receive interrupt must never cost us the
        # console: polling stays as the fallback.
        check("uart-irq-on", cmd("irq uart on"), r"^console receive interrupts on")
        check("uart-irq-console", cmd("version"), r"polar-boot 0\.1")
        out = cmd("irq")
        m = re.search(r"uart irq   = (\d+) interrupts, (\d+) bytes", out)
        print(f"     console receive interrupt: {m.group(1)} interrupts, {m.group(2)} bytes via the handler")
        check("uart-irq-off", cmd("irq uart off"), r"^console receive interrupts off")
        check("uart-irq-after", cmd("version"), r"polar-boot 0\.1")
        # The s5l divisor is real here (unlike QEMU's PL011). Set it to the rate
        # the port is already at, so the command exercises the whole path without
        # a rate change that would need the host port switched mid-test; then
        # confirm the console still answers, i.e. the divisor write was benign.
        check("baud", cmd(f"baud {BAUD}"), rf"baud -> {BAUD}")
        check("baud-console", cmd("version"), r"polar-boot 0\.1")

    if MODE == "chainload" and not GENERIC:
        # DARTs: enumeration reads only the device tree (a powered-down
        # block hangs the fabric), then program a real mapping in the SIO
        # DART, which nothing else is using after the handover.
        check("power", cmd("power dart-sio"),
              r"SIO-CPU-DART\s+virtual", r"SIO_CPU\s+ps 0x023b7001d0", r"-> powered")
        # The SART: the IOMMU ANS sits behind, which unlike a DART does not
        # translate — it is sixteen physical ranges the device may reach.
        # Read-only, and the NVMe work's first falsifiable step.
        #
        # These values are this machine's, read independently through m1n1's own
        # proxy before any of this was written. Entry 4 being free while 5 is in
        # use is deliberate: free slots are not contiguous, so "the first free
        # one" has to be a scan.
        check("sart", cmd("sart"),
              r"^  sart at 0x000000027bc50000  version 2",
              r"^    \[0\] flags 0xff  size 0x0+1000  paddr 0x0+23d2b8000",
              r"^    \[3\] flags 0xff  size 0x0+34000  paddr 0x0+9ffe20000",
              r"^    \[4\] free",
              r"^    \[5\] flags 0xea  size 0x0+1a0000  paddr 0x0+800034000",
              r"^  5 of 16 in use")
        # `sart-ans` names no clock-gates, which the power command should say
        # plainly rather than guess at.
        check("sart-power", cmd("power sart-ans"),
              r"no clock-gates in the device tree")
        check("dart-list", cmd("dart"),
              r"dart-sio\s+0x0235004000\s+t8020\s+on", r"dart-usb0\s+0x0382f00000\s+t8020\s+on")
        # In a window other than arm-io's first: proof we map them all.
        check("dart-usb0-regs", cmd("dart dart-usb0"), r"stream 0: TCR 0x000800")
        iova = 0x4_0000
        out = cmd(f"dart dart-sio map 0 {iova:#x} {scratch:#x} 2")
        # The leaf carries the address in bits 39:14 plus m1n1's flags:
        # sub-page range 0..0xfff, sub-page protection off, valid.
        check("dart-map", out, r"^mapped", rf"L2\[\d+\] = 0x000fff{scratch | 3:010x}")
        check("dart-translate", cmd(f"dart dart-sio {iova:#x}"),
              rf"translates to 0x{scratch:016x}")
        check("dart-translate-2", cmd(f"dart dart-sio {iova + 0x4000:#x}"),
              rf"translates to 0x{scratch + 0x4000:016x}")
        check("dart-unmap", cmd(f"dart dart-sio unmap 0 {iova:#x} 2"), r"^unmapped", r"L2\[\d+\] = 0x0000000000000000  invalid")

    if MODE == "chainload" and not GENERIC:
        # The PCIe root complex, m1n1's `pcie_init`. Nothing before us brings
        # it up in this chain (m1n1 only does so in kboot_boot, not when it
        # chainloads), and a kernel does not either: FreeBSD's `pciconf -lv`
        # was empty and Wi-Fi never attached until `boot` did this. The
        # status command reads registers only once the power manager says the
        # block is on, so the first call is safe whatever state iBoot left.
        check("pcie-status", cmd("pcie"),
              r"^  apcie   apcie,t8103  ecam 0x0690000000  rc 0x0680000000  3 ports")
        check("pcie-init", cmd("pcie init", timeout=30),
              r"^pcie: Initializing t8103 PCIe controller",
              r"^pcie: ADT uses 5 reg entries per port",
              r"^pcie: Initializing port 0",
              r"^pcie: Port 0 max speed = 2",
              r"^pcie: Initialized controller 0")
        # Link trained on port 0 (the BCM4378 Wi-Fi/Bluetooth module), and the
        # root port's own identity through ECAM — 106b:100c, what FreeBSD's
        # apple_pcie reads there under m1n1.
        check("pcie-link", cmd("pcie"),
              r"^  power   on", r"^  init    done by us",
              r"^  port 0  running  link up\s+root port 0x106b:100c")
        check("pcie-again", cmd("pcie init"), r"^pcie: already initialized")

    if MODE == "chainload" and not GENERIC:
        # RTKit over the SMC mailbox: the handshake, then a key read. m1n1
        # reports the same endpoint set and the same key table.
        out = cmd("rtkit smc", timeout=90)
        check("rtkit-smc", out,
              r"mailbox at 0x023e408000\s+cpu running",
              r"smc: version 12", r"^rtkit: booted",
              r"endpoints\s+0x00 0x01 0x02 0x03 0x04 0x20",
              r"buffer\s+ep 0x01 at 0x0\w+", r"smc shared memory at 0x0\w+")
        check("smc-keys", cmd("smc keys"), r"\[0\] #KEY", r"\[1\] AC-B")
        check("smc-ntap", cmd("smc NTAP"), r"NTAP = 0x00000000  size 1  result 0x00")
        check("smc-count", cmd("smc #KEY"), r"#KEY = 0x\w+  size 4  result 0x00")

        # DCP is the one running coprocessor behind a DART, so it exercises
        # the other buffer path: we allocate, map through its IOMMU, and
        # hand back a device address the firmware then accepts.
        out = cmd("rtkit dcp 3000", timeout=90)
        check("rtkit-dcp", out,
              r"iommu at 0x023130c000, stream 0",
              r"rtkit: version 12",
              r"rtkit: buffer for ep 0x04 at iova 0x0f1\w+ -> 0x0\w+",
              r"^rtkit: booted",
              r"endpoints .*0x20 0x21", r"buffer\s+ep 0x01 at 0x0\w+")

    if MODE == "chainload" and not GENERIC:
        # The display coprocessor's system endpoint: ring buffers in memory
        # it reaches through its IOMMU, then the services it announces.
        out = cmd("afk 0x20 6", timeout=60)
        check("afk-rings", out,
              r"afk\[0x20\]: block 0x00\w+ at 0x0f1\w+ -> 0x0\w+",
              r"afk\[0x20\]: tx ring 0x0\w+ size 0x00\w+",
              r"afk\[0x20\]: rx ring 0x0\w+ size 0x00\w+",
              r"afk\[0x20\]: rings up",
              r"endpoint 0x20  running")
        check("afk-services", out, r"\bsystem\b", r"powerlog-service", r"read [1-9]\d* messages")

    if MODE == "chainload" and DP_PORT:
        # USB-C DP alt mode: PD -> power -> PHY -> DCPEXT ->
        # training -> swap. "Lit" is the sink's word, not training passing.
        out = cmd("dcp dp %s" % DP_PORT, timeout=120)
        check("dp-pd", out, r"DATA_STATUS 0x\w+ DP HPD")
        check("dp-phy", out, r"PHY in DP mode: PDC0 0x0000001b")
        check("dp-train", out, r"initDPTX rate 0x\w+", r"dpxbar up")
        check("dp-lit", out, r"dp: swap complete", r"0x205 bit0=1, lit")

    if MODE == "chainload" and USB:
        # The USB-C host path. Not in the default run: `usb host` writes the
        # PHY, the DWC3 and the PD controllers, which is a change of machine
        # state a later `--boot` inherits. Pass --usb when that is what you
        # came for. Addresses are t8142's; the J313 has its own.
        ports = cmd("usb")
        check("usb-ports", ports,
              r"^usb-drd0 \(connector 1\)\s+dwc3=0x0402280000 usb2phy=0x0402a90000",
              r"^usb-drd1 \(connector 2\)\s+dwc3=0x040a280000 usb2phy=0x040aa90000")
        # Which root-hub port is USB2 is a question the xHCI answers; PORTSC
        # reads the same on both kinds and two days went into assuming
        # otherwise.
        check("usb-protocols", cmd("usb probe 0"),
              r"^  protocol USB 2\.0  ports 1",
              r"^  protocol USB 3\.\d  ports 2")
        out = cmd("usb host 0 5", timeout=90)
        # The defects this replaced, as assertions: the PHY's APB side must
        # come out of reset, its clocks must be ungated (MISCTUNE bits 30/29
        # SET means gated *off*, which is how iBoot leaves them), and the
        # DWC3 must end up a host with its core reset completing.
        check("usb-host-phy", out,
              r"^  phy      ctl=0x000000\w*4\b|^  phy      ctl=0x0000000[4-7]",
              r"^  phy      .*misctune=0x008c0813")
        check("usb-host-clock", out, r"^  dwc3     CSFTRST cleared")
        check("usb-host-ready", out, r"^  xhci     HCRST cleared, CNR clear")
        check("usb-host-state", cmd("usb probe 0"),
              r"^           apb_resetn=released  clocks=running",
              r"^  dwc3     .*\(host\)")
        # The PD controllers answer over SPMI and take the factory recipe.
        check("usb-pd", cmd("usb pd"), r"^  ace usid 0x0c port 1", r"^  ace usid 0x0a port 2")

    check("heap-test", cmd("heap test", timeout=180), r"^heap test OK")

    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from serial_upload import upload
    data = random.Random(7).randbytes(16 * 1024)
    addr = scratch + 0x10_0000
    check("load-16k", upload(mon.write, wait_for, data, addr),
          rf"loaded 16384 bytes at 0x{addr:016x}, crc 0x[0-9a-f]{{8}} OK")

    if MODE == "chainload" and USB_CONSOLE:
        # Our own gadget. It comes up on the port m1n1's proxy used, which is
        # free now that m1n1 is gone, so the host sees a new device appear.
        before = set(glob.glob(USB_CONSOLE_GLOB))
        out = cmd("usb gadget start 0", timeout=60)
        check("gadget-start", out, r"^usb gadget: running")
        tty, end = None, time.time() + 20
        while time.time() < end and tty is None:
            fresh = sorted(set(glob.glob(USB_CONSOLE_GLOB)) - before)
            tty = fresh[0] if fresh else None
            time.sleep(0.25)
        if tty is None:
            failures.append("gadget-enumerate: no /dev/cu.usbmodemPB* appeared")
            record("gadget-enumerate", "fail", "no tty in 20 s")
            print("FAIL gadget-enumerate: no tty in 20 s")
            print(cmd("usb gadget"))
        else:
            record("gadget-enumerate", "ok", tty)
            print(f"ok   gadget-enumerate ({tty})")
            time.sleep(0.5)
            usb_fd = open_raw(tty)
            def usb_write(b):
                v = memoryview(b)
                while v:
                    v = v[os.write(usb_fd, v):]
            usb = Channel("usb", usb_fd, usb_write)
            def usb_wait(pat, timeout):
                end = time.time() + timeout
                while time.time() < end:
                    i = usb.find(pat)
                    if i >= 0:
                        return usb.take(i + len(pat))
                    time.sleep(0.01)
                raise TimeoutError(f"usb: timeout waiting for {pat!r}; pending: {usb.transcript()[-800:]!r}")
            def usb_cmd(line, timeout=30.0):
                usb_write(line.encode() + b"\r")
                return usb_wait(PROMPT, timeout).decode(errors="replace").replace("\r", "")
            usb_write(b"\r")
            usb_wait(PROMPT, 10)
            check("gadget-console", usb_cmd("version"), r"polar-boot 0\.1")
            # Everything the monitor prints goes to every cable, so the UART
            # holds a copy of the USB session, stale prompts included.
            time.sleep(0.2); mon.take(1 << 30)
            check("gadget-state", cmd("usb gadget"), r"configured  port open \(DTR\)  speed high")
            big = random.Random(11).randbytes(1024 * 1024)
            t0 = time.time()
            check("gadget-load-1m", upload(usb_write, usb_wait, big, addr),
                  rf"loaded 1048576 bytes at 0x{addr:016x}, crc 0x[0-9a-f]{{8}} OK")
            usb_s = time.time() - t0
            time.sleep(0.2); mon.take(1 << 30)
            small = big[:256 * 1024]
            t0 = time.time()
            upload(mon.write, wait_for, small, addr)
            uart_s = (time.time() - t0) * 4
            print(f"     1 MB load: {usb_s:.2f} s over USB, ~{uart_s:.1f} s over the console")
            record("gadget-speed", "ok", f"usb {usb_s:.2f} s/MB, console ~{uart_s:.1f} s/MB")
            os.close(usb_fd)
            time.sleep(0.2); mon.take(1 << 30)
            check("gadget-stop", cmd("usb gadget stop"), r"^usb gadget: stopped")

    if MODE == "chainload":
        # The framebuffer iBoot left running. Nothing here touches the display
        # controller, so the panel keeps scanning out whatever we write.
        out = cmd("fb")
        check("fb-geometry", out,
              r"base    0x\w+", r"size    \d+ x \d+, stride \d+ bytes",
              r"depth   0x\w+  30 bpp, x2r10g10b10")
        fb_base = int(re.search(r"base    (0x\w+)", out).group(1), 16)
        fb_stride = int(re.search(r"stride (\d+) bytes", out).group(1))
        check("fb-test-bars", cmd("fb test"), r"^drew the test bars")
        # An opaque 8x8 patch of a colour no test bar uses, blitted at a known
        # spot, then read straight back out of the scanout buffer.
        red, green, blue = 0x12, 0x34, 0x56
        px, py = 100, 100
        packed = (red << 22) | (green << 12) | (blue << 2)
        patch = bytes([red, green, blue, 0xff]) * 64
        patch_addr = scratch + 0x20_0000
        check("fb-upload", upload(mon.write, wait_for, patch, patch_addr),
              rf"loaded {len(patch)} bytes at 0x{patch_addr:016x}, crc 0x[0-9a-f]{{8}} OK")
        check("fb-blit", cmd(f"fb image {patch_addr:#x} 8 8 {px} {py}"),
              rf"^drew 8x8 at {px},{py}")
        # One 64-bit read covers two pixels, and both are ours.
        word_addr = fb_base + py * fb_stride + px * 4
        check("fb-readback", cmd(f"mr {word_addr:#x}"),
              rf": 0x{packed:08x}{packed:08x}")

        # What a payload would be handed. There is no Image on this machine
        # yet, so upload a bare tree and run the edits `boot` would make: the
        # panel has to come out of it with the geometry `fb` just reported.
        fb_width = int(re.search(r"size    (\d+) x", out).group(1))
        fb_height = int(re.search(r"x (\d+), stride", out).group(1))
        fb_size = fb_stride * fb_height
        dtb = devicetree.minimal()
        dtb_addr = scratch + 0x30_0000
        check("fdt-upload", upload(mon.write, wait_for, dtb, dtb_addr),
              rf"loaded {len(dtb)} bytes at 0x{dtb_addr:016x}, crc 0x[0-9a-f]{{8}} OK")
        cmd("bootargs console=ttySAC0 polarboot=1")
        check("fdt-handover", cmd(f"fdt {dtb_addr:#x} prepare"),
              r"^prepared at 0x\w+  size 0x\w+",
              r"^    bootargs\s+console=ttySAC0 polarboot=1",
              rf"^    framebuffer@{fb_base:x} \{{",
              r"^      compatible\s+simple-framebuffer",
              rf"^      reg\s+<0x{fb_base >> 32:08x} 0x{fb_base & 0xffffffff:08x} "
              rf"0x{fb_size >> 32:08x} 0x{fb_size & 0xffffffff:08x}>",
              rf"^      width\s+<0x{fb_width:08x}>",
              rf"^      height\s+<0x{fb_height:08x}>",
              rf"^      stride\s+<0x{fb_stride:08x}>",
              r"^      format\s+x2r10g10b10")
        cmd("bootargs clear")

        # What only Apple's tree knows, copied across: the firmware strings,
        # and the little tree U-Boot's sysinfo driver turns into SMBIOS
        # tables. The values are this machine's, so the check is on the shape
        # and on the two the ADT spells out the same way on every Mac.
        check("fdt-firmware", cmd(f"fdt {dtb_addr:#x} prepare /chosen"),
              r"^    asahi,iboot1-version\s*[im]Boot-[\d.]+",
              r"^    asahi,iboot2-version\s*[im]Boot-[\d.]+",
              r"^    asahi,os-fw-version\s*\S+",
              r"^    asahi,m1n1-stage2-version\s*polar-boot",
              r"^    rng-seed\s+<0x\w{8} ")
        identity = cmd(f"fdt {dtb_addr:#x} prepare /smbios/smbios/system")
        check("fdt-identity", identity,
              r"^    manufacturer\s+Apple Inc\.",
              r"^    product\s+\S+",
              r"^    serial\s+\S+")
        # Which machine this was. The run already asks for it, so recording it
        # costs nothing — and a result nobody can attribute to a machine cannot
        # answer "what did this one do in August".
        found = re.search(r"^    serial\s+(\S+)", identity, re.M)
        if found:
            machine["serial"] = found.group(1)
        found = re.search(r"^    product\s+(\S+)", identity, re.M)
        if found:
            machine["model"] = found.group(1)

        # The two reservations only the machine can fill in: the tree buffer
        # itself (whole, capacity and all — a payload may edit it in place)
        # and our own image, which is still running while the payload starts.
        # Both addresses come from the machine, so this is the one check that
        # the host cannot make for us.
        prepared = cmd(f"fdt {dtb_addr:#x} prepare")
        buffer_at = re.search(r"^prepared at 0x(\w+)", prepared, re.M)
        image_at = re.search(r"^image     = 0x(\w+) \.\. 0x(\w+)", banner, re.M)
        wanted = []
        if buffer_at:
            wanted.append(rf"^  /memreserve/ 0x{int(buffer_at.group(1), 16):016x}  0x\w+")
        if image_at:
            start, end = (int(g, 16) for g in image_at.groups())
            wanted.append(rf"^  /memreserve/ 0x{start:016x}  0x{end - start:08x}")
        check("fdt-reservations", prepared, *wanted)
        # And exactly those two. The panel is above the top of usable RAM here,
        # so it needs no reservation and m1n1 does not make one either; a
        # reservation outside the memory we describe is something a payload has
        # to cope with for no benefit.
        reserved = re.findall(r"^  /memreserve/ ", prepared, re.M)
        if len(reserved) == 2:
            record("fdt-reservations", "ok", "two, the tree and us")
            print("ok   fdt-reservations (two, the tree and us)")
        else:
            failures.append(f"fdt-reservations: {len(reserved)} reservations, expected 2")
            record("fdt-reservations", "fail", f"{len(reserved)} reservations, expected 2")
            print(f"FAIL fdt-reservations: {len(reserved)} reservations, expected 2\n{prepared}")

        # The fixups with nothing to do on a tree this small: they need Apple's
        # real one, with a /reserved-memory to fill in and coprocessors to
        # point at it. Same code the host conformance test runs, but here it is
        # reading this machine's own ADT.
        if REAL_DTB:
            real = open(REAL_DTB, "rb").read()
            real_addr = scratch + 0x40_0000
            check("real-dtb-upload", upload(mon.write, wait_for, real, real_addr),
                  rf"loaded {len(real)} bytes at 0x{real_addr:016x}, crc 0x[0-9a-f]{{8}} OK")
            check("real-dtb-sep", cmd(f"fdt {real_addr:#x} prepare sep"),
                  r"^prepared at 0x\w+  size 0x\w+",
                  r"^    memory-region-names\s+sepfw",
                  r"^    memory-region\s+<0x\w{8}>",
                  # The manifests come from iBoot's own region, above the top of
                  # usable RAM, which we have to map to read at all. The dump
                  # prints a byte list as cells; all we need here is that they
                  # are there and start with an ASN.1 SEQUENCE (0x30 0x82).
                  r"^    local-policy-manifest\s*<0x3082\w{4}",
                  r"^    iboot-manifest\s*<0x3082\w{4}")
            # The ISP's heap: carved off the top of RAM by us, at the address
            # m1n1's own allocator reaches, with the IOVA where the firmware's
            # segments end.
            check("real-dtb-isp-heap", cmd(f"fdt {real_addr:#x} prepare /reserved-memory/isp-heap"),
                  r"^    reg\s+<0x00000009 0x\w{8} 0x00000000 0x001ac000>",
                  r"^    no-map",
                  r"^    iommu-addresses\s+<0x\w{8} 0x00000000 0x00e54000 0x00000000 0x001ac000>")
            # The GPU's init data: the three sizes, which come out of a layout
            # table generated from m1n1's own model of it. Nothing else in the
            # tree depends on them, so if the gate set were wrong these three
            # numbers would be the only sign — which makes them worth asserting
            # here as well as on the host, because here they are read back out
            # of a tree the machine actually built.
            check("real-dtb-gpu-sizes", cmd(f"fdt {real_addr:#x} prepare gpu"),
                  r"^    debug,hw-cal-a-size\s*<0x0000421c>",
                  r"^    debug,hw-cal-b-size\s*<0x00001884>",
                  r"^    debug,globals-size\s*<0x00012394>")
            # The three init-data regions: carved off the top of RAM in m1n1's
            # order, so at m1n1's addresses, and enabled only because the fill
            # reached them. `status okay` here means the bytes are in memory on
            # this machine, not just in a host test.
            check("real-dtb-gpu-initdata",
                  cmd(f"fdt {real_addr:#x} prepare /reserved-memory/globals"),
                  r"^    status\s+okay",
                  r"^    reg\s+<0x00000009 0x\w{8} 0x00000000 0x00014000>")
            check("real-dtb-gpu-hw-cal-a",
                  cmd(f"fdt {real_addr:#x} prepare /reserved-memory/hw-cal-a"),
                  r"^    status\s+okay",
                  r"^    reg\s+<0x00000009 0x\w{8} 0x00000000 0x00008000>")
            check("real-dtb-uat", cmd(f"fdt {real_addr:#x} prepare /reserved-memory/uat-ttbs"),
                  r"^    status\s+okay",
                  r"^    reg\s+<0x00000009 0x\w{8} 0x00000000 0x00004000>")
            # /memory ends up with the usable span plus everything reserved
            # that falls outside it — the three GPU regions, here. The dump
            # stops after eight cells, so two regions is all we can see, and
            # two is the whole point: the carried tree has one.
            check("real-dtb-memory", cmd(f"fdt {real_addr:#x} prepare /memory"),
                  r"^    reg\s+<(0x\w{8} ){8}")
            # This machine's own identity and calibration, which only Apple's
            # tree has: a MAC that is not all zeroes, and a blob.
            check("real-dtb-wifi", cmd(f"fdt {real_addr:#x} prepare wifi0"),
                  # six bytes, so the dump shows the first cell and pads the
                  # rest: all we need is that it is not the zeroes the carried
                  # tree has.
                  r"^    local-mac-address\s+<0x(?!00000000)\w{8}",
                  r"^    apple,antenna-sku\s+\S+",
                  r"^    brcm,cal-blob\s+<0x\w{8}")
            check("real-dtb-firmware", cmd(f"fdt {real_addr:#x} prepare isp"),
                  # the name is exactly as wide as the dump's column, so
                  # there is no space between it and the value
                  r"^    apple,firmware-version\s*<0x0000000\w 0x\w{8}",
                  r"^    apple,firmware-compat\s*<0x0000000\w 0x\w{8}",
                  r"^    memory-region\s+<0x\w{8} 0x\w{8} 0x\w{8}>")
            # The USB-C PHY. The tunables are a pure transform of the ADT and
            # the host checks them; the calibration is not — it comes out of
            # the fuse block, so these are the values m1n1 read on this very
            # machine, from the fixture set's own golden tree.
            check("real-dtb-atcphy", cmd(f"fdt {real_addr:#x} prepare atcphy0"),
                  r"^    apple,tunable-common-a\s*<0x00002a38 0x0000007f 0x00000025 "
                  r"0x00002a38 0x00fe0000 0x00580000 0x00002aa4 0x00060000 \.\.\.>",
                  r"^    apple,tunable-axi2af\s*<0x\w{8} 0x\w{8} 0x\w{8}",
                  # ATC_FABRIC sits at 0x45000 in the PHY, the lanes at
                  # 0xc000 and 0x13000: the displacement is the point.
                  r"^    apple,tunable-common-b\s*<0x00045\w{3}",
                  r"^    apple,tunable-common\s*<0x00045\w{3}",
                  r"^    apple,tunable-lane0-usb\s*<0x0000c\w{3}",
                  r"^    apple,tunable-lane1-cio\s*<0x00013\w{3}")

            # The display carveouts, and the only part of the tree whose answer
            # lives in a live IOMMU rather than in Apple's tree. Rather than
            # trust a recorded value, close the loop on the machine: take the
            # IOVA we wrote for the display controller and ask the DART to
            # translate it back. It has to come out at the region's own address.
            resv = cmd(f"fdt {real_addr:#x} prepare /reserved-memory")
            region = re.search(r"^    (region94@\w+) \{\n((?:      .*\n)+)", resv, re.M)
            wanted = [r"^    region94@\w+ \{", r"^      iommu-addresses\s+<0x"]
            iova = physical = None
            if region:
                body = region.group(2)
                mapping = re.search(r"^      iommu-addresses\s+<((?:0x\w+ ?)+)", body, re.M)
                reg = re.search(r"^      reg\s+<((?:0x\w+ ?)+)", body, re.M)
                if mapping and reg:
                    cells = [int(c, 16) for c in mapping.group(1).split()]
                    if len(cells) >= 5:
                        iova = (cells[1] << 32) | cells[2]
                    addr = [int(c, 16) for c in reg.group(1).split()]
                    physical = (addr[0] << 32) | addr[1]
                    # two devices see this one: the controller and the display
                    wanted.append(rf"^      iommu-addresses\s+<0x\w{{8}} 0x{cells[1]:08x} "
                                  rf"0x{cells[2]:08x} 0x{cells[3]:08x} 0x{cells[4]:08x} 0x\w{{8}} ")
            check("real-dtb-display", resv, *wanted)
            # The GPU's operating points: this part's own voltages, and the
            # power the governor should expect. Integer arithmetic out of the
            # ADT, so the host checks the values; here we only need to see that
            # the table was rewritten at all and that it is plausible.
            # Apple's own tree, exposed as an MTD device for a payload to read
            # back. The node is named after the address, and the address comes
            # out of boot_args, so this checks the two agree.
            adt_at = re.search(r"^  adt\s+0x(\w+)  size", cmd("adt"), re.M)
            if adt_at:
                at = int(adt_at.group(1), 16)
                # Our own console log, in the ring carved for it at boot, described
            # to the payload the same way. `md` on it should show text, because
            # everything above this line went through it.
            log_at = re.search(r"^log\s+= 0x(\w+) \+ 0x(\w+)", banner, re.M)
            if log_at:
                ring = int(log_at.group(1), 16)
                check("real-dtb-log", cmd(f"fdt {real_addr:#x} prepare /reserved-memory/flash@{ring:x}"),
                      r"^    compatible\s+phram",
                      r"^    label\s+polar-boot.log",
                      rf"^    reg\s+<0x{ring >> 32:08x} 0x{ring & 0xffffffff:08x} 0x00000000 0x00004000>")
                # It is a ring and this run writes far more than 16 KB through
                # it, so the oldest lines are long gone — "Hello Swift" is not
                # in there by now. What we can assert is that it holds console
                # *text*: four letters running in `md`'s ASCII column, which a
                # buffer of zeroes (rendered as dots) cannot fake.
                #
                # Over a wide window, not a narrow one: where the ring's cursor
                # happens to be is not ours to predict, and a 64-byte peek that
                # lands in the middle of a hex dump has letters nowhere in it.
                # Adding one command anywhere earlier in this file used to be
                # enough to fail it. A kilobyte always spans a prompt.
                check("real-dtb-log-has-text", cmd(f"md {ring:#x} 1024"),
                      r"\|[ -~]*[A-Za-z]{4}[ -~]*\|")
            check("real-dtb-phram", cmd(f"fdt {real_addr:#x} prepare /reserved-memory/flash@{at:x}"),
                      rf"^    reg\s+<0x{at >> 32:08x} 0x{at & 0xffffffff:08x} 0x00000000 0x000\w{{5}}>",
                      r"^    compatible\s+phram",
                      r"^    label\s+adt")
            check("real-dtb-gpu", cmd(f"fdt {real_addr:#x} prepare /opp-table-gpu"),
                  r"^    compatible\s+operating-points-v2",
                  r"^      opp-microvolt\s+<0x000\w{5}>",
                  r"^      opp-microwatt\s+<0x00\w{6}>")
            check("real-dtb-dcp", cmd(f"fdt {real_addr:#x} prepare dcp"),
                  r"^    status\s+okay",
                  r"^    memory-region-names\s+dcp_data region57 region94 region95 framebuffer",
                  r"^    memory-region\s+<0x\w{8} 0x\w{8} 0x\w{8} 0x\w{8} 0x\w{8}>")
            if iova is not None and physical is not None:
                check("real-dtb-iova", cmd(f"dart dart-dcp {iova:#x} 0"),
                      rf"^  translates to 0x{physical:016x}")
            else:
                check("real-dtb-iova", "", r"could not read an IOVA out of /reserved-memory")

        # The appended-payload format, end to end and across two languages.
        # Tools/mkboot.py assembles a boot.bin from m1n1's src/payload.c, and the
        # monitor's scanner reads it back from the same source. They share no
        # code, so agreeing on where each item starts and how long it is means
        # something — and the offsets are exactly what silently goes wrong when
        # a blob is assembled by hand.
        tree = open(REAL_DTB, "rb").read() if REAL_DTB else \
            devicetree.for_payload(bootargs="polarboot=payloads")
        with tempfile.TemporaryDirectory() as td:
            tree_path = os.path.join(td, "payload.dtb")
            boot_path = os.path.join(td, "boot.bin")
            open(tree_path, "wb").write(tree)
            mk = subprocess.run(
                [sys.executable, "Tools/mkboot.py", IMAGE, "-o", boot_path,
                 "--var", "chainload=b5289046-a12b-4385-8640-3c1406edb2a3;m1n1/boot.bin",
                 "--var", "chosen.asahi,polar-payload-test=1",
                 "--dtb", tree_path],
                capture_output=True, text=True)
            if mk.returncode != 0:
                failures.append(f"mkboot: {mk.stderr.strip()}")
                record("mkboot", "fail", mk.stderr.strip())
                print(f"FAIL mkboot: {mk.stderr.strip()}")
                blob = None
            else:
                record("mkboot", "ok")
                print("ok   mkboot")
                blob = open(boot_path, "rb").read()

        if blob:
            # Only the appended part goes over the wire; the image in front of it
            # is the one already running.
            region = blob[len(open(IMAGE, "rb").read()):]
            payloads_at = scratch + 0x20_0000
            check("payloads-upload", upload(mon.write, wait_for, region, payloads_at),
                  rf"loaded {len(region)} bytes at 0x{payloads_at:016x}, crc 0x[0-9a-f]{{8}} OK")
            expected = [
                r"variable   chainload=b5289046-a12b-4385-8640-3c1406edb2a3;m1n1/boot\.bin",
                r"variable   chosen\.asahi,polar-payload-test=1",
                rf"devicetree 0x\w+  size 0x{len(tree):08x}",
                r"end: terminator",
            ]
            # A real tree names the machine it is for, which is the one thing
            # m1n1 reads before deciding to keep a tree at all.
            if REAL_DTB:
                expected.append(r"devicetree 0x\w+  size 0x\w+  apple,j313")
            check("payloads", cmd(f"payloads {payloads_at:#x}"), *expected)

        # Anything asked for by hand, here rather than later: after this the
        # machine may belong to a second instance of ourselves, which has no ADT
        # and therefore no power manager, no fuses and no carveouts to look at.
        if COMMANDS:
            print("--- commands ---")
            for line in COMMANDS.split(";"):
                line = line.strip()
                if line:
                    print(f"$ {line}\n{cmd(line)}")

        # And the jump itself. The only payload this machine has is us: our
        # image carries an Image header and takes a device tree in x0, so it
        # boots as somebody else's payload — and it is the only payload that
        # can say what it was handed. `keepwdt` leaves the alarm armed across
        # the jump, so a payload that never reaches its console still resets.
        #
        # Not when --boot is given, though: this hands the machine to a second
        # instance of ourselves, and *that* instance is the one a later --boot
        # would prepare a tree in. It has no ADT (it came up `from DTB`), so
        # every ADT-driven fixup silently does nothing and the payload gets a
        # tree 26 KB thinner than the one this instance would have written.
        # One handover per run.
        if not BOOT:
            payload = (scratch + 0x100_0000 + 0x1f_ffff) & ~0x1f_ffff
            payload_dtb = payload + 0x80_0000
            image = open(IMAGE, "rb").read()
            check("payload-upload", upload(mon.write, wait_for, image, payload),
                  rf"loaded {len(image)} bytes at 0x{payload:016x}, crc 0x[0-9a-f]{{8}} OK")

        # The peer handover, when it was asked for. Everything above ran under
        # the instance m1n1 chainloaded; everything below runs under one we
        # chainloaded ourselves, and all it was given is the boot_args pointer
        # iBoot left in x0.
        #
        # `platform  = from iBoot boot_args + ADT` is the whole check. Hand a
        # device tree over instead and the second instance still comes up, still
        # prints a banner, and says `from DTB` — with no ADT, no power manager
        # and a guessed UART. That one line is the difference, which is why the
        # checks after it ask for things only an ADT can answer.
        if not BOOT and SELF_CHAINLOAD:
            # At +0x800, which is the entry m1n1's stage 1 uses and the only one
            # nothing else exercises: QEMU -kernel, the Mach-O and chainload.py
            # all come in at offset 0 and land on the header's branch. Proving
            # 0x800 here is what makes writing an ESP a smaller step than it
            # would otherwise be.
            check("payload-chainload",
                  cmd(f"chainload {payload:#x} entry 0x800", timeout=120),
                  r"^  boot_args 0x\w+  ADT 0x\w+  size 0x\w+",
                  r"^chainload: jumping to 0x\w+ \(\+0x0800\) at EL2, x0 = boot_args, MMU off",
                  r"^Hello Swift", r"^CurrentEL = EL2",
                  r"^platform  = from iBoot boot_args \+ ADT",
                  r"^uart      = 0x0000000235200000  apple s5l",
                  r"^wdt       = 0x\w+  \(reboot available\)",
                  r"^heap      = ready", r"^BRK resumed OK", r"^MMU enabled")
            # Three things the DTB path cannot do at all. Without an ADT `power`
            # says "no power manager", `adt` says "not an iBoot boot", and the
            # model name has nowhere to come from.
            check("chainload-power", cmd("power"), r"^  \d+ power domains")
            check("chainload-adt", cmd("adt"),
                  r"^  adt     0x\w+  size 0x\w+", r"^  model   MacBookAir10,1")
            # A working monitor, not just a banner that got as far as printing.
            check("chainload-alive", cmd("cpu"),
                  r"MIDR_EL1  = 0x\w+", r"CNTFRQ    = 24000000 Hz")
            # And it reaches the hardware the first instance reached, through
            # an ADT it enumerated for itself: the same addresses and the same
            # power states as the `dart-list` check above.
            check("chainload-dart", cmd("dart"),
                  r"dart-sio\s+0x0235004000\s+t8020\s+on",
                  r"dart-usb0\s+0x0382f00000\s+t8020\s+on")

        elif not BOOT:
            tree = devicetree.for_payload(bootargs="polarboot=payload")
            check("payload-tree-upload", upload(mon.write, wait_for, tree, payload_dtb),
                  rf"loaded {len(tree)} bytes at 0x{payload_dtb:016x}, crc 0x[0-9a-f]{{8}} OK")
            check("payload-boot", cmd(f"boot {payload:#x} {payload_dtb:#x} keepwdt", timeout=120),
                  r"^  DTB'      0x\w+", r"\(chosen updated\)",
                  r"^boot: jumping to 0x\w+ at EL2, x0 = DTB, MMU off",
                  r"^Hello Swift", r"^CurrentEL = EL2", r"^platform  = from DTB",
                  r"^uart      = 0x0000000235200000  apple s5l",
                  r"^dockchan  = 0x000000023d128000  apple dockchannel")
            # The payload never saw boot_args: everything it knows about the panel
            # came out of the node we wrote.
            check("payload-panel", cmd("fb"),
                  rf"base    0x{fb_base:010x}",
                  rf"size    {fb_width} x {fb_height}, stride {fb_stride} bytes",
                  r"depth   0x\w+  30 bpp, x2r10g10b10")
            check("payload-draws", cmd("fb test"), r"^drew the test bars")
            check("payload-tree", cmd("fdt"),
                  r"^    bootargs\s+polarboot=payload",
                  r"^    framebuffer@\w+ \{", r"^      compatible\s+simple-framebuffer")

    # Somebody else's payload, once everything above has passed: U-Boot and
    # this machine's device tree, say. Nothing comes back from it, so this is
    # a capture and not a check, and the armed watchdog is what ends the run.
    if BOOT and BOOT_APPENDED:
        # Everything in one file, the way an ESP stage 2 carries it.
        base = (scratch + 0x400_0000 + 0x1f_ffff) & ~0x1f_ffff
        with tempfile.TemporaryDirectory() as td:
            boot_path = os.path.join(td, "boot.bin")
            argv = [sys.executable, "Tools/mkboot.py", IMAGE, "-o", boot_path]
            if BOOT_DTB:
                argv += ["--dtb", BOOT_DTB]
            argv += ["--kernel", BOOT]
            mk = subprocess.run(argv, capture_output=True, text=True)
            if mk.returncode != 0:
                print(f"FAIL mkboot: {mk.stderr.strip()}")
                failures.append(f"mkboot: {mk.stderr.strip()}")
                record("mkboot", "fail", mk.stderr.strip())
                sys.exit(1)
            print(mk.stdout.rstrip())
            blob = open(boot_path, "rb").read()
        print(f"--- handing the machine to a boot.bin carrying "
              f"{os.path.basename(BOOT)} at {base:#x} ---")
        check("boot-appended-upload", upload(mon.write, wait_for, blob, base),
              rf"loaded {len(blob)} bytes at 0x{base:016x}, crc 0x[0-9a-f]{{8}} OK")
        # +0x800 deliberately: the entry m1n1's stage 1 would use on the ESP.
        line = f"chainload {base:#x} entry 0x800" + (" nowdt" if BOOT_NOWDT else "")
        mon.write((line + "\r").encode())
        print(f"$ {line}")

    elif BOOT:
        blob = open(BOOT, "rb").read()
        base = (scratch + 0x400_0000 + 0x1f_ffff) & ~0x1f_ffff
        print(f"--- handing the machine to {os.path.basename(BOOT)} at {base:#x} ---")
        check("boot-upload", upload(mon.write, wait_for, blob, base),
              rf"loaded {len(blob)} bytes at 0x{base:016x}, crc 0x[0-9a-f]{{8}} OK")
        line = f"boot {base:#x}"
        if BOOT_DTB:
            tree, at = open(BOOT_DTB, "rb").read(), base + 0x400_0000
            check("boot-dtb-upload", upload(mon.write, wait_for, tree, at),
                  rf"loaded {len(tree)} bytes at 0x{at:016x}, crc 0x[0-9a-f]{{8}} OK")
            line += f" {at:#x}"
        if BOOT_INITRD:
            blob2, at = open(BOOT_INITRD, "rb").read(), base + 0x800_0000
            check("boot-initrd-upload", upload(mon.write, wait_for, blob2, at),
                  rf"loaded {len(blob2)} bytes at 0x{at:016x}, crc 0x[0-9a-f]{{8}} OK")
            line += f" initrd {at:#x} {len(blob2)}"
        line += ("" if BOOT_NOWDT else " keepwdt") + (" asis" if BOOT_ASIS else "")
        mon.write((line + "\r").encode())
        print(f"$ {line}")

    if BOOT:
        if BOOT_BAUD:
            time.sleep(min(2.0, BOOT_SECONDS))
            print(f"--- switching the port to {BOOT_BAUD} ---")
            set_baud(console_fd, BOOT_BAUD)
            time.sleep(max(0.0, BOOT_SECONDS - 2.0))
        else:
            time.sleep(BOOT_SECONDS)
        phase = "teardown"
        print(f"--- {BOOT_SECONDS:.0f} s of console ---\n{mon.transcript()}")
        dump()
        loader.kill()
        if not reset_target("the payload owns the machine now"):
            print("--- the armed watchdog brings m1n1 back on its own ---")
        sys.exit(1 if failures else 0)

    # Reset from the monitor so the next run needs no hands: m1n1's USB gadget
    # must disappear and come back.
    phase = "teardown"
    mon.write(b"reboot\r")
    try:
        wait_for(b"rebooting via the watchdog", 10)
        record("reboot", "ok", "accepted")
        print("ok   reboot (accepted)")
    except TimeoutError:
        failures.append("reboot: monitor did not accept it")
        record("reboot", "fail", "monitor did not accept it")
        print("FAIL reboot: monitor did not accept it")
    t = time.time()
    while os.path.exists(PROXY) and time.time() - t < 30:
        time.sleep(0.2)
    if os.path.exists(PROXY) and MODE == "hv":
        failures.append("reboot: the machine did not reset")
        record("reboot", "fail", "USB gadget still there after 30 s")
        print("FAIL reboot: USB gadget still there after 30 s")
    else:
        record("reboot", "ok", f"gadget gone after {time.time() - t:.1f} s")
        print(f"ok   reboot (gadget gone after {time.time() - t:.1f} s)")
        t = time.time()
        while not os.path.exists(PROXY) and time.time() - t < 180:
            time.sleep(0.5)
        if os.path.exists(PROXY):
            record("reboot", "ok", f"m1n1 back after {time.time() - t:.1f} s")
            print(f"ok   reboot (m1n1 back after {time.time() - t:.1f} s)")
        else:
            failures.append("reboot: m1n1 did not come back")
            record("reboot", "fail", "m1n1 did not come back within 180 s")
            print("FAIL reboot: m1n1 did not come back within 180 s")
finally:
    dump()
    loader.kill()
    os.close(console_fd)
    # Whatever happened — a clean finish, a failed check, a timeout, a SIGTERM
    # from the scheduler — the record goes out. A run that died holding useful
    # results is worth more than a bare exit code.
    # A run that was killed did not pass, however many checks it had got
    # through — reporting it as `passed` is exactly the wrong signal.
    write_report("terminated" if _terminated
                 else ("failed" if failures else "passed"))

if failures:
    print(f"\n{len(failures)} FAILED")
    sys.exit(1)
print(f"\nPASS ({MODE}, real hardware)")
