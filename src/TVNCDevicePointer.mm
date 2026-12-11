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

void publishOverlay(double x, double y, bool visible, bool pressed) {
#if !TARGET_OS_SIMULATOR && !defined(THEBOOTSTRAP)
    if (!visible && !overlayVisible) return;
    if (notificationToken < 0 &&
        notify_register_check(TVNC_POINTER_NOTIFICATION, &notificationToken) != NOTIFY_STATUS_OK) {
        notificationToken = -1;
        return;
    }
    const uint64_t state = TVNCPointerEncode(x, y, visible, pressed, nowSeconds());
    if (notify_set_state(notificationToken, state) == NOTIFY_STATUS_OK) {
        notify_post(TVNC_POINTER_NOTIFICATION);
        overlayVisible = visible;
    }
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
    if (!framework) return false;
    auto create = reinterpret_cast<CreateMouse>(dlsym(framework, "IOHIDUserDeviceCreate"));
    handleReport = reinterpret_cast<HandleReport>(dlsym(framework, "IOHIDUserDeviceHandleReport"));
    if (!create || !handleReport) return false;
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
}
