#ifndef WATCH_UNLOCK_BT_PATCH_H
#define WATCH_UNLOCK_BT_PATCH_H

#include <stddef.h>
#include <stdint.h>

/*
 * Scan bluetoothd __TEXT,__text for the ReadRemoteUsedFeaturesCB guard:
 *
 *   testb $0x1, %al
 *   je    LinkReady           ; <-- 0x74 -> 0xeb (jmp)
 *   movl  %ecx, %eax
 *   xorb  $0x1, %al
 *   andb  %dl, %al
 *   cmpb  $0x1, %al
 *   jne   +disp8
 *   cmpl  $0x1, 0x88(%rbx)
 *   je    LinkReady
 *   cmpb  $0x1, 0x99(%rbx)    ; PHYReady
 *   jne   WaitForPHY          ; LE_READY_WAIT_FOR_PHY
 *
 * Returns:
 *   0  on unique match (sets *out_je_offset and *out_already_patched)
 *  -1  if no match found
 *  -2  on invalid arguments or ambiguous (>1) matches
 */
int watch_unlock_find_le_ready_wait_patch(const uint8_t *code,
                                          size_t len,
                                          size_t *out_je_offset,
                                          int *out_already_patched);

#endif
