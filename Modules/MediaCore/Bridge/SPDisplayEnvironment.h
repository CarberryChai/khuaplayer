#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>

NS_ASSUME_NONNULL_BEGIN

// Platform display adapter injected into SPPlayerCore so media playback does
// not depend directly on AppKit (NSView/NSScreen) or UIKit (UIView/UIScreen).
@protocol SPDisplayEnvironment <NSObject>
@property (nonatomic, readonly) double maximumFramesPerSecond;
@property (nonatomic, readonly) CGFloat currentEDRHeadroom;
@property (nonatomic, readonly) CGFloat potentialEDRHeadroom;
@property (nonatomic, readonly) CGSize viewportPixelSize;
- (nullable CADisplayLink *)makeDisplayLinkWithTarget:(id)target selector:(SEL)selector;
@end

NS_ASSUME_NONNULL_END
