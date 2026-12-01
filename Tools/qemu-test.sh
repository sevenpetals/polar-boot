#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>

# Boot the SELFTEST build on QEMU and assert the console transcript:
# hello -> EL2 -> vectors installed -> BRK dump + resume -> data abort -> halt.
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:$PATH"
ELF=${ELF:-build/selftest/polar-boot.bin}
LOG=${LOG:-build/qemu-test.log}
SECS=${SECS:-10}
EL=${EL:-2}
VIRT=$([ "$EL" = 1 ] && echo off || echo on)
mkdir -p "$(dirname "$LOG")"; : > "$LOG"

qemu-system-aarch64 -M virt,virtualization=$VIRT,gic-version=3 -cpu max -m 1G \
    -nographic -serial file:"$LOG" -monitor none -display none -kernel "$ELF" &
PID=$!
for _ in $(seq 1 $((SECS*10))); do
    grep -qE "^(halt\.|Unrecoverable exception, halting\.)" "$LOG" 2>/dev/null && break
    sleep 0.1
done
kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null

echo "---- console ----"; cat "$LOG"; echo "-----------------"
ok=1
expect() { grep -qE "$1" "$LOG" || { echo "FAIL: missing /$1/"; ok=0; }; }
expect "Hello Swift"
expect "CurrentEL = EL$EL"
expect "platform  = from DTB"
expect "model     = linux,dummy-virt"
expect "ram       = 0x0000000040000000 \+ 0x0000000040000000"
expect "uart      = 0x0000000009000000  pl011"
expect "vectors installed"
expect "EC=0x3c.*BRK"
expect "BRK resumed OK"
expect "MMU enabled"
if [ "$EL" = 2 ]; then expect "SCTLR_EL2 = 0x0000000030c51835"; else expect "SCTLR_EL1 = 0x0000000030d5183d"; fi
expect "translate 0x0000000009000000 -> 0x0000000009000000  L2 device RW XN  ok"
expect "translate 0x0000000040200000 -> 0x0000000040200000  L3 normal RW X  ok"   # relocatable Image: QEMU loads at RAM+2MB
expect "L3 normal RW XN  ok"
expect "scratch   = 0x.* -> 0xdeadbeefcafef00d"
expect "EC=0x25.*Data abort \\(same EL\\)"
expect "FAR     = 0x0000000100000000"
expect "Unrecoverable exception, halting\\."
grep -q MISMATCH "$LOG" && { echo "FAIL: translation mismatch"; ok=0; }
grep -q "Selftest FAILED" "$LOG" && { echo "FAIL: unaligned load did not fault"; ok=0; }
[ $ok = 1 ] && echo "PASS" && exit 0
exit 1
