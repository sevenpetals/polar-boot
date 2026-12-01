# polar-boot

A bare-metal Apple Silicon bootloader, interactive monitor, and EL2 hypervisor
written in **Embedded Swift** (`aarch64-none-none-elf`), licensed under MIT.

`polar-boot` runs directly on Apple Silicon hardware (enrolled as a raw boot
object under iBoot, or chainloaded) as well as on QEMU `virt` and
`qemu-sptm -M darwin`. The same relocatable AArch64 binary inspects `x0` at
entry to detect either an FDT (Linux boot protocol) or XNU `boot_args` (iBoot),
and can hand the machine off to **FreeBSD** (including direct `kernel.bin` boot
without U-Boot) or **Linux**.

## Quick Start (QEMU)

Requirements:
- A Swift toolchain with Embedded Swift support (Swift 6.2 or newer) installed in
  `~/Library/Developer/Toolchains` (or pass `TOOLCHAIN=/path/to/x.xctoolchain`)
- Python 3
- `qemu-system-aarch64` (for running the QEMU monitor and test targets)

```sh
make            # builds build/polar-boot.{elf,bin,macho}
make qemu       # interactive monitor on QEMU virt (Ctrl-A X to quit)
make test-unit  # host-side SwiftPM unit tests (no QEMU or hardware needed)
make test       # unit tests + QEMU EL2/EL1/VHE/monitor tests
```

## Capabilities

- **Bare-metal Embedded Swift:** Compiled for `aarch64-none-none-elf` with no
  Foundation, no libc, and no external Swift runtime dependency. Includes a
  16 KiB-granule page allocator and size-class slab heap behind
  `posix_memalign`/`free`.
- **Exception handling & MMU:** Full AArch64 vector table, syndrome decoding,
  register dumps, 16 KiB stage-1 page tables with 32 MiB block mappings, and
  software page-table walks (`walk`, `v2p`).
- **EL2 / VHE & Hypervisor:** Runs at EL2 (with or without VHE) or EL1. At EL2
  it can drop to EL1, service hypercalls, and run a stage-2 guest VM with
  trapped/replayed MMIO tracing (`vm`, `trace`).
- **OS loading & FDT preparation:**
  - Boots AArch64 **Linux** `Image` (+ optional initrd and command line) and
    **FreeBSD** kernels (via U-Boot or directly from `kernel.bin` without
    U-Boot/`loader(8)`).
  - Parses Apple Device Tree (ADT) and rewrites/prepares Flattened Device Trees
    (FDT) for payloads (`memory`, `reserved-memory` with `no-map`, `/cpus`,
    `/chosen`, framebuffer, coproc/display/USB tunables, SMBIOS identity).
  - Supports appended multi-payload boot bundles (`Tools/mkboot.py`), GPT/FAT32
    inspection, and raw serial payload uploads (`load`).
- **Apple Silicon hardware subsystems:**
  - **Interrupts & clocks:** Apple Interrupt Controller (AIC), ARM generic
    timer, GICv3 (QEMU), and PMGR power-domain tables.
  - **IOMMU & DMA:** Apple DART page-table walking/mapping and SART range
    inspection.
  - **Coprocessors:** ASC mailboxes, RTKit boot handshake and shared buffers,
    AFK/EPIC ring transport, and SMC key read/write.
  - **Display & console:** Early framebuffer rendering (`x2r10g10b10`),
    on-screen bitmap text console, splash screen support, plus DCP / IOMFB
    bring-up for HDMI and USB-C DisplayPort on Apple Silicon (`t8152`).
  - **USB & PCIe:** USB-C PHY/DWC3 bring-up, USB PD controller access,
    built-in CDC-ACM USB serial console gadget, and PCIe root-complex init.
  - **Console backends:** PL011 (QEMU), Apple s5l UART, Apple DockChannel UART,
    and framebuffer text console.

Hardware bring-up and boot paths have been verified on Apple M1 (`t8103`), M5
(`t8142`), and M6 (`t8152`) machines, alongside automated QEMU `virt` and
`qemu-sptm -M darwin` checks.

## Build Targets

| Target | Description |
| --- | --- |
| `make` | Build `build/polar-boot.{elf,bin,macho}` and print section sizes |
| `make qemu` | Boot `build/polar-boot.bin` on QEMU `virt` at EL2 |
| `make test-unit` | Run host-side XCTest suite (`Package.swift`, hardware-free logic) |
| `make test-selftest` | QEMU `virt` EL2 exception/MMU self-test |
| `make test-el1` | QEMU `virt` EL1 (`virtualization=off`) self-test and monitor suite |
| `make test-vhe` | QEMU `virt` EL2 with `HCR_EL2.E2H` forced on |
| `make test-monitor` | Drive ~30 monitor commands over QEMU serial |
| `make test-boot` | Boot a real Linux/FreeBSD test image if `LINUX_IMAGE` is present |
| `make test-darwin` | Run monitor checks on `qemu-sptm -M darwin` if `QEMU_DARWIN` + `DARWIN_ASSETS` are present |
| `make disasm` | Disassemble `build/polar-boot.elf` |

Optional build flags:
- `TOOLCHAIN=/path/to/swift.xctoolchain` — override Embedded Swift toolchain
- `EARLY_DEBUG=1` — emit single-letter stage markers directly from `Assembly/entry.S`
- `SPLASH=path/to/logo.svg` or `SPLASH_FRAMES=dir/` — embed boot splash artwork

## Repository Layout

```text
Assembly/     AArch64 Image entry header, self-relocation, vectors, CPU/context primitives
Linker/       apple-silicon.ld (static-PIE layout linked at 0)
Sources/
  ARM64/      System registers, Apple core/SoC tables, CPU primitives
  Apple/      AIC, PMGR, DART, SART, ASC/RTKit, AFK, SMC, DCP/HDMI/DP, USB, PCIe, WDT
  Boot/       Entry point, platform discovery, boot_args, firmware version detection
  Console/    PL011, s5l, DockChannel, framebuffer text console, CRC32, parsing
  DeviceTree/ ADT reader, FDT reader/builder/editor, payload FDT fixups & validation
  Exception/  Vector setup, syndrome decode, register dumps
  Hypervisor/ EL1 guest world, hypercalls, stage-2 VM and MMIO trace
  Loader/     Linux/FreeBSD handoff, appended payloads, display boot policy
  MMU/        16 KiB stage-1 page tables, descriptors, MMU control
  Memory/     Typed physical/virtual/IOVA addresses, page allocator, slab heap
  Monitor/    Interactive console loop and raw serial upload/download
  Runtime/    Minimal freestanding C runtime shims for Embedded Swift
  Storage/    Block device abstraction, GPT, FAT32 reader
Tests/        Host-side SwiftPM unit tests (PolarBootCore)
Tools/        QEMU test harnesses, payload/Mach-O/ESP builders, serial upload, font/image tools
doc/          Boot-chain notes (doc/boot-chain.md) and third-party license notices
```

## Documentation

- [`doc/boot-chain.md`](doc/boot-chain.md) — technical notes on running directly
  under iBoot (early console, `HCR_EL2`, unaligned `boot_args` before MMU
  enable, and direct FreeBSD handoff).

## License

`polar-boot` is licensed under the **MIT License** (see [`LICENSE`](LICENSE)).

The bitmap console font data in `Sources/Console/FontData.swift` is rasterized
from Source Code Pro Bold under the **SIL Open Font License 1.1** (see
[`doc/licenses/OFL-1.1-SourceCodePro.txt`](doc/licenses/OFL-1.1-SourceCodePro.txt)).
