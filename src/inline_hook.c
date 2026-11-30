#include "inline_hook.h"

#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <os/log.h>
#include <string.h>
#include <sys/mman.h>

static os_log_t hook_log(void) {
    static os_log_t log = NULL;
    if (!log) log = os_log_create("com.sidecar-x264.patch", "hook");
    return log;
}

static size_t modrm_extra_len(const uint8_t *p, size_t max_left) {
    if (max_left < 1) return 0;
    uint8_t modrm = p[0];
    uint8_t mod = (modrm >> 6) & 3;
    uint8_t rm = modrm & 7;
    if (mod == 3) return 1;
    if (mod == 0 && rm == 5) return 0; /* RIP-relative: refuse relocation */
    size_t extra = 1;
    if (rm == 4) {
        if (max_left < 2) return 0;
        uint8_t sib = p[1];
        uint8_t base = sib & 7;
        extra++;
        if (mod == 0 && base == 5) extra += 4;
    }
    if (mod == 1) extra += 1;
    else if (mod == 2) extra += 4;
    return (extra <= max_left) ? extra : 0;
}

static size_t decode_one_x86_64_insn(const uint8_t *p, size_t max_left) {
    if (!p || max_left < 1) return 0;

    /* endbr64: f3 0f 1e fa */
    if (max_left >= 4 && p[0] == 0xf3 && p[1] == 0x0f && p[2] == 0x1e && p[3] == 0xfa) {
        return 4;
    }
    /* single-byte nop */
    if (p[0] == 0x90) return 1;
    /* push rax..rdi (0x50..0x57) */
    if (p[0] >= 0x50 && p[0] <= 0x57) return 1;

    size_t idx = 0;
    uint8_t rex = 0;
    if ((p[idx] & 0xf0) == 0x40) {
        rex = p[idx];
        idx++;
        if (idx >= max_left) return 0;
    }
    uint8_t op = p[idx];

    /* REX.B push r8..r15 (0x41 0x50..0x57) */
    if (rex == 0x41 && op >= 0x50 && op <= 0x57) {
        return idx + 1;
    }

    /* mov / test / xor / sub / add with ModRM */
    if (op == 0x89 || op == 0x8b || op == 0x85 || op == 0x31 || op == 0x33 || op == 0x29 || op == 0x01) {
        size_t ml = modrm_extra_len(p + idx + 1, max_left - idx - 1);
        return ml ? (idx + 1 + ml) : 0;
    }

    /* Group 1: sub/add r/m, imm8 (0x83) or imm32 (0x81) */
    if (op == 0x83 || op == 0x81) {
        size_t ml = modrm_extra_len(p + idx + 1, max_left - idx - 1);
        if (!ml) return 0;
        size_t imm = (op == 0x83) ? 1 : 4;
        return (idx + 1 + ml + imm <= max_left) ? (idx + 1 + ml + imm) : 0;
    }

    /* lea r64, [m]: safe only when mod != 0 || rm != 5 (handled by modrm_extra_len) */
    if (op == 0x8d) {
        size_t ml = modrm_extra_len(p + idx + 1, max_left - idx - 1);
        return ml ? (idx + 1 + ml) : 0;
    }

    return 0;
}

size_t x86_64_safe_prologue_len(const uint8_t *code, size_t min_bytes) {
    if (!code || min_bytes == 0 || min_bytes > 32) return 0;
    size_t off = 0;
    const size_t limit = 48;
    while (off < min_bytes) {
        size_t ilen = decode_one_x86_64_insn(code + off, limit - off);
        if (ilen == 0) return 0;
        off += ilen;
    }
    return off;
}

int inline_hook_install(void *target, void *replacement, void **orig_out, const char *name) {
    const uint8_t *code = (const uint8_t *)target;
    if (!code || !replacement || !orig_out) return -1;

    /* movabs rax, imm64 (10) + jmp rax (2) = 12 bytes */
    size_t copy_len = x86_64_safe_prologue_len(code, 12);
    if (copy_len < 12) {
        os_log_error(hook_log(), "inline_hook_install: unsupported prologue for %{public}s (%p)",
                     name ? name : "?", target);
        return -1;
    }

    uint8_t *tramp = (uint8_t *)mmap(NULL, 4096, PROT_READ | PROT_WRITE | PROT_EXEC,
                                     MAP_ANON | MAP_PRIVATE, -1, 0);
    if (tramp == MAP_FAILED) {
        os_log_error(hook_log(), "inline_hook_install: mmap failed for %{public}s", name ? name : "?");
        return -1;
    }

    memcpy(tramp, code, copy_len);
    /* jmp qword ptr [rip + 0] (zero registers/flags clobbered) */
    tramp[copy_len] = 0xff;
    tramp[copy_len + 1] = 0x25;
    tramp[copy_len + 2] = 0x00;
    tramp[copy_len + 3] = 0x00;
    tramp[copy_len + 4] = 0x00;
    tramp[copy_len + 5] = 0x00;
    uintptr_t ret_addr = (uintptr_t)(code + copy_len);
    memcpy(tramp + copy_len + 6, &ret_addr, sizeof(ret_addr));
    sys_icache_invalidate(tramp, copy_len + 14);
    *orig_out = tramp;

    uint8_t *fn = (uint8_t *)target;
    mach_vm_address_t page = (mach_vm_address_t)((uintptr_t)fn & ~(uintptr_t)0xfff);
    mach_vm_size_t prot_len = (((uintptr_t)fn & 0xfff) + 12 > 4096) ? 8192 : 4096;
    kern_return_t kr = mach_vm_protect(mach_task_self(), page, prot_len, FALSE,
                                       VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        os_log_error(hook_log(), "inline_hook_install: vm_protect rw failed (%d) for %{public}s",
                     (int)kr, name ? name : "?");
        munmap(tramp, 4096);
        *orig_out = NULL;
        return -1;
    }

    fn[0] = 0x48;
    fn[1] = 0xb8;
    uintptr_t dst = (uintptr_t)replacement;
    memcpy(fn + 2, &dst, sizeof(dst));
    fn[10] = 0xff;
    fn[11] = 0xe0;
    mach_vm_protect(mach_task_self(), page, prot_len, FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
    sys_icache_invalidate(fn, 12);

    os_log_info(hook_log(), "inline hooked %{public}s (stolen=%zuB)", name ? name : "?", copy_len);
    return 0;
}
