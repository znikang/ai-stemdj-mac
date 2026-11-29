#include "cbeats.h"

#include <algorithm>

#include "BeatTracker.h"

extern "C" int stemdj_track_beats(const float* mono, long long frames, double sampleRate,
                                  double* beats, int capacity, double* bpm, int* downbeat) {
    const stemdj::BeatInfo r = stemdj::trackBeats(mono, static_cast<int64_t>(frames), sampleRate);
    if (bpm) *bpm = r.bpm;
    if (downbeat) *downbeat = r.downbeat;
    const int n = static_cast<int>(r.beats.size());
    if (beats && capacity > 0) std::copy_n(r.beats.begin(), std::min(n, capacity), beats);
    return n;
}
