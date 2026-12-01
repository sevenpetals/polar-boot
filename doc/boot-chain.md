# From m1n1's payload to being m1n1

polar-boot spent its whole life as something m1n1 handed the machine to. This is
what it took to become the thing iBoot hands the machine to, written down
because most of it was learned by losing a boot cycle to it.

The end state on this J313:

```
iBoot → polar-boot (enrolled) → FreeBSD, from inside polar-boot's own file
```

No m1n1 anywhere, nothing sent over the console after iBoot hands over, and it
reaches a `login:`. The enrolled boot object is ours and so is
`<ESP>/m1n1/boot.bin` — though see stage 5/6 below for why the second one is
inert once the first one is ours.

A detail from that boot worth keeping, because it is an independent check of
work done blind earlier: FreeBSD's own driver reports

```
apple_sart0: <Apple SART> mem 0x27bc50000-0x27bc5ffff
apple_sart0: v2, 5 of 16 entries in use
```

which is exactly what `Sources/Apple/SART.swift` reads — version 2, five of
sixteen — from a completely separate implementation.

## Where it started

```
iBoot → m1n1 stage 1 (enrolled) → m1n1 stage 2 (ESP) → polar-boot (over the probe)
```

Every image polar-boot ever ran was chainloaded by a full m1n1 that had already
brought the machine up: caches configured, chicken bits applied, the watchdog
off, `HCR_EL2` set, and `boot_args` **rebuilt by m1n1** into its own aligned
structure. None of that was visible as a dependency until it went away.

## The plan, and what each stage was actually for

Four stages needed nobody at the machine; two needed a person.

| | | |
|---|---|---|
| 1 | `chainload` passing **boot_args**, not a device tree | `Platform.discover` tries `FDT(at:)` first and falls back to `BootArgs`, so a peer handed a DTB comes up happily down the QEMU path — banner, prompt, working monitor, and no ADT, no PMGR, a guessed UART. It has to be its own command, not a flag on `boot`. |
| 2 | entry at **+0x800** | `src/chainload.c:109` is `next_stage.args[4] = new_base + 0x800`, hardcoded, because m1n1's own vectors occupy the first 0x800 bytes. Nothing negotiates it. The Image header at offset 0 was already a branch, so only `_boot` had to move. |
| 3 | the appended-payload format | A stage 2 on the ESP cannot wait for a `load` over the console. `Sources/Loader/Payload.swift` reads m1n1's format, `Tools/mkboot.py` writes it. |
| 4 | booting what came appended | m1n1's `payload_run()`: keep the kernel and the one tree that names this machine, copy the kernel to a 2 MB boundary, boot it. Reached a FreeBSD `login:` while m1n1 was still the loader. |
| 5 | replace stage 2 (the ESP file) | A file copy from macOS. |
| 6 | replace stage 1 (the enrolled object) | `bputil -nc` + `kmutil configure-boot --raw --entry-point 2048`, in 1TR. |

Stages 5 and 6 were done together. That turned out to matter: **polar-boot as
stage 1 does not read the ESP** — it has no NVMe and no chainload-from-disk — so
once it is the enrolled object, the ESP copy is inert and every update needs
another 1TR session. The two-level split exists precisely so stage 1 rarely
changes; collapsing it costs the fast loop.

## What iBoot does not do that m1n1 did

Found the hard way, in the order the machine gave them up.

### 1. The console came up too late, so nothing else was findable

This is the one that mattered. `Platform.discover` probed the watchdog, the AIC
and the PMGR — all MMIO — *before* `Console.setup()`, with `Exception.install()`
later still. Any fault in there jumped to an uninitialised `VBAR_EL2` and the
machine stopped with nothing on screen and nothing on the wire.

So the first three attempts produced exactly one letter of output between them,
and each one cost a full 1TR cycle to learn one bit. m1n1 does it the other way:
`_start_c` brings the UART and dockchannel up immediately after it has the ADT
pointer, and only then goes near a device.

**Do this first, before debugging anything else.** Tree parsing is ordinary
memory; the console; the exception vectors; *then* devices, each labelled before
it is touched. The moment vectors were installed early, the next boot printed
`ESR`, `FAR` and the registers, and the actual bug was obvious.

### 2. `HCR_EL2` was never set on hardware

m1n1 sets E2H, TGE, API, APK, TEA, RW, AMO, IMO, FMO unconditionally every boot
(`src/exception.c`). polar-boot's block that does the same is `#if VHE` — a
QEMU-only build flag, never compiled into the hardware image. Every successful
run in this tree's history had inherited the value from m1n1 without ever
configuring it.

Set on Apple silicon only: QEMU's virt is tested both ways, and forcing E2H
there collapses the non-VHE coverage and changes the `SCTLR_EL2` the suite
asserts on.

### 3. boot_args is not aligned, and the MMU is off

iBoot does not align the pointer in x0. Observed: `...004` (4-mod-8) on the
320 KB image, `...efa` (2-mod-4) on the 1 MB one. With the MMU off every byte of
memory is Device-nGnRnE, where an unaligned access is an **alignment fault**,
not a slow load:

```
ESR = 0x96000021  EC=0x25 ISS=0x21  Data abort (same EL)
FAR = 0x0000000804738014          <- x0 + 0x10, exactly physBase
```

m1n1 never meets this because `_start_c` does `memcpy(&cur_boot_args, boot_args,
1152)` into its own aligned struct first — `bl memcpy` with `w2 = 0x480`, right
there in its disassembly.

**The address moves with the size of the boot object.** That is why appending a
kernel exposed a fault the bare image did not: 4-mod-8 survives a 32-bit read,
2-mod-4 does not.

### 4. "Byte-wise" in the source is not byte-wise in the object

The first fix rewrote every `BootArgs` field as `b[0] | b[1] << 8 | ...` and
**changed nothing** — same fault, same address. LLVM recognises the pattern and
emits one `ldr` plus `rev`.

Use `VolatileMappedRegister<UInt8>`, and **check `llvm-objdump`**:

```
dd5c: ldrb  w8,  [x0]
dd60: ldrb  w9,  [x0, #0x1]
dd68: ldrb  w10, [x0, #0x2]
dd6c: ldrb  w11, [x0, #0x3]
```

Unaligned accesses fault when the MMU is off. That rule applies to anything
read before the MMU is on.

### 5. `FDT` is tried before `BootArgs`, and its magic read is 32-bit

`Platform.discover(bootPointer:)` calls `FDT(at:)` first, which opens with
`loadUnaligned(as: UInt32.self)`. On a 2-mod-4 pointer that dies before
`BootArgs` is ever reached — `FAR` equal to x0. Fixing only `BootArgs` fixed
only half the dispatch. The magic is peeked byte-wise now.

### 6. `virt_base` moves, sometimes into the high half

Four boots gave `0x4078000`, `0x6078000`, `0x12078000` and `0xfffffffffe078000`.
The ADT address is `devtree - virt_base + phys_base`, so the last one is only
correct because that arithmetic wraps. `&-`/`&+` in
`BootArgs.deviceTreePhysical` is load-bearing, not tidiness.

### 7. The watchdog, and why the obvious place to fix it was wrong

iBoot hands over with the bring-up watchdog running; m1n1 turns it off
(`wdt_disable()`, `src/main.c:161`). Not doing it means an idle prompt resets a
couple of minutes in, every time.

Doing it is not one line, because qemu-sptm's darwin machine describes a
watchdog it does not implement, and nothing tells the two machines apart
beforehand — the emulator even reports `model = Macmini9,1`. So the block is
probed: poke the harmless count register, and if that faults, never touch the
control register at all.

**How an unimplemented register fails depends on the translation regime**, which
is the part that cost three attempts:

| | MMU off (Device-nGnRnE) | MMU on, mapped device |
|---|---|---|
| count +0x10 | **hangs**, no exception to catch | external abort, `ISS=0x50`, catchable |
| control +0x1c | hangs | hangs |

The natural home for this was next to the rest of device discovery — and that
runs before the MMU, where the probe hangs on its own first access with nothing
on screen. `Platform.quietenWatchdog()` therefore runs *after* `MMU.enable`, and
that is the whole reason it is not part of `discoverDevices`.

`ProbedAccess` in `Sources/Exception/Exception.swift` is the catcher: a data
abort taken while `expected` is set steps over the instruction instead of
halting. It is deliberately not a general facility — a **power-gated** block on
this SoC hangs rather than aborting, so this cannot make touching one safe.

qemu-sptm takes the failure branch every run, which is the only coverage that
branch has; `Tools/qemu-darwin-test.py` asserts on it, and the assertion was
checked by pinning it to the other branch and watching it go red.

### 8. A white Apple is not a diagnosis

iBoot's logo stays on screen whether the hand-over worked or died, and on a
machine with no probe attached that logo is all there is. polar-boot now paints
the panel the moment it has a console, straight to the physical address in
boot_args with the MMU still off. **A white Apple now means the boot object
never got that far.**
