#ifndef SIDECAR_INLINE_HOOK_H
#define SIDECAR_INLINE_HOOK_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Computes a safe instruction-aligned copy length >= min_bytes (12 bytes for
 * movabs rax, addr; jmp rax) for an x86_64 function prologue.
 * Refuses PC-relative (RIP-relative ModRM), branches, calls, or unknown
 * instructions by returning 0.
 */
size_t x86_64_safe_prologue_len(const uint8_t *code, size_t min_bytes);

/*
 * Installs an inline hook at `target` forwarding to `replacement`, writing a
 * callable trampoline into `*orig_out`. Returns 0 on success, -1 on failure.
 */
int inline_hook_install(void *target, void *replacement, void **orig_out, const char *name);

#ifdef __cplusplus
}
#endif

#endif /* SIDECAR_INLINE_HOOK_H */
