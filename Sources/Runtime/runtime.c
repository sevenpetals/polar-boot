/* SPDX-License-Identifier: MIT */
/* Copyright (c) 2026 Xiangbo Kong <yarshure@gmail.com> */

/* Stubs the Embedded Swift runtime may reference. posix_memalign/free
 * live in Sources/Memory/Heap.swift. */
#include <stddef.h>
#include <stdint.h>

void cpu_halt(void) __attribute__((noreturn));
uintptr_t polarboot_heap_alloc(uintptr_t size, uintptr_t alignment);
void polarboot_heap_free(uintptr_t address);

/* Embedded Swift's swift_slowAlloc/swift_slowDealloc land here. */
int posix_memalign(void **out, size_t alignment, size_t size) {
    uintptr_t p = polarboot_heap_alloc(size, alignment);
    if (!p) return 12;                  /* ENOMEM */
    *out = (void *)p;
    return 0;
}

void free(void *p) {
    if (p) polarboot_heap_free((uintptr_t)p);
}

void abort(void) { cpu_halt(); }

/* Called on Swift runtime traps (fatalError etc.) in some configurations. */
void __assert_fail(const char *a, const char *b, unsigned c, const char *d) {
    (void)a; (void)b; (void)c; (void)d;
    __builtin_trap();
}
