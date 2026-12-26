#import <Foundation/Foundation.h>

/// 执行 Objective-C block 并捕获 NSException，异常时返回非空错误描述字符串，正常返回 nil
FOUNDATION_EXPORT NSString * _Nullable ZHYRSRunGuarded(NSString * _Nonnull context,
                                                        void (^ _Nonnull body)(void) NS_NOESCAPE);
