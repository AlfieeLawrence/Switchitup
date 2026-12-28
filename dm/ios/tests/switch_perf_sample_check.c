#include "../Sources/switch_perf_sample.h"
#include <assert.h>

int main(void) {
    switch_perf_clock clock = {0};
    assert(switch_perf_fps(&clock, 100, 10, true) < 0);
    assert(switch_perf_fps(&clock, 1000, 25, true) == 60);
    assert(switch_perf_fps(&clock, 1000, 30, false) < 0);
    assert(switch_perf_fps(&clock, 1100, 35, true) < 0);
    assert(switch_perf_fps(&clock, 1200, 40, true) == 20);
    assert(switch_perf_fps(&clock, 1, 45, true) < 0);
    assert(switch_perf_fps(&clock, 31, 76, true) < 0);
    assert(switch_perf_fps(&clock, 41, 76, true) < 0);
    return 0;
}
