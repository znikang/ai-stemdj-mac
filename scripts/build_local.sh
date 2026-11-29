#!/usr/bin/env bash
# Builds StemDJ.app on your own Mac (no GitHub Actions needed).
#   git clone https://github.com/znikang/ai-stemdj-mac && cd ai-stemdj-mac && scripts/build_local.sh
# Needs Xcode or the Command Line Tools (xcode-select --install).
# Model: downloaded with the GitHub CLI (brew install gh; gh auth login), or put
# StemModel.mlpackage.zip + StemModel.json from the "models" release into Models/ yourself.
#   --verify   also check the Swift pipeline against PyTorch (downloads another 420 MB)
set -euo pipefail
cd "$(dirname "$0")/.."
command -v swift >/dev/null || { echo "需要 Xcode 或 Command Line Tools：xcode-select --install"; exit 1; }
mkdir -p Models
fetch() {  # fetch <asset...>
  if command -v gh >/dev/null; then
    (cd Models && gh release download models -R znikang/ai-stemdj-mac $(printf -- '-p %s ' "$@") --clobber)
  else
    echo "找不到 gh。請到 https://github.com/znikang/ai-stemdj-mac/releases/tag/models 下載：$*，放進 Models/ 後再執行一次。"
    exit 1
  fi
}
if [ ! -d Models/StemModel.mlpackage ]; then
  [ -f Models/StemModel.mlpackage.zip ] && [ -f Models/StemModel.json ] || fetch StemModel.mlpackage.zip StemModel.json
  (cd Models && ditto -x -k StemModel.mlpackage.zip .)
fi
echo "== 單元測試"
swift test
if [ "${1:-}" = "--verify" ]; then
  [ -d Models/VerifyModel.mlpackage ] || { fetch VerifyModel.mlpackage.zip VerifyModel.json fixtures.zip; (cd Models && ditto -x -k VerifyModel.mlpackage.zip . && mkdir -p fixtures && ditto -x -k fixtures.zip fixtures); }
  swift build -c release --arch arm64 --product stemsep
  "$(swift build -c release --arch arm64 --show-bin-path)/stemsep" --model Models/VerifyModel.mlpackage --meta Models/VerifyModel.json --fixtures Models/fixtures
fi
echo "== 建置 StemDJ.app"
scripts/make_app.sh Models/StemModel.mlpackage Models/StemModel.json "local $(git rev-parse --short HEAD 2>/dev/null || echo dev)" build
echo
echo "完成：$(pwd)/build/StemDJ.app"
echo "把它拖到「應用程式」，或直接執行：open build/StemDJ.app"
