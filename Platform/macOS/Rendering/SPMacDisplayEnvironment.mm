#import "SPMacDisplayEnvironment.h"
#import <CoreGraphics/CoreGraphics.h>

@implementation SPMacDisplayEnvironment {
    __weak NSView *_view;
}

- (instancetype)initWithView:(NSView *)view {
    self = [super init];
    if (self) {
        _view = view;
    }
    return self;
}

- (double)maximumFramesPerSecond {
    NSView *view = _view;
    NSScreen *scr = view.window.screen ?: NSScreen.mainScreen;
    double panelMax = (scr && scr.maximumFramesPerSecond > 0)
                          ? (double)scr.maximumFramesPerSecond : 60.0;
    NSNumber *screenNumber = scr.deviceDescription[@"NSScreenNumber"];
    if (screenNumber) {
        CGDirectDisplayID displayID = (CGDirectDisplayID)screenNumber.unsignedIntValue;
        CGDisplayModeRef displayMode = CGDisplayCopyDisplayMode(displayID);
        if (displayMode) {
            double modeHz = CGDisplayModeGetRefreshRate(displayMode);
            CGDisplayModeRelease(displayMode);
            if (modeHz > 1.0 && modeHz < panelMax) panelMax = modeHz;
        }
    }
    return panelMax;
}

- (CGFloat)currentEDRHeadroom {
    NSView *view = _view;
    NSScreen *scr = view.window.screen ?: NSScreen.mainScreen;
    return scr ? scr.maximumExtendedDynamicRangeColorComponentValue : 0.0;
}

- (CGFloat)potentialEDRHeadroom {
    NSView *view = _view;
    NSScreen *scr = view.window.screen ?: NSScreen.mainScreen;
    return scr ? scr.maximumPotentialExtendedDynamicRangeColorComponentValue : 1.0;
}

- (CGSize)viewportPixelSize {
    NSView *view = _view;
    if (!view) return CGSizeZero;
    CGFloat scale = view.window ? view.window.backingScaleFactor : 2.0;
    return CGSizeMake(view.bounds.size.width * scale,
                      view.bounds.size.height * scale);
}

- (nullable CADisplayLink *)makeDisplayLinkWithTarget:(id)target selector:(SEL)selector {
    NSView *view = _view;
    return view ? [view displayLinkWithTarget:target selector:selector] : nil;
}

@end
