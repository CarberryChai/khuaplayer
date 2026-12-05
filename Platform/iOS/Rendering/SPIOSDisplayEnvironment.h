#import <UIKit/UIKit.h>
#import "SPDisplayEnvironment.h"

NS_ASSUME_NONNULL_BEGIN

@interface SPIOSDisplayEnvironment : NSObject <SPDisplayEnvironment>
- (instancetype)initWithView:(UIView *)view;
@end

NS_ASSUME_NONNULL_END
