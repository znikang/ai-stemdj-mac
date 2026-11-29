// C interface to StemDJ's beat tracker (Sources/CBeats/BeatTracker.cpp, the same
// code as the Android app's Core/BeatTracker.cpp).
#pragma once
#ifdef __cplusplus
extern "C" {
#endif

// Tracks beats in `mono` (the drums stem works best). Writes up to `capacity`
// beat times (seconds) to `beats` and returns how many there are (may be more
// than capacity); 0 if none. *bpm = average tempo, *downbeat = first bar beat.
int stemdj_track_beats(const float* mono, long long frames, double sampleRate,
                       double* beats, int capacity, double* bpm, int* downbeat);

#ifdef __cplusplus
}
#endif
