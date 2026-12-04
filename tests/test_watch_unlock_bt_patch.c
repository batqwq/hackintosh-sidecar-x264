#include "watch_unlock_bt_patch.h"

#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

int main(void) {
    /* Exact ReadRemoteUsedFeaturesCB machine-code snippet (macOS 26.7.2 x86_64) */
    static const uint8_t sample_snippet[] = {
        0x90, 0x90, 0x90, 0x90,
        0x8b, 0x4d, 0xb8,                         /* movl -0x48(%rbp), %ecx */
        0x89, 0xc8,                               /* movl %ecx, %eax */
        0x8a, 0x55, 0xbf,                         /* movb -0x41(%rbp), %dl */
        0x08, 0xd0,                               /* orb  %dl, %al */
        0xa8, 0x01,                               /* testb $0x1, %al */
        0x74, 0x7d,                               /* je   LinkReady */
        0x89, 0xc8,                               /* movl %ecx, %eax */
        0x34, 0x01,                               /* xorb $0x1, %al */
        0x20, 0xd0,                               /* andb %dl, %al */
        0x3c, 0x01,                               /* cmpb $0x1, %al */
        0x75, 0x09,                               /* jne  +9 */
        0x83, 0xbb, 0x88, 0x00, 0x00, 0x00, 0x01, /* cmpl $1, 0x88(%rbx) */
        0x74, 0x6a,                               /* je   LinkReady */
        0x80, 0xbb, 0x99, 0x00, 0x00, 0x00, 0x01, /* cmpb $1, 0x99(%rbx) */
        0x0f, 0x85, 0x86, 0x00, 0x00, 0x00,       /* jne  WaitForPHY */
        0xc3
    };

    /* 1. Unique stock 0x74 match */
    size_t je_off = 0;
    int patched = -1;
    assert(watch_unlock_find_le_ready_wait_patch(sample_snippet, sizeof(sample_snippet),
                                                 &je_off, &patched) == 0);
    assert(je_off == 16);
    assert(patched == 0);
    assert(sample_snippet[je_off] == 0x74);

    /* 2. Unique already-patched 0xeb match */
    uint8_t patched_buf[sizeof(sample_snippet)];
    memcpy(patched_buf, sample_snippet, sizeof(sample_snippet));
    patched_buf[je_off] = 0xeb;
    assert(watch_unlock_find_le_ready_wait_patch(patched_buf, sizeof(patched_buf),
                                                 &je_off, &patched) == 0);
    assert(je_off == 16);
    assert(patched == 1);

    /* 3. Non-matching buffer returns -1 */
    uint8_t nomatch[sizeof(sample_snippet)];
    memcpy(nomatch, sample_snippet, sizeof(sample_snippet));
    nomatch[je_off + 23] = 0x00; /* break 0x99 offset check */
    assert(watch_unlock_find_le_ready_wait_patch(nomatch, sizeof(nomatch),
                                                 &je_off, &patched) == -1);

    /* 4. Ambiguous (>1 match) buffer returns -2 */
    uint8_t dup[sizeof(sample_snippet) * 2];
    memcpy(dup, sample_snippet, sizeof(sample_snippet));
    memcpy(dup + sizeof(sample_snippet), sample_snippet, sizeof(sample_snippet));
    assert(watch_unlock_find_le_ready_wait_patch(dup, sizeof(dup),
                                                 &je_off, &patched) == -2);

    /* 5. Invalid/short arguments return -2 */
    assert(watch_unlock_find_le_ready_wait_patch(NULL, 64, &je_off, &patched) == -2);
    assert(watch_unlock_find_le_ready_wait_patch(sample_snippet, 16, &je_off, &patched) == -2);

    printf("PASS test_watch_unlock_bt_patch (5/5)\n");
    return 0;
}
