# StemDJ for Mac

Splits songs into 6 stems — drums, bass, other, vocals, guitar, piano — with
**BS-RoFormer SW** on Core ML (Apple Silicon GPU / Neural Engine), lets you
audition them (mute / solo / volume) and export single stems, all stems, the
instrumental or the current mix as MP3 (320 kbps) or WAV. Companion to the
Android DJ app (znikang/ai-stemdj).

## Drum Stage — Mac keyboard rhythm game

Open a separated song and click **打鼓遊戲**. Click **分析兩個模型** to
run MDX23C DrumSep and LarsNet sequentially on that song's `drums.wav`.
Each engine can also be run separately. First use installs an isolated Python
3.11 environment and downloads code/weights; the audio stays on the Mac.

| Key | A | S | D | F | J | K | L | ; |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Drum | Kick | Snare | Closed hat | Open hat | High tom | Low tom | Crash | Ride |

**簡單鼓點驗證** creates a 12-second synthetic kick/snare exercise with 16 exact
reference notes at 120 BPM (A/S alternating). It uses the same audio clock,
renderer and scoring with zero calibration, leaving the saved song calibration
unchanged. This checks playback/game timing independently of model estimates.

Difficulty is selected in the game: **簡單** uses A/S (kick/snare) with fewer
roll notes, **中等** uses A/S/D/F (adds hats), and **困難** keeps all eight
lanes and the full chart. Medium contains every easy note. Simplification only
removes notes, preserving their original times, drum labels and recording.
Switch while stopped/paused; changing difficulty resets the score and does not
rerun a model. Only active lane keys count as input.

Space starts/pauses/resumes. Held keys do not repeat. Losing window/app focus
pauses the game. The ready screen shows the first detected note time, and playback
shows a wait countdown before that note. For intros longer than five seconds,
**跳過前奏** starts three seconds before the first note without discarding it.
Playback uses the original recording with its drums audible;
this version scores keyboard timing and does not synthesize replacement drums.
Perfect/Good/OK windows are ±45/90/140 ms; late notes are Misses and stray
hits break the combo and reduce accuracy. Input calibration is saved in Settings:
increase the offset when notes reach the line before the audible beat; decrease
it when they arrive after the beat. The ±500 ms correction moves both the
highway and judgement clock together, and can be adjusted while paused.
Keyboard judgement uses the event timestamp rather than its UI-processing time.
The note highway always follows the audio clock, rather than a frame counter.
Each hit has a large coloured judgement and an early/late millisecond readout:
green Perfect, cyan Good, yellow OK, red Miss, orange stray. Lane flashes,
expanding rings and score popups also distinguish hits from misses. Automatic
misses on other lanes do not immediately overwrite feedback for a pressed key.
The comparison panel collapses during play; its agreement calculation is cached
when analysis results change, rather than recalculated on every frame.

The comparison shows actual output-stem previews, detected hit counts and
separation time (model loading/download excluded). Both engines use CPU and
the same onset detector. Agreement matches hits within 50 ms in the five
shared families (kick/snare/toms/hat/cymbals); it is **not an accuracy score**.
Use **用這份譜面** to play either result. Their charts/stems are cached separately
in each song's `drum-game/` directory, keyed by the full drum-file SHA-256,
pipeline version and pinned engine revision. `result.json` is a portable chart;
`weights.json` records checkpoint hashes. Failures retain separate `*-last.log`
files, and one failed engine does not discard the other result.
Opening the game restores valid cached charts without installing or downloading
anything. MDX weights have a fixed-revision Hugging Face mirror plus the wrapper's
GitHub release host; both must match the wrapper's recorded SHA-256 before use.

Chart pipeline v5 additionally checks simultaneous snare/hat candidates. A hat
candidate is removed only when it is within 10 ms of a snare, contains at least
3% low/mid-band energy below 4 kHz, and their short RMS envelope correlation is
at least 0.95. Isolated hats, distinct spectra and independent decays remain.
This heuristic can still confuse acoustically similar simultaneous hits.

The v4 checks remain: the pipeline validates every stem candidate against the original drum
mixture. It rejects residuals below 3.5% of local mixture RMS and requires an
energy rise in at least one significant frequency band in that mixture. This
addresses nearly silent Tom/Ride leakage being normalized into full-strength
notes, and delayed Ride events coming from snare tails. Overlapping attacks in
different bands can remain; it does not disable any drum class. Very soft masked
hits can still be rejected, and surviving class labels can still be wrong.
The relaxed v3 onset thresholds remain for quiet isolated hits. The newest valid
v4/v3/v2/v1 stem cache is reused to update the chart without rerunning a model;
previous charts and separation time are preserved. `rejectedCandidates` records
rejection reasons separately from retained stem-note counts.

### Model output and limitations

- **MDX23C DrumSep**, aufr33/jarredou six-stem checkpoint, through
  [mdxnet-infer](https://github.com/openmirlab/mdxnet-infer), pinned to
  `1afae58e3c64ba86c3ec20c44826a142fc889e8f`: kick/snare/toms/hh/ride/crash.
  The wrapper is MIT; the checkpoint's license is **not formally documented**.
  Do not assume the code license grants commercial rights to the weights.
- **[LarsNet](https://github.com/polimi-ispl/larsnet)**, pinned to
  `17d631fd18e77ee2f1d23ee7b3fc0fb46ae629e2`: kick/snare/toms/hihat/cymbals.
  Its five pretrained weights are CC BY-NC 4.0. They are downloaded from the
  authors' linked Google Drive archive, not bundled with the app.
- Eight playing lanes do **not** mean eight separated stems. High/low toms
  and open/closed hats use approximate spectral/decay heuristics. LarsNet's
  crash/ride assignment is also approximate. Dotted notes mark these inferred
  classes; the original combined stems remain available for comparison.
- Shared onset detection can miss quiet/rapid hits or count bleed as a hit.
  No transcription-accuracy claim is made. MPS/Core ML acceleration and phone
  touch controls are future work. Lane IDs, timestamped input and chart JSON
  are independent of Mac keyboard events for later mobile integration.

Offline feature tests (synthetic impulses and timing data only):
```sh
swift test --filter DrumGameTests
python3 -m unittest discover -s Tests/Python -v  # numpy + scipy
```

## Lyrics
After a song is split, the app makes karaoke lyrics with per-word timing:
1. Title/artist from the tags (or "Artist - Title" in the file name) → LRCLIB.
2. WhisperKit (large-v3, ~1 GB, downloaded on first use) listens to the
   separated vocals and returns word timestamps.
3. The LRCLIB text is aligned to what was heard (per character for CJK, per
   word for Latin; traditional/simplified and kana folded), so live or edited
   versions line up. Lines Whisper missed fall back to the LRC times.
4. No title or no LRCLIB match: heard lines are searched on Genius (LRCLIB
   only searches titles); its title/artist are used to get the lyrics from
   LRCLIB, and the guess is checked against the vocals. A Genius API token in
   Settings is optional; without one the search genius.com itself uses is
   called (unofficial).
5. Nothing found: the recognised text itself is used.

The result (`lyrics.json`) is shown in the song view and sent to the phone
with the stems. Turn it off in Settings.

## Build on your Mac
```
git clone https://github.com/znikang/ai-stemdj-mac && cd ai-stemdj-mac
scripts/build_local.sh          # add --verify to also check against PyTorch
open build/StemDJ.app
```
Needs Xcode or the Command Line Tools (`xcode-select --install`). The model
(~420 MB) is downloaded from the "models" release.

## Install a CI build
Download `StemDJ-Mac.zip` from the **latest** release, unzip, move StemDJ to
Applications. The app is only ad-hoc signed: the first time, open it, then
System Settings → Privacy & Security → "Open Anyway".

## Layout
- `Sources/StemCore` — STFT/iSTFT (Accelerate), chunked separation on Core ML,
  WAV/MP3 I/O, stem player (AVAudioEngine), export.
- `Sources/StemDJMac` — SwiftUI app.
- `Sources/stemsep` — command-line separator (CI checks it against PyTorch).
- `Sources/CLame` — LAME 3.100 (LGPL) for MP3.
- `Sources/CBeats` — beat tracker (C++, same code as the Android app's SYNC) for the BPM shown per song.
- `scripts/` — checkpoint → Core ML conversion and verification.

## Develop
```
swift build && swift test
STEMDJ_MODEL=Models/StemModel.mlpackage swift run StemDJMac
swift run stemsep --model Models/StemModel.mlpackage --meta Models/StemModel.json --input song.mp3 --out stems/
```
(`Models/` comes from the "models" release.) Open `Package.swift` in Xcode to edit.

## Licenses
Model weights: BS-RoFormer SW by jarredou, **CC-BY-NC-SA-4.0 (non-commercial)**.
Model code: ZFTurbo/Music-Source-Separation-Training (MIT). LAME: LGPL.
WhisperKit (argmaxinc): MIT. Whisper weights (OpenAI): MIT. Lyrics: lrclib.net.
