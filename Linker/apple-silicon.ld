/* SPDX-License-Identifier: MIT */
/* Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com> */

/* polar-boot link script: position-independent image, linked at 0.
 * The loader (QEMU -kernel, m1n1 kboot) may place it at any 2 MB-aligned
 * address; Assembly/entry.S applies the R_AARCH64_RELATIVE fixups in
 * .rela.dyn before any Swift runs. Layout doubles as the AArch64 Linux
 * Image contract: header at offset 0, image_size covers .bss + stack. */
ENTRY(_start)

SECTIONS {
    . = 0;
    __image_start = .;

    .text : {
        KEEP(*(.text.boot))
        *(.text .text.*)
    }
    /* m1n1's stage 1 enters a stage 2 at exactly +0x800 and does not ask; see
     * the comment on `_boot` in Assembly/entry.S. Growing the Image header past
     * 0x800 would move the entry and turn that into a machine that sits dead,
     * so it is a link error instead. */
    ASSERT(_boot - __image_start == 0x800,
           "_boot must be at image + 0x800: m1n1 stage 1 enters there")

    .rodata ALIGN(0x4000) : {
        *(.rodata .rodata.*)
        *(.swift_modhash .swift_modhash.*)
        *(.data.rel.ro .data.rel.ro.*)
        *(.got .got.plt)
    }

    /* PIE metadata (each needs its own section type); entry.S consumes .rela.dyn */
    .rela.dyn ALIGN(8) : { __rela_start = .; *(.rela.dyn) __rela_end = .; }
    .dynamic  ALIGN(8) : { *(.dynamic) }
    .dynsym   ALIGN(8) : { *(.dynsym) }
    .dynstr            : { *(.dynstr) }
    .gnu.hash ALIGN(8) : { *(.gnu.hash) }
    .hash     ALIGN(8) : { *(.hash) }

    .data ALIGN(0x4000) : {
        *(.data .data.*)
    }

    .bss ALIGN(0x4000) (NOLOAD) : {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    }

    .stack ALIGN(0x4000) (NOLOAD) : {
        __stack_bottom = .;
        . += 0x10000;
        __stack_top = .;
    }

    . = ALIGN(0x4000);
    __image_end = .;
    __image_size = ABSOLUTE(__image_end - __image_start);

    /* non-alloc metadata, kept for objdump/lldb; not loaded */
    .symtab   0 : { *(.symtab) }
    .strtab   0 : { *(.strtab) }
    .shstrtab 0 : { *(.shstrtab) }

    /DISCARD/ : {
        *(.note.GNU-stack) *(.note.gnu.build-id) *(.comment) *(.eh_frame) *(.eh_frame_hdr)
        *(.ARM.exidx*) *(.ARM.extab*) *(.interp) *(.rela.plt) *(.plt) *(.iplt) *(.igot*)
    }
}
