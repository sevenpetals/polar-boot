#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Put a picture on the Mac's panel with polar-boot, in one command.

Convert an SVG or a ready RGBA8 blob, chainload polar-boot over m1n1, upload
the pixels through the monitor's `load`, and blit them onto the framebuffer
iBoot left running. Nothing here touches the display controller, so the image
lands on top of whatever is already on screen.

  Tools/draw_image.py ~/Desktop/Daemon-phk.svg --width 191 --height 208 \
      --proxy /dev/cu.usbmodemXXXX1 --console /dev/cu.usbmodem21302 \
      build/polar-boot.macho

A .raw input is taken as premultiplied RGBA8 and needs --width/--height.
Without --x/--y the image is centred. The screen is cleared first, to black
or to --background <rgb>; --over composites onto what is already there
instead, which is how you prove the existing picture survives. The machine
reboots itself at the end unless --stay is given.
"""
import os, subprocess, sys, termios, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from serial_upload import upload

PROMPT = b"polar-boot> "
FLAGS = ("--m1n1", "--proxy", "--console", "--width", "--height", "--x", "--y",
         "--addr", "--toolchain", "--timeout", "--background")


def arg(name, default=None):
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


def rasterise(path, width, height):
    """SVG in, headerless premultiplied RGBA8 out, via the AppKit helper."""
    out = os.path.join("build", os.path.basename(path).rsplit(".", 1)[0] + ".raw")
    os.makedirs("build", exist_ok=True)
    helper = os.path.join("build", "svg2raw")
    if not os.path.exists(helper) or os.path.getmtime(helper) < os.path.getmtime(
            os.path.join(HERE, "svg2raw.swift")):
        # swiftc, not `swift file.swift`: the interpreter cannot link AppKit.
        subprocess.run(["swiftc", "-O", os.path.join(HERE, "svg2raw.swift"), "-o", helper], check=True)
    subprocess.run([helper, path, out, str(width), str(height)], check=True)
    return out


def open_serial(dev):
    """Raw mode, and leave the line speed alone: these are USB CDC devices
    where setting a rate termios does not know about just fails."""
    fd = os.open(dev, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0
    a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    a[6][termios.VMIN] = 0
    a[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, a)
    os.set_blocking(fd, True)
    return fd


def main():
    positional = [a for i, a in enumerate(sys.argv[1:], 1)
                  if not a.startswith("--") and sys.argv[i - 1] not in FLAGS]
    if len(positional) != 2:
        print(__doc__)
        sys.exit(2)
    picture, image = positional
    width = int(arg("--width", "191"))
    height = int(arg("--height", "208"))
    m1n1 = arg("--m1n1", os.path.expanduser("~/github/m1n1"))
    proxy = arg("--proxy", "/dev/cu.usbmodemXXXX1")
    console = arg("--console", "/dev/cu.usbmodem21302")
    addr = int(arg("--addr", "0x8a0000000"), 0)
    toolchain = arg("--toolchain", "")

    raw = picture if picture.endswith(".raw") else rasterise(picture, width, height)
    data = open(raw, "rb").read()
    expected = width * height * 4
    if len(data) != expected:
        print(f"{raw}: {len(data)} bytes, expected {expected} for {width}x{height} RGBA8")
        sys.exit(1)

    if not toolchain:
        root = os.path.expanduser("~/Library/Developer/Toolchains")
        for name in ("swift-6.2-RELEASE.xctoolchain", "swift-latest.xctoolchain"):
            candidate = os.path.join(root, name, "usr/bin/")
            if os.path.exists(candidate + "clang"):
                toolchain = candidate
                break
    # If the image wedges before its console comes up, m1n1 is already gone;
    # an armed watchdog makes that a reboot rather than a power button.
    arm = subprocess.run(["/usr/bin/python3", os.path.join(HERE, "arm_watchdog.py"), "170"],
                         cwd=os.path.join(m1n1, "proxyclient"),
                         env=dict(os.environ, M1N1DEVICE=proxy),
                         capture_output=True, text=True)
    print(arm.stdout.strip() or arm.stderr.strip()[-300:])

    print(f"chainloading {image} over m1n1 on {proxy}")
    loader = subprocess.Popen(["/usr/bin/python3", "tools/chainload.py", "-r", "-E", "0",
                               os.path.abspath(image)],
                              cwd=os.path.join(m1n1, "proxyclient"),
                              env=dict(os.environ, M1N1DEVICE=proxy, PYTHONUNBUFFERED="1",
                                       TOOLCHAIN=toolchain, LLDDIR=toolchain,
                                       ARCH="aarch64-none-elf", USE_CLANG="1"),
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    fd = open_serial(console)
    buf = bytearray()
    lock = threading.Lock()

    def pump():
        while True:
            try:
                b = os.read(fd, 4096)
            except OSError:
                break
            if b:
                with lock:
                    buf.extend(b)
            else:
                time.sleep(0.02)

    threading.Thread(target=pump, daemon=True).start()

    def write(b):
        view = memoryview(b)
        while view:
            view = view[os.write(fd, view):]

    def wait_for(pat, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with lock:
                i = buf.find(pat)
                if i >= 0:
                    out = bytes(buf[:i + len(pat)])
                    del buf[:i + len(pat)]
                    return out
            time.sleep(0.005)
        with lock:
            tail = bytes(buf[-800:])
        raise TimeoutError(f"waiting for {pat!r}; pending {tail!r}")

    try:
        wait_for(b"Hello Swift", float(arg("--timeout", "300")))
        wait_for(PROMPT, 60)
        write(b"wdt 170\r")
        wait_for(PROMPT, 20)
        write(b"fb\r")
        print(wait_for(PROMPT, 30).decode(errors="replace").replace("\r", ""))
        print(f"uploading {len(data)} bytes of {width}x{height} RGBA8 to {addr:#x}")
        print(upload(write, wait_for, data, addr, verbose=True))
        if "--over" not in sys.argv:
            # Clear after the upload, not before, so the screen only goes
            # blank for the moment between the two.
            background = int(arg("--background", "0x000000"), 0)
            write(f"fb clear {background:#x}\r".encode())
            print(wait_for(PROMPT, 30).decode(errors="replace").replace("\r", ""))
        place = ""
        if "--x" in sys.argv and "--y" in sys.argv:
            place = f" {int(arg('--x'), 0)} {int(arg('--y'), 0)}"
        write(f"fb image {addr:#x} {width} {height}{place}\r".encode())
        print(wait_for(PROMPT, 30).decode(errors="replace").replace("\r", ""))
        if "--stay" in sys.argv:
            # Leave the picture up: the bring-up watchdog would otherwise
            # reset the machine a couple of minutes later and wipe it.
            write(b"wdt off\r")
            wait_for(PROMPT, 20)
            print("watchdog off, picture stays up")
        else:
            write(b"reboot\r")
            wait_for(b"rebooting via the watchdog", 10)
            print("rebooting")
    finally:
        loader.kill()
        os.close(fd)


if __name__ == "__main__":
    main()
