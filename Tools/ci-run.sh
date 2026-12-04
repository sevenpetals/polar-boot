#!/bin/sh
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com>
#
# CI entrypoint for polar-boot: builds the Embedded Swift bare-metal image,
# runs host XCTest unit tests when Xcode/CLT (or Linux/FreeBSD Swift) is
# available, and runs the QEMU virt EL2 / EL1 / VHE / monitor regression suites.
set -eu

for d in \
    /opt/homebrew/opt/make/libexec/gnubin \
    /opt/homebrew/opt/python@3.13/libexec/bin \
    /opt/homebrew/opt/python@3.12/libexec/bin \
    /opt/homebrew/bin; do
    if [ -d "$d" ]; then
        PATH="$d:$PATH"
    fi
done
export PATH

MAKE_CMD=make
if [ "$(uname -s)" = "FreeBSD" ] && command -v gmake >/dev/null 2>&1; then
    MAKE_CMD=gmake
fi

SWIFT_TEST_FLAGS_ARG=""
if [ "$(uname -s)" = "FreeBSD" ]; then
    SWIFT_TEST_FLAGS_ARG="SWIFT_TEST_FLAGS=--build-system native"
fi

echo "==> Environment"
uname -srm
"$MAKE_CMD" --version | head -n 1
python3 --version
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    qemu-system-aarch64 --version | head -n 1
fi

echo "==> Bare-metal build ($MAKE_CMD all)"
"$MAKE_CMD" all

echo "==> Host unit tests ($MAKE_CMD test-unit)"
if [ "$(uname -s)" != "Darwin" ] || xcode-select -p >/dev/null 2>&1; then
    if [ -n "$SWIFT_TEST_FLAGS_ARG" ]; then
        "$MAKE_CMD" test-unit "$SWIFT_TEST_FLAGS_ARG"
    else
        "$MAKE_CMD" test-unit
    fi
elif [ "${REQUIRE_UNIT:-0}" = "1" ]; then
    echo "error: REQUIRE_UNIT=1 but Xcode / Command Line Tools are not installed" >&2
    exit 1
else
    echo "test-unit: skipped (Xcode / Command Line Tools not installed on this runner)"
fi

echo "==> QEMU regression suites"
if command -v qemu-system-aarch64 >/dev/null 2>&1; then
    "$MAKE_CMD" test-selftest test-el1 test-vhe test-monitor
elif [ "${REQUIRE_QEMU:-1}" = "1" ]; then
    echo "error: qemu-system-aarch64 not found in PATH" >&2
    exit 1
else
    echo "qemu tests: skipped (qemu-system-aarch64 not installed)"
fi

echo "==> CI PASS"
