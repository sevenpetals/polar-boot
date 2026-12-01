#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Upload a file into polar-boot's memory through the monitor's `load` command.

As a module (used by the QEMU test drivers):
    upload(write, wait_for, data, addr)
        write(bytes)                  -> send to the console
        wait_for(pattern, timeout)    -> block until pattern seen (consumed)

As a tool against a real serial console (hardware UART at 1.5 Mbaud):
    serial_upload.py --device /dev/cu.usbserial-0 --baud 1500000 FILE ADDR
"""
import os, sys, termios, threading, time, zlib

CHUNK = 0x4000
PROMPT = b"polar-boot> "

def upload(write, wait_for, data: bytes, addr: int, chunk: int = CHUNK, verbose=False) -> str:
    crc = zlib.crc32(data) & 0xffffffff
    write(f"load {addr:#x} {len(data)} {crc:#x}\r".encode())
    wait_for(b"ready", 10)
    sent = 0
    t0 = time.time()
    while sent < len(data):
        piece = data[sent:sent + chunk]
        write(piece)
        sent += len(piece)
        wait_for(b".", 20)
        if verbose and sent % (chunk * 16) == 0:
            print(f"\r{sent}/{len(data)} {sent / 1024 / max(time.time() - t0, 1e-3):.0f} KB/s", end="", flush=True)
    out = wait_for(PROMPT, 30)
    if verbose: print()
    return out.decode(errors="replace").replace("\r", "")

# ---- standalone: real serial device ----

def _open_serial(dev: str, baud: int):
    fd = os.open(dev, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    attrs = termios.tcgetattr(fd)
    attrs[0] = 0; attrs[1] = 0                                     # iflag, oflag raw
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL          # cflag
    attrs[3] = 0                                                     # lflag raw
    attrs[4] = attrs[5] = getattr(termios, f"B{baud}", baud)
    attrs[6][termios.VMIN] = 0; attrs[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    os.set_blocking(fd, True)
    return fd

def main():
    args = sys.argv[1:]
    dev, baud = None, 115200
    if "--device" in args: dev = args[args.index("--device") + 1]
    if "--baud" in args: baud = int(args[args.index("--baud") + 1])
    pos = [a for i, a in enumerate(args) if not a.startswith("--") and (i == 0 or args[i - 1] not in ("--device", "--baud"))]
    if not dev or len(pos) != 2:
        print(__doc__); sys.exit(2)
    path, addr = pos[0], int(pos[1], 0)
    data = open(path, "rb").read()
    fd = _open_serial(dev, baud)
    buf = bytearray(); lock = threading.Lock()
    def reader():
        while True:
            try: b = os.read(fd, 4096)
            except OSError: break
            if not b: continue
            with lock: buf.extend(b)
    threading.Thread(target=reader, daemon=True).start()
    def write(b: bytes):
        view = memoryview(b)
        while view:
            n = os.write(fd, view); view = view[n:]
    def wait_for(pat: bytes, timeout: float) -> bytes:
        end = time.time() + timeout
        while time.time() < end:
            with lock:
                i = buf.find(pat)
                if i >= 0:
                    out = bytes(buf[:i + len(pat)]); del buf[:i + len(pat)]; return out
            time.sleep(0.005)
        with lock: pending = bytes(buf)
        raise TimeoutError(f"waiting for {pat!r}; pending {pending[-500:]!r}")
    write(b"\r"); wait_for(PROMPT, 5)
    print(f"uploading {len(data)} bytes to {addr:#x} via {dev} @ {baud}")
    print(upload(write, wait_for, data, addr, verbose=True))

if __name__ == "__main__":
    main()
