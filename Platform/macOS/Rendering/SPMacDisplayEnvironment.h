#import <AppKit/AppKit.h>
#import "SPDisplayEnvironment.h"

NS_ASSUME_NONNULL_BEGIN

@interface SPMacDisplayEnvironment : NSObject <SPDisplayEnvironment>
- (instancetype)initWithView:(NSView *)view;
@end

NS_ASSUME_NONNULL_END
