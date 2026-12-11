/* Shared wire format for the server and the SpringBoard pointer overlay. */
#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <math.h>

#define TVNC_POINTER_NOTIFICATION "com.82flex.trollvnc.device-pointer.v1"
#define TVNC_POINTER_STATUS_NOTIFICATION "com.82flex.trollvnc.device-pointer.status.v2"
#define TVNC_POINTER_STATUS_TIMEOUT 4u

enum {
    TVNC_POINTER_STATUS_LISTENING = 1u << 0,
    TVNC_POINTER_STATUS_WINDOW = 1u << 1,
    TVNC_POINTER_STATUS_SCENE = 1u << 2,
    TVNC_POINTER_STATUS_HOSTED = 1u << 3,
    TVNC_POINTER_STATUS_VISIBLE = 1u << 4,
    TVNC_POINTER_STATUS_ERROR = 1u << 5,
    TVNC_POINTER_STATUS_FALLBACK = 1u << 6,
};

static inline uint64_t TVNCPointerStatusEncode(uint32_t flags, uint32_t now) {
    return ((uint64_t)now << 32) | flags;
}
static inline bool TVNCPointerStatusIsFresh(uint64_t state, uint32_t now) {
    return (uint32_t)(now - (uint32_t)(state >> 32)) < TVNC_POINTER_STATUS_TIMEOUT;
}
static inline uint32_t TVNCPointerStatusFlags(uint64_t state) {
    return (uint32_t)state;
}

#define TVNC_POINTER_TIMEOUT 5u
#define TVNC_POINTER_TIME_MASK UINT32_C(0x3fffffff)

typedef struct {
    double x, y;
    bool visible, pressed;
} TVNCPointerState;

static inline double TVNCUnit(double position, double extent) {
    if (!isfinite(position) || !isfinite(extent) || extent <= 1.0) return 0.0;
    return fmax(0.0, fmin(1.0, position / (extent - 1.0)));
}

static inline uint16_t TVNCQuantize(double value, uint16_t maximum) {
    if (!isfinite(value)) value = 0.0;
    return (uint16_t)lround(fmax(0.0, fmin(1.0, value)) * maximum);
}

static inline uint64_t TVNCPointerEncode(double x, double y, bool visible, bool pressed, uint32_t now) {
    return ((uint64_t)(now & TVNC_POINTER_TIME_MASK) << 34) |
           ((uint64_t)visible << 33) | ((uint64_t)pressed << 32) |
           ((uint64_t)TVNCQuantize(x, UINT16_MAX) << 16) | TVNCQuantize(y, UINT16_MAX);
}

static inline TVNCPointerState TVNCPointerDecode(uint64_t state, uint32_t now) {
    const uint32_t timestamp = (uint32_t)(state >> 34);
    const uint32_t age = (now - timestamp) & TVNC_POINTER_TIME_MASK;
    TVNCPointerState result = {
        (double)((state >> 16) & UINT16_MAX) / UINT16_MAX,
        (double)(state & UINT16_MAX) / UINT16_MAX,
        ((state >> 33) & 1u) != 0 && age < TVNC_POINTER_TIMEOUT,
        ((state >> 32) & 1u) != 0
    };
    return result;
}

/* RFB button order is left, middle, right; HID is left, right, middle. */
static inline uint8_t TVNCHIDButtons(unsigned mask) {
    return (uint8_t)((mask & 1u) | ((mask & 2u) << 1) | ((mask & 4u) >> 1));
}

static inline int8_t TVNCWheelDelta(unsigned mask, unsigned previous, unsigned positive, unsigned negative,
                                    bool invert) {
    const unsigned rising = mask & ~previous;
    const int value = ((rising & positive) != 0) - ((rising & negative) != 0);
    return (int8_t)(invert ? -value : value);
}

/* Absolute X/Y, vertical wheel and horizontal AC Pan. Report is explicitly
 * serialized little-endian, independent of host alignment or endianness. */
static inline void TVNCEncodeMouseReport(uint8_t report[7], double x, double y,
                                         unsigned mask, unsigned previous, bool invert) {
    uint16_t qx = TVNCQuantize(x, 32767), qy = TVNCQuantize(y, 32767);
    report[0] = TVNCHIDButtons(mask);
    report[1] = (uint8_t)qx;
    report[2] = (uint8_t)(qx >> 8);
    report[3] = (uint8_t)qy;
    report[4] = (uint8_t)(qy >> 8);
    report[5] = (uint8_t)TVNCWheelDelta(mask, previous, 8, 16, invert);
    report[6] = (uint8_t)TVNCWheelDelta(mask, previous, 64, 32, invert);
}
