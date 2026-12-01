#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Fetch a range of the target's memory over the console: `load` backwards.

    host:    save <addr> <size>\r
    monitor: sending <size> bytes\r\n
    host:    reads exactly <size> raw bytes
    monitor: \r\nsent <size> bytes, crc 0x........\r\n

A hardware run used to leave a console log and nothing else. With this it
brings the bytes home — Apple's device tree, or the tree `boot` prepared —
and the comparison happens here, against a known-good copy, instead of by
eye.
"""
import os, re, sys, termios, threading, time

PROMPT = b"polar-boot> "


def crc32(data: bytes) -> int:
    crc = 0xFFFFFFFF
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = (crc >> 1) ^ (0xEDB88320 if crc & 1 else 0)
    return crc ^ 0xFFFFFFFF


def download(write, read_exactly, wait_for, addr: int, size: int, verbose=False) -> bytes:
    """`write` sends bytes, `read_exactly(n, timeout)` returns n bytes,
    `wait_for(pattern, timeout)` consumes through a pattern. Raises on a
    CRC mismatch or a short read."""
    write(f"save {addr:#x} {size}\r".encode())
    header = wait_for(b"sending ", 10)
    if b"save:" in header:
        raise RuntimeError(header.decode(errors="replace").strip())
    wait_for(b"\n", 10)                 # through the end of that line, CRLF and all
    data = read_exactly(size, timeout=60 + size / 20000)
    if len(data) != size:
        raise RuntimeError(f"short read: {len(data)} of {size} bytes")
    tail = wait_for(PROMPT, 20).decode(errors="replace")
    m = re.search(r"sent (\d+) bytes, crc (0x[0-9a-f]+)", tail)
    if not m:
        raise RuntimeError(f"no result line; got {tail!r}")
    if int(m.group(1)) != size:
        raise RuntimeError(f"target sent {m.group(1)}, asked for {size}")
    theirs, ours = int(m.group(2), 16), crc32(data)
    if theirs != ours:
        raise RuntimeError(f"crc mismatch: target {theirs:#010x}, host {ours:#010x}")
    if verbose:
        print(f"fetched {size} bytes from {addr:#x}, crc {ours:#010x}")
    return data


# --- standalone: talk to a serial port directly -----------------------------

def main():
    if len(sys.argv) < 5:
        print(__doc__)
        print("usage: serial_download.py <device> <addr> <size> <out-file>")
        return 2
    device, addr, size, out = sys.argv[1], int(sys.argv[2], 0), int(sys.argv[3], 0), sys.argv[4]

    fd = os.open(device, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    a = termios.tcgetattr(fd)
    a[0] = a[1] = a[3] = 0
    a[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    a[6][termios.VMIN] = 0
    a[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, a)
    os.set_blocking(fd, True)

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
                time.sleep(0.01)
    threading.Thread(target=pump, daemon=True).start()

    def write(data):
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]

    def wait_for(pattern, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with lock:
                i = buf.find(pattern)
                if i >= 0:
                    out_bytes = bytes(buf[:i + len(pattern)])
                    del buf[:i + len(pattern)]
                    return out_bytes
            time.sleep(0.01)
        raise TimeoutError(f"timed out waiting for {pattern!r}")

    def read_exactly(n, timeout):
        end = time.time() + timeout
        while time.time() < end:
            with lock:
                if len(buf) >= n:
                    data = bytes(buf[:n])
                    del buf[:n]
                    return data
            time.sleep(0.005)
        with lock:
            return bytes(buf)

    write(b"\r")
    wait_for(PROMPT, 10)
    data = download(write, read_exactly, wait_for, addr, size, verbose=True)
    with open(out, "wb") as f:
        f.write(data)
    print(f"wrote {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
