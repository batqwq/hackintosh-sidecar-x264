#include "inline_hook.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>

static int (*g_orig_add)(int, int) = NULL;

__attribute__((noinline))
static int sample_target(int a, int b) {
    __asm__ volatile("" ::: "memory");
    return a * 10 + b + 3;
}

static int replacement_add(int a, int b) {
    return g_orig_add(a, b) + 1000;
}

int main(void) {
    /* 1. Standard System V / macOS VideoToolbox 13-byte push prologue */
    static const uint8_t p1[] = {
        0x55,                         /* push rbp */
        0x48, 0x89, 0xe5,             /* mov rbp, rsp */
        0x41, 0x57,                   /* push r15 */
        0x41, 0x56,                   /* push r14 */
        0x41, 0x55,                   /* push r13 */
        0x41, 0x54,                   /* push r12 */
        0x53                          /* push rbx */
    };
    assert(x86_64_safe_prologue_len(p1, 12) == 12);

    /* 2. 14-byte VTSessionSetProperties-style prologue (ending on test rdi, rdi) */
    static const uint8_t p2[] = {
        0x55, 0x48, 0x89, 0xe5,
        0x41, 0x57, 0x41, 0x56, 0x41, 0x54, 0x53,
        0x48, 0x85, 0xff              /* test rdi, rdi */
    };
    assert(x86_64_safe_prologue_len(p2, 12) == 14);

    /* 3. RIP-relative lea must be refused (returns 0) */
    static const uint8_t p_rip[] = {
        0x55, 0x48, 0x89, 0xe5,
        0x48, 0x8d, 0x05, 0x10, 0x00, 0x00, 0x00, /* lea rax, [rip+0x10] */
        0xc3
    };
    assert(x86_64_safe_prologue_len(p_rip, 12) == 0);

    /* 4. Short / branch prologue must be refused */
    static const uint8_t p_jmp[] = {
        0x55, 0x48, 0x89, 0xe5,
        0xe9, 0x00, 0x00, 0x00, 0x00
    };
    assert(x86_64_safe_prologue_len(p_jmp, 12) == 0);

    /* 5. Live RWX page inline hook + trampoline call test */
    uint8_t *page = mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                         MAP_ANON | MAP_PRIVATE, -1, 0);
    assert(page != MAP_FAILED);
    memcpy(page, (const void *)sample_target, 256);
    assert(inline_hook_install(page, (void *)replacement_add, (void **)&g_orig_add, "sample") == 0);
    int (*fn)(int, int) = (int (*)(int, int))page;
    int res = fn(4, 2);
    assert(res == 1045);

    printf("PASS test_inline_hook (5/5)\n");
    return 0;
}
