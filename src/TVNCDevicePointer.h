#pragma once
#import <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>

/* Returns true only if a native mouse report was accepted. Otherwise the caller
 * must preserve the existing touchscreen input path. */
bool TVNCDevicePointerUpdate(const void *owner, CGPoint devicePoint, CGSize deviceSize,
                             CGPoint viewerPoint, CGSize viewerSize, unsigned mask,
                             bool overlay, bool nativeMouse, bool invertScroll);
void TVNCDevicePointerDisconnect(const void *owner);
void TVNCDevicePointerShutdown(void);
