#import "BridgingHeader.h"

NSString * _Nullable ZHYRSRunGuarded(NSString * _Nonnull context,
                                     void (^ _Nonnull body)(void) NS_NOESCAPE) {
    @try {
        body();
        return nil;
    } @catch (NSException *exception) {
        NSString *reason = exception.reason ?: @"未知系统异常";
        return [NSString stringWithFormat:@"%@（%@）", context, reason];
    } @catch (...) {
        return [NSString stringWithFormat:@"%@（未知底层异常）", context];
    }
}
