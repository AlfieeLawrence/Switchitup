#ifndef SWITCH_PERF_SAMPLE_H
#define SWITCH_PERF_SAMPLE_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
    uint64_t frames;
    double time;
    bool valid;
} switch_perf_clock;

static inline double switch_perf_fps(switch_perf_clock *clock, uint64_t frames, double time, bool active) {
    double elapsed = time - clock->time;
    double fps = clock->valid && active && elapsed > 0 && elapsed <= 30 && frames >= clock->frames
        ? (frames - clock->frames) / elapsed : -1;
    clock->frames = frames;
    clock->time = time;
    clock->valid = active;
    return fps;
}

#endif
