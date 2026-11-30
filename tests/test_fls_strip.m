#import "fls_strip.h"
#import <assert.h>
#import <stdio.h>

int main(void) {
    @autoreleasepool {
        /* 1. Standard Sidecar FLS with trailing semicolon */
        NSString *in1 = @"FLS;MS:-1;LF:-1;CABAC;HTS:1;LTR;POS:0;POSE:0;EOD:1;RR:3;";
        NSString *out1 = sidecar_strip_fls_tokens(in1);
        assert([out1 isEqualToString:@"FLS;MS:-1;LF:-1;CABAC;"]);

        /* 2. NegotiationDetails order without trailing semicolon */
        NSString *in2 = @"MS:-1;LF:-1;CABAC;FLS;EOD:1;POS:0;RR:3;HTS";
        NSString *out2 = sidecar_strip_fls_tokens(in2);
        assert([out2 isEqualToString:@"MS:-1;LF:-1;CABAC;FLS"]);

        /* 3. Bare tokens without :value */
        NSString *in3 = @"FLS;HTS;LTR;EOD;POS;POSE;RR;CABAC";
        NSString *out3 = sidecar_strip_fls_tokens(in3);
        assert([out3 isEqualToString:@"FLS;CABAC"]);

        /* 4. Do not strip unrelated tokens that happen to contain substrings */
        NSString *in4 = @"FLS;POSEX:1;RRX:2;CABAC";
        NSString *out4 = sidecar_strip_fls_tokens(in4);
        assert([out4 isEqualToString:@"FLS;POSEX:1;RRX:2;CABAC"]);

        /* 5. Empty and nil safety */
        assert([sidecar_strip_fls_tokens(@"") isEqualToString:@""]);
        assert(sidecar_strip_fls_tokens(nil) == nil);
    }
    printf("PASS test_fls_strip (5/5)\n");
    return 0;
}
