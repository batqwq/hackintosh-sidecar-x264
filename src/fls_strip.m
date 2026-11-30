#import "fls_strip.h"

static BOOL token_matches_prefix(NSString *tok, NSString *prefix) {
    if ([tok isEqualToString:prefix]) return YES;
    NSString *withColon = [prefix stringByAppendingString:@":"];
    return [tok hasPrefix:withColon];
}

NSString *sidecar_strip_fls_tokens(NSString *fls) {
    if (!fls || fls.length == 0) return fls;

    BOOL trailingSemicolon = [fls hasSuffix:@";"];
    NSArray<NSString *> *parts = [fls componentsSeparatedByString:@";"];
    NSMutableArray<NSString *> *kept = [NSMutableArray arrayWithCapacity:parts.count];

    for (NSString *tok in parts) {
        if (tok.length == 0) continue;
        if (token_matches_prefix(tok, @"HTS") ||
            token_matches_prefix(tok, @"LTR") ||
            token_matches_prefix(tok, @"EOD") ||
            token_matches_prefix(tok, @"POS") ||
            token_matches_prefix(tok, @"POSE") ||
            token_matches_prefix(tok, @"RR")) {
            continue;
        }
        [kept addObject:tok];
    }

    if (kept.count == 0) return @"";
    NSString *joined = [kept componentsJoinedByString:@";"];
    return trailingSemicolon ? [joined stringByAppendingString:@";"] : joined;
}
