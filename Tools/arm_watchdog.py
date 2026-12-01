#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

"""Arm the SoC watchdog through m1n1's proxy, before handing the machine over.

Insurance for the chainload path: if our image wedges before its console
comes up, nobody can talk to it and m1n1 is already gone, so the machine
sits there until someone reaches the power button. An armed watchdog turns
that into a reboot back into m1n1.

polar-boot only pets the watchdog once its own `wdt` command arms one
(`Platform.pet()` checks `watchdogTimeout`), so a guest that reaches the
monitor and arms its own timeout takes over cleanly, and a guest that never
gets there resets.

Run from m1n1's proxyclient directory with M1N1DEVICE set:

    M1N1DEVICE=/dev/cu.usbmodemXXXX1 python3 arm_watchdog.py [seconds]
"""
import sys

sys.path.insert(0, ".")
from m1n1.setup import *                                          # noqa: F401,F403

seconds = int(sys.argv[1]) if len(sys.argv) > 1 else 120

# The alarm is a 32-bit count of 24 MHz ticks, so anything past 178 s wraps
# and the machine resets almost immediately instead of much later.
TICK = 24000000
MAX_SECONDS = (2**32 - 1) // TICK
if seconds > MAX_SECONDS:
    print(f"{seconds} s does not fit a 32-bit alarm at {TICK} Hz; using {MAX_SECONDS} s")
    seconds = MAX_SECONDS

# Registers as in m1n1's src/wdt.c: COUNT 0x10, ALARM 0x14, CTL 0x1c.
base = u.adt["/arm-io/wdt"].get_reg(0)[0]
p.write32(base + 0x14, TICK * seconds)
p.write32(base + 0x10, 0)
p.write32(base + 0x1c, 4)
print(f"watchdog at {base:#x} armed for {seconds} s")
