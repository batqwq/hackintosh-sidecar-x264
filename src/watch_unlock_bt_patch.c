#include "watch_unlock_bt_patch.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <os/log.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum { WATCH_UNLOCK_PAT_LEN = 32 };

static int match_le_ready_wait_at(const uint8_t *p, int *already_patched) {
    /* a8 01 [74|eb] ?? 89 c8 34 01 20 d0 3c 01 75 ?? */
    if (p[0] != 0xa8 || p[1] != 0x01)
        return 0;
    if (p[2] == 0x74)
        *already_patched = 0;
    else if (p[2] == 0xeb)
        *already_patched = 1;
    else
        return 0;

    if (p[4] != 0x89 || p[5] != 0xc8 ||
        p[6] != 0x34 || p[7] != 0x01 ||
        p[8] != 0x20 || p[9] != 0xd0 ||
        p[10] != 0x3c || p[11] != 0x01 ||
        p[12] != 0x75)
        return 0;

    /* 83 bb 88 00 00 00 01 74 ?? */
    if (p[14] != 0x83 || p[15] != 0xbb ||
        p[16] != 0x88 || p[17] != 0x00 || p[18] != 0x00 || p[19] != 0x00 ||
        p[20] != 0x01 || p[21] != 0x74)
        return 0;

    /* 80 bb 99 00 00 00 01 0f 85 */
    if (p[23] != 0x80 || p[24] != 0xbb ||
        p[25] != 0x99 || p[26] != 0x00 || p[27] != 0x00 || p[28] != 0x00 ||
        p[29] != 0x01 || p[30] != 0x0f || p[31] != 0x85)
        return 0;

    return 1;
}

int watch_unlock_find_le_ready_wait_patch(const uint8_t *code,
                                          size_t len,
                                          size_t *out_je_offset,
                                          int *out_already_patched) {
    if (!code || !out_je_offset || !out_already_patched || len < WATCH_UNLOCK_PAT_LEN)
        return -2;

    size_t matches = 0;
    size_t found_off = 0;
    int found_patched = 0;

    for (size_t i = 0; i <= len - WATCH_UNLOCK_PAT_LEN; i++) {
        int patched = 0;
        if (match_le_ready_wait_at(code + i, &patched)) {
            if (matches == 0) {
                found_off = i + 2;
                found_patched = patched;
            }
            matches++;
            if (matches > 1)
                return -2;
        }
    }

    if (matches == 0)
        return -1;

    *out_je_offset = found_off;
    *out_already_patched = found_patched;
    return 0;
}

static int find_bluetoothd_text_section(const struct mach_header_64 **out_mh,
                                        const uint8_t **out_text,
                                        size_t *out_size) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const struct mach_header_64 *mh =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        const char *name = _dyld_get_image_name(i);
        if (!mh || mh->magic != MH_MAGIC_64 || mh->filetype != MH_EXECUTE || !name)
            continue;
        size_t nlen = strlen(name);
        if (nlen < 11 || strcmp(name + nlen - 11, "/bluetoothd") != 0)
            continue;

        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const uint8_t *ptr = (const uint8_t *)(mh + 1);
        for (uint32_t cmd_i = 0; cmd_i < mh->ncmds; cmd_i++) {
            const struct load_command *lc = (const struct load_command *)ptr;
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)ptr;
                if (strcmp(seg->segname, "__TEXT") == 0) {
                    const struct section_64 *sects = (const struct section_64 *)(seg + 1);
                    for (uint32_t s_i = 0; s_i < seg->nsects; s_i++) {
                        if (strcmp(sects[s_i].sectname, "__text") == 0) {
                            *out_mh = mh;
                            *out_text = (const uint8_t *)(uintptr_t)(sects[s_i].addr + (uint64_t)slide);
                            *out_size = (size_t)sects[s_i].size;
                            return 0;
                        }
                    }
                }
            }
            ptr += lc->cmdsize;
        }
    }
    return -1;
}

__attribute__((constructor))
static void watch_unlock_bt_patch_init(void) {
    const struct mach_header_64 *mh = NULL;
    const uint8_t *text = NULL;
    size_t text_size = 0;

    if (find_bluetoothd_text_section(&mh, &text, &text_size) != 0)
        return;

    os_log_t log = os_log_create("com.sidecar-x264.watch-unlock", "bt-patch");

    const char *chain = getenv("WATCH_UNLOCK_CHAIN_DYLIB");
    if (chain && chain[0] != '\0') {
        void *h = dlopen(chain, RTLD_NOW | RTLD_GLOBAL);
        if (h) {
            os_log(log, "Chained dylib loaded: %{public}s", chain);
        } else {
            const char *err = dlerror();
            os_log_error(log, "Failed to dlopen chain dylib %{public}s: %{public}s",
                         chain, err ? err : "unknown");
        }
    }

    size_t je_off = 0;
    int already = 0;
    int rc = watch_unlock_find_le_ready_wait_patch(text, text_size, &je_off, &already);
    if (rc != 0) {
        os_log_error(log, "Pattern lookup failed (rc=%d, text_size=%zu)", rc, text_size);
        return;
    }

    if (already) {
        os_log(log, "LE_READY_WAIT_FOR_PHY bypass already applied at offset 0x%zx", je_off);
        return;
    }

    uintptr_t patch_addr = (uintptr_t)(text + je_off);
    long ps = sysconf(_SC_PAGESIZE);
    if (ps <= 0)
        ps = 4096;
    uintptr_t page = patch_addr & ~((uintptr_t)ps - 1);

    kern_return_t kr = mach_vm_protect(
        mach_task_self(),
        (mach_vm_address_t)page,
        (mach_vm_size_t)ps,
        FALSE,
        VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
    if (kr != KERN_SUCCESS) {
        os_log_error(log, "mach_vm_protect RW failed kr=0x%x at %p", kr, (void *)patch_addr);
        return;
    }

    uint8_t new_opcode = 0xeb;
    kr = mach_vm_write(
        mach_task_self(),
        (mach_vm_address_t)patch_addr,
        (vm_offset_t)&new_opcode,
        1);
    if (kr != KERN_SUCCESS) {
        os_log_error(log, "mach_vm_write failed kr=0x%x at %p", kr, (void *)patch_addr);
        (void)mach_vm_protect(mach_task_self(), (mach_vm_address_t)page, (mach_vm_size_t)ps,
                              FALSE, VM_PROT_READ | VM_PROT_EXECUTE);
        return;
    }

    kr = mach_vm_protect(
        mach_task_self(),
        (mach_vm_address_t)page,
        (mach_vm_size_t)ps,
        FALSE,
        VM_PROT_READ | VM_PROT_EXECUTE);
    if (kr != KERN_SUCCESS) {
        os_log_error(log, "mach_vm_protect RX failed kr=0x%x at %p", kr, (void *)patch_addr);
    }

    __builtin___clear_cache((char *)patch_addr, (char *)(patch_addr + 1));
    os_log(log, "Applied LE_READY_WAIT_FOR_PHY bypass (0x74 -> 0x%02x) at __text+0x%zx (pid=%d)",
           *(const uint8_t *)patch_addr, je_off, getpid());
}
