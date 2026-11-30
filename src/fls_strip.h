#ifndef SIDECAR_FLS_STRIP_H
#define SIDECAR_FLS_STRIP_H

#import <Foundation/Foundation.h>

/*
 * Strips VideoProcessing trailer-rewriter / tile / LTRP feature tokens from a
 * semicolon-delimited Feature List String (`HTS`, `LTR`, `EOD`, `POS`, `POSE`,
 * `RR`, and their `:value` forms), while keeping core tokens (`FLS`, `MS:-1`,
 * `LF:-1`, `CABAC`).
 */
NSString *sidecar_strip_fls_tokens(NSString *fls);

#endif /* SIDECAR_FLS_STRIP_H */
