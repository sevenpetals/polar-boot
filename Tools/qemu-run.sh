#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

# Run the polar-boot ELF on QEMU virt at EL2.
#   DEBUG=1  -> add -s -S (gdb stub on :1234, wait for attach)
#   Ctrl-A X quits QEMU.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$PATH"
ELF=${ELF:-build/polar-boot.bin}   # raw Image (relocated at 0x40000000, DTB in x0); an .elf works too
QEMU=${QEMU:-qemu-system-aarch64}
exec "$QEMU" -M virt,virtualization=on,gic-version=3 -cpu max -m 1G \
    -nographic -serial mon:stdio -kernel "$ELF" ${DEBUG:+-s -S} "$@"
