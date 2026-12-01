#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Run an m1n1 proxyclient tool against a pty instead of a serial port.

`hardware_test.py` lends proxyclient a pty when m1n1's proxy and our console
share one UART. A pty has no line speed, so pyserial's custom-baudrate ioctl
fails on it with ENOTTY and takes the tool down mid-chainload. The wire speed
is pinned on the real port by the driver, so dropping the call is exactly
right — everything still goes out at the speed the UART is actually running.

    pty_shim.py tools/chainload.py -r -E 0 image.bin
"""
import runpy, sys

try:
    import serial.serialposix as sp
    sp.Serial._set_special_baudrate = lambda self, baudrate: None
except ImportError:
    pass

sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name="__main__")
