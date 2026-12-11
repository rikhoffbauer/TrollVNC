#include "../src/TVNCPointerProtocol.h"
#include <cassert>
#include <cmath>

int main() {
    const uint32_t flags = TVNC_POINTER_STATUS_LISTENING | TVNC_POINTER_STATUS_HOSTED;
    const uint64_t renderer = TVNCPointerStatusEncode(flags, 100);
    assert(TVNCPointerStatusFlags(renderer) == flags);
    assert(TVNCPointerStatusIsFresh(renderer, 103));
    assert(!TVNCPointerStatusIsFresh(renderer, 104));
    assert(TVNCPointerStatusIsFresh(TVNCPointerStatusEncode(flags, UINT32_MAX), 1));

    assert(TVNCUnit(-1, 100) == 0);
    assert(TVNCUnit(99, 100) == 1);
    assert(TVNCUnit(200, 100) == 1);
    assert(TVNCUnit(0, 0) == 0);
    assert(TVNCUnit(NAN, 100) == 0);
    assert(std::fabs(TVNCUnit(50, 101) - .5) < .00001);
    auto raw = TVNCPointerEncode(.25, .75, true, true, 100);
    auto state = TVNCPointerDecode(raw, 104);
    assert(state.visible && state.pressed);
    assert(std::fabs(state.x - .25) < .00002);
    assert(std::fabs(state.y - .75) < .00002);
    assert(!TVNCPointerDecode(raw, 105).visible);
    assert(!TVNCPointerDecode(TVNCPointerEncode(0, 0, false, false, 100), 100).visible);
    assert(TVNCPointerDecode(TVNCPointerEncode(1, 0, true, false, TVNC_POINTER_TIME_MASK), 1).visible);
    assert(TVNCHIDButtons(1) == 1 && TVNCHIDButtons(2) == 4 && TVNCHIDButtons(4) == 2);
    assert(TVNCHIDButtons(7) == 7 && TVNCHIDButtons(0xf8) == 0);
    uint8_t report[7];
    TVNCEncodeMouseReport(report, 1, 0, 1|8|64, 0, false);
    assert(report[0] == 1 && report[1] == 0xff && report[2] == 0x7f);
    assert(report[3] == 0 && report[4] == 0 && report[5] == 1 && report[6] == 1);
    TVNCEncodeMouseReport(report, .5, 1, 16|32, 16, false);
    assert(report[5] == 0 && report[6] == 255);
    TVNCEncodeMouseReport(report, 0, 0, 8, 0, true);
    assert(report[5] == 255);
    TVNCEncodeMouseReport(report, 0, 0, 8|16, 0, false);
    assert(report[5] == 0);
}
