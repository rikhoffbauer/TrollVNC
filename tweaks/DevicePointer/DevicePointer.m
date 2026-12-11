#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "TVNCPointerProtocol.h"
#include <notify.h>
#include <time.h>

@interface TVNCDevicePointerWindow : UIWindow
@end

@implementation TVNCDevicePointerWindow
- (BOOL)_isSystemWindow { return YES; }
- (BOOL)_canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeKeyWindow { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return nil; // Never steal touches or keyboard focus from the foreground app.
}
@end

static TVNCDevicePointerWindow *pointerWindow;
static UIView *pointerView;
static NSTimer *expiryTimer;
static int pointerToken = -1;
static bool showing = false;

static uint32_t nowSeconds(void) {
    struct timespec value = {0};
    clock_gettime(CLOCK_MONOTONIC, &value);
    return (uint32_t)value.tv_sec;
}

static void hidePointer(void) {
    pointerWindow.hidden = YES;
    showing = false;
    [expiryTimer invalidate];
    expiryTimer = nil;
}

static BOOL ensureWindow(void) {
    if (pointerWindow) return YES;
    UIScreen *screen = UIScreen.mainScreen;
    if (!screen) return NO;

    // A system window in SpringBoard, independent of the currently focused app.
    // Use fixed screen coordinates to share the exact same orientation mapping
    // as the daemon's touchscreen input.
    pointerWindow = [[TVNCDevicePointerWindow alloc] initWithFrame:screen.bounds];
    if (!pointerWindow) return NO;
    pointerWindow.windowLevel = UIWindowLevelAlert + 10;
    pointerWindow.backgroundColor = UIColor.clearColor;
    pointerWindow.userInteractionEnabled = NO;
    pointerWindow.hidden = YES;

    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.clearColor;
    controller.view.userInteractionEnabled = NO;
    pointerWindow.rootViewController = controller;

    pointerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 23, 23)];
    pointerView.userInteractionEnabled = NO;
    pointerView.layer.cornerRadius = 11.5;
    pointerView.layer.borderWidth = 2.0;
    pointerView.layer.borderColor = UIColor.whiteColor.CGColor;
    pointerView.layer.shadowColor = UIColor.blackColor.CGColor;
    pointerView.layer.shadowOpacity = 0.65;
    pointerView.layer.shadowRadius = 2.0;
    pointerView.layer.shadowOffset = CGSizeZero;
    [controller.view addSubview:pointerView];
    return YES;
}

static void updatePointer(void) {
    uint64_t raw = 0;
    if (pointerToken < 0 || notify_get_state(pointerToken, &raw) != NOTIFY_STATUS_OK) {
        hidePointer();
        return;
    }
    TVNCPointerState state = TVNCPointerDecode(raw, nowSeconds());
    if (!state.visible) {
        hidePointer();
        return;
    }
    if (!ensureWindow()) return;

    UIScreen *screen = pointerWindow.screen;
    pointerWindow.frame = screen.bounds;
    CGRect fixedBounds = screen.fixedCoordinateSpace.bounds;
    CGPoint fixedPoint = CGPointMake(CGRectGetMinX(fixedBounds) + state.x * CGRectGetWidth(fixedBounds),
                                     CGRectGetMinY(fixedBounds) + state.y * CGRectGetHeight(fixedBounds));
    CGPoint position = [pointerWindow convertPoint:fixedPoint fromCoordinateSpace:screen.fixedCoordinateSpace];
    CGPoint local = [pointerWindow.rootViewController.view convertPoint:position fromView:pointerWindow];

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    pointerView.center = local;
    pointerView.backgroundColor = state.pressed ? [UIColor colorWithWhite:1 alpha:0.80]
                                               : [UIColor colorWithWhite:0 alpha:0.35];
    pointerView.transform = state.pressed ? CGAffineTransformMakeScale(0.78, 0.78) : CGAffineTransformIdentity;
    pointerWindow.hidden = NO;
    [CATransaction commit];

    if (!showing) {
        showing = true;
        // Poll while visible only. Recalculate orientation and hide stale state
        // after a crash, lost connection, or inactivity.
        expiryTimer = [NSTimer timerWithTimeInterval:0.25 repeats:YES block:^(__unused NSTimer *timer) {
            updatePointer();
        }];
        [NSRunLoop.mainRunLoop addTimer:expiryTimer forMode:NSRunLoopCommonModes];
    }
}

static void startPointerListener(void) {
    if (pointerToken >= 0) return;
    int token = -1;
    if (notify_register_dispatch(TVNC_POINTER_NOTIFICATION, &token, dispatch_get_main_queue(),
                                 ^(__unused int receivedToken) { updatePointer(); }) != NOTIFY_STATUS_OK) return;
    pointerToken = token;
    updatePointer();
}

__attribute__((constructor)) static void TVNCDevicePointerInitialize(void) {
    @autoreleasepool {
        // The tweak is injected only into SpringBoard, but do not touch UIKit
        // until its main thread has initialized.
        dispatch_async(dispatch_get_main_queue(), ^{ startPointerListener(); });
    }
}
