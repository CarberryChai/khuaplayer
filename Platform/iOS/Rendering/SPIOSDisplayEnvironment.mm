#import "SPIOSDisplayEnvironment.h"

@implementation SPIOSDisplayEnvironment {
    __weak UIView *_view;
}

- (instancetype)initWithView:(UIView *)view {
    self = [super init];
    if (self) {
        _view = view;
    }
    return self;
}

- (nullable UIScreen *)resolvedScreen {
    UIView *view = _view;
    UIScreen *scr = view.window.windowScene.screen;
    if (scr) return scr;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive && ws.screen) {
                return ws.screen;
            }
        }
    }
    return nil;
}

- (double)maximumFramesPerSecond {
    UIScreen *scr = [self resolvedScreen];
    return (scr && scr.maximumFramesPerSecond > 0)
               ? (double)scr.maximumFramesPerSecond : 60.0;
}

- (CGFloat)currentEDRHeadroom {
    UIScreen *scr = [self resolvedScreen];
    return scr ? scr.currentEDRHeadroom : 0.0;
}

- (CGFloat)potentialEDRHeadroom {
    UIScreen *scr = [self resolvedScreen];
    return scr ? scr.potentialEDRHeadroom : 1.0;
}

- (CGSize)viewportPixelSize {
    UIView *view = _view;
    if (!view) return CGSizeZero;
    CGFloat scale = view.contentScaleFactor;
    if (scale <= 0.0) {
        UIScreen *scr = [self resolvedScreen];
        scale = scr ? scr.scale : 2.0;
    }
    return CGSizeMake(view.bounds.size.width * scale,
                      view.bounds.size.height * scale);
}

- (nullable CADisplayLink *)makeDisplayLinkWithTarget:(id)target selector:(SEL)selector {
    return [CADisplayLink displayLinkWithTarget:target selector:selector];
}

@end
