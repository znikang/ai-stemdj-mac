# StemDJ for Mac

Splits songs into 6 stems — drums, bass, other, vocals, guitar, piano — with
**BS-RoFormer SW** on Core ML (Apple Silicon GPU / Neural Engine), lets you
audition them (mute / solo / volume) and export single stems, all stems, the
instrumental or the current mix as MP3 (320 kbps) or WAV. Companion to the
Android DJ app (znikang/ai-stemdj).

## Build on your Mac
```
git clone https://github.com/znikang/ai-stemdj-mac && cd ai-stemdj-mac
scripts/build_local.sh          # add --verify to also check against PyTorch
open build/StemDJ.app
```
Needs Xcode or the Command Line Tools, and the GitHub CLI (`brew install gh && gh auth login`)
to fetch the model from the "models" release.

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
