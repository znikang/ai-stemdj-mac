#include "cbeats.h"

#include <algorithm>

#include "BeatTracker.h"
#include "ChordFeatures.h"

extern "C" int stemdj_track_beats(const float* mono, long long frames, double sampleRate,
                                  double* beats, int capacity, double* bpm, int* downbeat) {
    const stemdj::BeatInfo r = stemdj::trackBeats(mono, static_cast<int64_t>(frames), sampleRate);
    if (bpm) *bpm = r.bpm;
    if (downbeat) *downbeat = r.downbeat;
    const int n = static_cast<int>(r.beats.size());
    if (beats && capacity > 0) std::copy_n(r.beats.begin(), std::min(n, capacity), beats);
    return n;
}

extern "C" int stemdj_chord_feature_frames(long long frames, double sampleRate) {
    using stemdj::ChordFeatures;
    if (frames <= 0) return 0;
    long long n = frames;
    if (sampleRate != ChordFeatures::kSampleRate) {
        n = sampleRate == 2.0 * ChordFeatures::kSampleRate ? (frames + 1) / 2
                                                           : static_cast<long long>(frames / (sampleRate / ChordFeatures::kSampleRate));
    }
    if (n <= 0) return 0;
    long long count = 0, cur = 0;
    while (n > cur + ChordFeatures::kChunk) { count += 1 + ChordFeatures::kChunk / ChordFeatures::kHop; cur += ChordFeatures::kChunk; }
    return static_cast<int>(count + 1 + (n - cur) / ChordFeatures::kHop);
}

extern "C" int stemdj_chord_features(const float* mono, long long frames, double sampleRate,
                                     float* out, int capacityFrames) {
    const stemdj::ChordFeatures f = stemdj::computeChordFeatures(mono, static_cast<int64_t>(frames), sampleRate);
    if (out && capacityFrames > 0)
        std::copy_n(f.data.begin(), static_cast<size_t>(std::min(f.frames, capacityFrames)) * stemdj::ChordFeatures::kBins, out);
    return f.frames;
}
