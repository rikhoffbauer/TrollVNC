#import "TVNCDevicePointer.h"
#import "TVNCPointerProtocol.h"
#import "Logging.h"
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#include <dlfcn.h>
#include <mutex>
#include <notify.h>
#include <time.h>

namespace {
std::mutex pointerMutex;
const void *pointerOwner = nullptr;
int notificationToken = -1;
bool overlayVisible = false;
bool overlayPressed = false;
double overlayX = 0, overlayY = 0;
uint32_t overlayStartedAt = 0;
int statusToken = -1;
uint32_t lastRendererStatus = UINT32_MAX;
bool warnedMissingRenderer = false;
bool warnedPublishFailure = false;
dispatch_source_t heartbeat = nil;
bool nativeFailed = false;
unsigned previousMask = 0;
double lastX = 0, lastY = 0;
CFTypeRef virtualMouse = nullptr;
using CreateMouse = CFTypeRef (*)(CFAllocatorRef, CFDictionaryRef);
using HandleReport = int32_t (*)(CFTypeRef, uint8_t *, CFIndex);
HandleReport handleReport = nullptr;

uint32_t nowSeconds() {
    struct timespec value = {};
    clock_gettime(CLOCK_MONOTONIC, &value);
    return (uint32_t)value.tv_sec;
}

void sendOverlayState() {
#if !TARGET_OS_SIMULATOR && !defined(THEBOOTSTRAP)
    uint32_t result = NOTIFY_STATUS_OK;
    if (notificationToken < 0) {
        result = notify_register_check(TVNC_POINTER_NOTIFICATION, &notificationToken);
        if (result != NOTIFY_STATUS_OK) notificationToken = -1;
    }
    if (notificationToken >= 0) {
        const uint64_t state = TVNCPointerEncode(overlayX, overlayY, overlayVisible, overlayPressed, nowSeconds());
        result = notify_set_state(notificationToken, state);
        if (result == NOTIFY_STATUS_OK)
            result = notify_post(TVNC_POINTER_NOTIFICATION);
    }
    if (result != NOTIFY_STATUS_OK && !warnedPublishFailure) {
        TVLog(@"Device pointer: notification publication failed (%u)", result);
        warnedPublishFailure = true;
    } else if (result == NOTIFY_STATUS_OK) {
        warnedPublishFailure = false;
    }
#endif
}

void checkRendererStatus() {
#if !TARGET_OS_SIMULATOR && !defined(THEBOOTSTRAP)
    if (statusToken < 0 &&
        notify_register_check(TVNC_POINTER_STATUS_NOTIFICATION, &statusToken) != NOTIFY_STATUS_OK) {
        statusToken = -1;
    }
    uint64_t state = 0;
    const bool ready = statusToken >= 0 && notify_get_state(statusToken, &state) == NOTIFY_STATUS_OK &&
                       TVNCPointerStatusIsFresh(state, nowSeconds()) &&
                       (TVNCPointerStatusFlags(state) & TVNC_POINTER_STATUS_LISTENING);
    if (!ready) {
        if (!warnedMissingRenderer && (uint32_t)(nowSeconds() - overlayStartedAt) >= 4) {
            TVLog(@"Device pointer: no SpringBoard renderer heartbeat; respring and check ElleKit/Choicy injection");
            warnedMissingRenderer = true;
            lastRendererStatus = UINT32_MAX;
        }
        return;
    }
    warnedMissingRenderer = false;
    const uint32_t flags = TVNCPointerStatusFlags(state);
    if (flags != lastRendererStatus) {
        TVLog(@"Device pointer: renderer listener=%d window=%d scene=%d hosted=%d visible=%d error=%d fallback=%d",
              !!(flags & TVNC_POINTER_STATUS_LISTENING), !!(flags & TVNC_POINTER_STATUS_WINDOW),
              !!(flags & TVNC_POINTER_STATUS_SCENE), !!(flags & TVNC_POINTER_STATUS_HOSTED),
              !!(flags & TVNC_POINTER_STATUS_VISIBLE), !!(flags & TVNC_POINTER_STATUS_ERROR),
              !!(flags & TVNC_POINTER_STATUS_FALLBACK));
        lastRendererStatus = flags;
    }
#endif
}

void startHeartbeat() {
#if !TARGET_OS_SIMULATOR && !defined(THEBOOTSTRAP)
    if (heartbeat) return;
    heartbeat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    if (!heartbeat) return;
    dispatch_source_set_timer(heartbeat, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(heartbeat, ^{
        std::lock_guard<std::mutex> lock(pointerMutex);
        if (pointerOwner && overlayVisible) {
            sendOverlayState();
            checkRendererStatus();
        }
    });
    dispatch_resume(heartbeat);
#endif
}

void publishOverlay(double x, double y, bool visible, bool pressed) {
#if !TARGET_OS_SIMULATOR && !defined(THEBOOTSTRAP)
    if (!visible && !overlayVisible) return;
    if (visible && !overlayVisible) {
        overlayStartedAt = nowSeconds();
        lastRendererStatus = UINT32_MAX;
        warnedMissingRenderer = false;
    }
    overlayX = x;
    overlayY = y;
    overlayVisible = visible;
    overlayPressed = pressed;
    sendOverlayState();
    if (visible) startHeartbeat();
#else
    (void)x; (void)y; (void)visible; (void)pressed;
#endif
}

bool createVirtualMouse() {
#if TARGET_OS_SIMULATOR
    return false;
#else
    if (virtualMouse) return true;
    static const uint8_t descriptor[] = {
        0x05,0x01, 0x09,0x02, 0xA1,0x01, // Generic Desktop / Mouse
        0x09,0x01, 0xA1,0x00,             // Pointer physical collection
        0x05,0x09, 0x19,0x01, 0x29,0x03, // Three buttons
        0x15,0x00, 0x25,0x01, 0x75,0x01, 0x95,0x03, 0x81,0x02,
        0x75,0x05, 0x95,0x01, 0x81,0x03, // Padding
        0x05,0x01, 0x09,0x30, 0x09,0x31, // Absolute X/Y
        0x15,0x00, 0x26,0xFF,0x7F, 0x75,0x10, 0x95,0x02, 0x81,0x02,
        0x09,0x38, 0x15,0x81, 0x25,0x7F, 0x75,0x08, 0x95,0x01, 0x81,0x06,
        0x05,0x0C, 0x0A,0x38,0x02,       // Consumer AC Pan
        0x15,0x81, 0x25,0x7F, 0x75,0x08, 0x95,0x01, 0x81,0x06,
        0xC0,0xC0
    };
    // These private functions are not exported by every iOS SDK or OS.
    // Resolve them dynamically so unsupported devices retain touch input.
    static void *framework = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit",
                                    RTLD_LAZY | RTLD_LOCAL);
    if (!framework) { TVLog(@"Device pointer: IOKit unavailable"); return false; }
    auto create = reinterpret_cast<CreateMouse>(dlsym(framework, "IOHIDUserDeviceCreate"));
    handleReport = reinterpret_cast<HandleReport>(dlsym(framework, "IOHIDUserDeviceHandleReport"));
    if (!create || !handleReport) { TVLog(@"Device pointer: virtual HID functions unavailable"); return false; }
    NSDictionary *properties = @{
        @"ReportDescriptor": [NSData dataWithBytes:descriptor length:sizeof(descriptor)],
        @"Product": @"TrollVNC Remote Mouse",
        @"Manufacturer": @"TrollVNC",
        @"VendorID": @0x1209, @"ProductID": @0x0001,
        @"PrimaryUsagePage": @1, @"PrimaryUsage": @2,
        @"Transport": @"Virtual"
    };
    virtualMouse = create(kCFAllocatorDefault, (__bridge CFDictionaryRef)properties);
    if (virtualMouse) TVLog(@"Device pointer: virtual HID mouse created");
    else TVLog(@"Device pointer: IOHIDUserDeviceCreate returned NULL on this device");
    return virtualMouse != nullptr;
#endif
}

void closeVirtualMouse() {
    if (virtualMouse) {
        if (handleReport) {
            uint8_t report[7];
            TVNCEncodeMouseReport(report, lastX, lastY, 0, 0, false);
            handleReport(virtualMouse, report, sizeof(report));
        }
        CFRelease(virtualMouse);
        virtualMouse = nullptr;
    }
    previousMask = 0;
}

void resetOwner() {
    closeVirtualMouse();
    publishOverlay(0, 0, false, false);
    nativeFailed = false;
    pointerOwner = nullptr;
}
} // namespace

bool TVNCDevicePointerUpdate(const void *owner, CGPoint devicePoint, CGSize deviceSize,
                             CGPoint viewerPoint, CGSize viewerSize, unsigned mask,
                             bool overlay, bool nativeMouse, bool invertScroll) {
    if (!owner || (!overlay && !nativeMouse)) return false;
    std::lock_guard<std::mutex> lock(pointerMutex);
    if (pointerOwner != owner) {
        resetOwner();
        pointerOwner = owner;
    }

    if (nativeMouse && !nativeFailed) {
        if (createVirtualMouse()) {
            const double x = TVNCUnit(viewerPoint.x, viewerSize.width);
            const double y = TVNCUnit(viewerPoint.y, viewerSize.height);
            uint8_t report[7];
            TVNCEncodeMouseReport(report, x, y, mask, previousMask, invertScroll);
            const int32_t result = handleReport(virtualMouse, report, sizeof(report));
            if (result == 0) {
                lastX = x;
                lastY = y;
                previousMask = mask;
                // Accepted reports do not prove iPadOS is displaying a
                // native pointer. Retain the requested visual overlay.
                if (overlay)
                    publishOverlay(TVNCUnit(devicePoint.x, deviceSize.width),
                                   TVNCUnit(devicePoint.y, deviceSize.height), true, (mask & 1) != 0);
                else
                    publishOverlay(0, 0, false, false);
                return true;
            }
            TVLog(@"Device pointer: virtual HID report failed (0x%x); using touch fallback", (unsigned)result);
        } else {
            TVLog(@"Device pointer: virtual HID unavailable; using touch fallback");
        }
        closeVirtualMouse();
        nativeFailed = true;
    }
    // A native API failure also enables the overlay fallback on jailbroken builds.
    if (overlay || nativeMouse)
        publishOverlay(TVNCUnit(devicePoint.x, deviceSize.width),
                       TVNCUnit(devicePoint.y, deviceSize.height), true, (mask & 1) != 0);
    return false;
}

void TVNCDevicePointerDisconnect(const void *owner) {
    std::lock_guard<std::mutex> lock(pointerMutex);
    if (pointerOwner == owner) resetOwner();
}

void TVNCDevicePointerShutdown(void) {
    std::lock_guard<std::mutex> lock(pointerMutex);
    resetOwner();
    if (notificationToken >= 0) {
        notify_cancel(notificationToken);
        notificationToken = -1;
    }
    if (statusToken >= 0) {
        notify_cancel(statusToken);
        statusToken = -1;
    }
    if (heartbeat) {
        dispatch_source_cancel(heartbeat);
        heartbeat = nil;
    }
}
