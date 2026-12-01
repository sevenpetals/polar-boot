#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Run a kernel on QEMU virt for N seconds and print what it wrote to the serial console.
Usage: qemu-capture.py <kernel(.bin|.elf)> [seconds] [extra qemu args...]"""
import os, subprocess, sys
os.environ["PATH"] = "/opt/homebrew/bin:" + os.environ.get("PATH", "")
kernel = sys.argv[1]; secs = float(sys.argv[2]) if len(sys.argv) > 2 else 5
extra = sys.argv[3:]
if kernel.endswith(".macho"):
    # jprx/qemu-sptm Apple machine (see Tools/qemu-darwin-test.py for the assets)
    q = os.environ.get("QEMU_DARWIN", os.path.expanduser("~/github/darwin-vm/qemu-sptm/build/qemu-system-aarch64"))
    a = os.environ.get("DARWIN_ASSETS", os.path.expanduser("~/polar-boot-assets/darwin"))
    cmd = [q, "-M", "darwin", "-bootkc", kernel, "-dtree", a + "/dtree", "-tc", a + "/dummy.bin",
           "-ramdisk", a + "/dummy.bin", "-args", "polar-boot", "-m", "2G",
           "-nographic", "-monitor", "none", "-no-reboot", *extra]
else:
    cmd = ["qemu-system-aarch64", "-M", "virt,virtualization=on,gic-version=3", "-cpu", "max", "-m", "1G",
           "-nographic", "-monitor", "none", "-no-reboot", "-kernel", kernel, *extra]
try:
    out = subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         timeout=secs).stdout
except subprocess.TimeoutExpired as e:
    out = e.stdout or b""
sys.stdout.write(out.decode(errors="replace").replace("\r", ""))
