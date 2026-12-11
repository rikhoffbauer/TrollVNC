#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "TVNCPointerProtocol.h"
#include <dlfcn.h>
#include <notify.h>
#include <time.h>

@interface UIWindow (TVNCPointerContext)
- (unsigned int)_contextId;
@end

@protocol TVNCPointerHosting <NSObject>
- (void)registerWindowWithContextID:(unsigned int)contextId atLevel:(double)level;
@optional
- (void)unregisterWindowWithContextID:(unsigned int)contextId;
@end

@interface TVNCDevicePointerWindow : UIWindow
@end

@implementation TVNCDevicePointerWindow
// UIKit asks the *class*, not the window instance, whether it is a system window.
+ (BOOL)_isSystemWindow { return YES; }
- (BOOL)_canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)_ignoresHitTest { return YES; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    (void)point; (void)event;
    return nil;
}
@end

// An explicitly registered system window must not also be managed by UIKit's
// window server. Keep the scene-managed variant as a compatibility fallback.
@interface TVNCExplicitPointerWindow : TVNCDevicePointerWindow
@end
@implementation TVNCExplicitPointerWindow
- (BOOL)_isWindowServerHostingManaged { return NO; }
@end

static const double pointerLevel = 10000010.0;
static TVNCDevicePointerWindow *pointerWindow;
static UIView *pointerView;
static id<TVNCPointerHosting> hostingController;
static unsigned int hostedContext;
static int pointerToken = -1;
static int statusToken = -1;
static BOOL explicitHosting = NO;
static BOOL hostingUnavailable = NO;
static unsigned int hostingAttempts;
static uint32_t statusFlags;
static NSTimer *pollTimer;

static uint32_t nowSeconds(void) {
    struct timespec value = {0};
    clock_gettime(CLOCK_MONOTONIC, &value);
    return (uint32_t)value.tv_sec;
}

static void publishStatus(void) {
    if (statusToken < 0 &&
        notify_register_check(TVNC_POINTER_STATUS_NOTIFICATION, &statusToken) != NOTIFY_STATUS_OK) {
        statusToken = -1;
        return;
    }
    notify_set_state(statusToken, TVNCPointerStatusEncode(statusFlags, nowSeconds()));
}

static UIWindowScene *findSpringBoardScene(void) {
    UIWindowScene *candidate = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState == UISceneActivationStateUnattached) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.screen != UIScreen.mainScreen) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) return windowScene;
        if (!candidate || scene.activationState == UISceneActivationStateForegroundInactive)
            candidate = windowScene;
    }
    return candidate;
}

static void destroyWindow(void) {
    pointerWindow.hidden = YES;
    if (hostedContext && [hostingController respondsToSelector:@selector(unregisterWindowWithContextID:)]) {
        @try {
            [hostingController unregisterWindowWithContextID:hostedContext];
        } @catch (__unused NSException *exception) {}
    }
    hostedContext = 0;
    hostingController = nil;
    pointerView = nil;
    pointerWindow = nil;
    hostingAttempts = 0;
    statusFlags &= ~(TVNC_POINTER_STATUS_WINDOW | TVNC_POINTER_STATUS_SCENE |
                     TVNC_POINTER_STATUS_HOSTED | TVNC_POINTER_STATUS_VISIBLE);
}

static void hidePointer(void) {
    pointerWindow.hidden = YES;
    statusFlags &= ~TVNC_POINTER_STATUS_VISIBLE;
    publishStatus();
}

static BOOL ensureWindow(void) {
    if (pointerWindow) return YES;
    UIScreen *screen = UIScreen.mainScreen;
    if (!screen || !UIApplication.sharedApplication) return NO;

    if (!hostingUnavailable) {
        // This is the system accessibility window-hosting interface used for
        // global UIKit overlays, not a cursor drawn into a VNC framebuffer.
        dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices",
               RTLD_LAZY | RTLD_LOCAL);
        Class cls = NSClassFromString(@"SBSAccessibilityWindowHostingController");
        if ([cls instancesRespondToSelector:@selector(registerWindowWithContextID:atLevel:)]) {
            @try {
                hostingController = [[cls alloc] init];
            } @catch (__unused NSException *exception) {
                hostingController = nil;
            }
        }
        hostingUnavailable = hostingController == nil;
    }

    UIWindowScene *scene = findSpringBoardScene();
    explicitHosting = hostingController != nil && !hostingUnavailable;
    Class windowClass = explicitHosting ? TVNCExplicitPointerWindow.class : TVNCDevicePointerWindow.class;
    if (scene) {
        pointerWindow = [[windowClass alloc] initWithWindowScene:scene];
        statusFlags |= TVNC_POINTER_STATUS_SCENE;
    } else {
        pointerWindow = [[windowClass alloc] initWithFrame:screen.bounds];
    }
    if (!pointerWindow) return NO;

    pointerWindow.frame = scene ? scene.coordinateSpace.bounds : screen.bounds;
    pointerWindow.windowLevel = pointerLevel;
    pointerWindow.backgroundColor = UIColor.clearColor;
    pointerWindow.opaque = NO;
    pointerWindow.userInteractionEnabled = NO;
    pointerWindow.accessibilityElementsHidden = YES;
    pointerWindow.hidden = YES;

    UIViewController *controller = [UIViewController new];
    controller.view.backgroundColor = UIColor.clearColor;
    controller.view.opaque = NO;
    controller.view.userInteractionEnabled = NO;
    controller.view.accessibilityElementsHidden = YES;
    pointerWindow.rootViewController = controller;

    pointerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 26, 26)];
    pointerView.userInteractionEnabled = NO;
    pointerView.layer.cornerRadius = 13;
    pointerView.layer.borderWidth = 2.5;
    pointerView.layer.borderColor = UIColor.whiteColor.CGColor;
    pointerView.layer.shadowColor = UIColor.blackColor.CGColor;
    pointerView.layer.shadowOpacity = 0.9;
    pointerView.layer.shadowRadius = 2.0;
    pointerView.layer.shadowOffset = CGSizeZero;
    [controller.view addSubview:pointerView];

    statusFlags |= TVNC_POINTER_STATUS_WINDOW;
    return YES;
}

static BOOL registerDisplayContext(void) {
    if (!explicitHosting) return YES;
    if (![pointerWindow respondsToSelector:@selector(_contextId)]) return NO;

    unsigned int context = [pointerWindow _contextId];
    if (!context) return NO;
    if (context == hostedContext) return YES;

    @try {
        if (hostedContext && [hostingController respondsToSelector:@selector(unregisterWindowWithContextID:)])
            [hostingController unregisterWindowWithContextID:hostedContext];
        [hostingController registerWindowWithContextID:context atLevel:pointerLevel];
        hostedContext = context;
        statusFlags |= TVNC_POINTER_STATUS_HOSTED;
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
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

    @try {
        if (!ensureWindow()) {
            statusFlags |= TVNC_POINTER_STATUS_ERROR;
            publishStatus();
            return;
        }

        UIScreen *screen = pointerWindow.screen ?: UIScreen.mainScreen;
        UIWindowScene *scene = pointerWindow.windowScene;
        pointerWindow.frame = scene ? scene.coordinateSpace.bounds : screen.bounds;
        UIView *rootView = pointerWindow.rootViewController.view;
        [rootView layoutIfNeeded];
        CGRect fixedBounds = screen.fixedCoordinateSpace.bounds;
        CGPoint fixedPoint = CGPointMake(CGRectGetMinX(fixedBounds) + state.x * MAX(0, CGRectGetWidth(fixedBounds) - 1),
                                         CGRectGetMinY(fixedBounds) + state.y * MAX(0, CGRectGetHeight(fixedBounds) - 1));
        CGPoint position = [pointerWindow convertPoint:fixedPoint fromCoordinateSpace:screen.fixedCoordinateSpace];
        CGPoint local = [rootView convertPoint:position fromView:pointerWindow];

        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        pointerView.center = local;
        pointerView.backgroundColor = state.pressed ? [UIColor colorWithWhite:1 alpha:0.9]
                                                   : [UIColor colorWithWhite:0 alpha:0.55];
        pointerView.transform = state.pressed ? CGAffineTransformMakeScale(0.78, 0.78) : CGAffineTransformIdentity;
        // Never call makeKeyAndVisible: this overlay must not steal focus.
        pointerWindow.hidden = NO;
        [CATransaction commit];
        [CATransaction flush];

        if (!registerDisplayContext()) {
            // Context creation can lag behind visibility. Retry briefly before
            // falling back to an ordinary scene-managed system window.
            if (++hostingAttempts >= 4) {
                NSLog(@"TrollVNCDevicePointer: hosting context unavailable; trying scene-managed overlay");
                destroyWindow();
                hostingUnavailable = YES;
                statusFlags |= TVNC_POINTER_STATUS_FALLBACK;
            }
            statusFlags |= TVNC_POINTER_STATUS_ERROR;
            publishStatus();
            return;
        }
        hostingAttempts = 0;
        statusFlags &= ~TVNC_POINTER_STATUS_ERROR;
        statusFlags |= TVNC_POINTER_STATUS_VISIBLE;
        publishStatus();
    } @catch (NSException *exception) {
        NSLog(@"TrollVNCDevicePointer: overlay error: %@", exception.name);
        destroyWindow();
        hostingUnavailable = YES;
        statusFlags |= TVNC_POINTER_STATUS_ERROR | TVNC_POINTER_STATUS_FALLBACK;
        publishStatus();
    }
}

static void startPointerListener(void) {
    if (pointerToken < 0) {
        int token = -1;
        if (notify_register_dispatch(TVNC_POINTER_NOTIFICATION, &token, dispatch_get_main_queue(),
                                     ^(__unused int receivedToken) { updatePointer(); }) == NOTIFY_STATUS_OK) {
            pointerToken = token;
            statusFlags |= TVNC_POINTER_STATUS_LISTENING;
            NSLog(@"TrollVNCDevicePointer: SpringBoard pointer listener ready");
        }
    }
    updatePointer();
}

__attribute__((constructor)) static void TVNCDevicePointerInitialize(void) {
    @autoreleasepool {
        // Poll as a fallback to notifications, including when hidden. This also
        // provides a heartbeat showing that ElleKit actually loaded the tweak.
        dispatch_async(dispatch_get_main_queue(), ^{
            startPointerListener();
            pollTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *timer) {
                startPointerListener();
            }];
            [NSRunLoop.mainRunLoop addTimer:pollTimer forMode:NSRunLoopCommonModes];
        });
    }
}
