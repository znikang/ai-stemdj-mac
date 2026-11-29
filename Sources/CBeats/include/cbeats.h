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

// Chord-model input (BTC): log|CQT|, 144 bins per frame, 10/108 s per frame.
// Returns the frame count; writes min(count, capacityFrames) frames to `out`
// (frames x 144, row-major). Call with out = NULL to get the count.
int stemdj_chord_feature_frames(long long frames, double sampleRate);
int stemdj_chord_features(const float* mono, long long frames, double sampleRate,
                          float* out, int capacityFrames);

#ifdef __cplusplus
}
#endif
