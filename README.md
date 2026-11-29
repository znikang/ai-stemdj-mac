# StemDJ for Mac

Splits songs into 6 stems — drums, bass, other, vocals, guitar, piano — with
**BS-RoFormer SW** on Core ML (Apple Silicon GPU / Neural Engine), lets you
audition them (mute / solo / volume) and export single stems, all stems, the
instrumental or the current mix as MP3 (320 kbps) or WAV. Companion to the
Android DJ app (znikang/ai-stemdj).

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
