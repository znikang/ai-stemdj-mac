#!/usr/bin/env bash
# Builds StemDJ.app on your own Mac (no GitHub Actions needed).
#   git clone https://github.com/znikang/ai-stemdj-mac && cd ai-stemdj-mac && scripts/build_local.sh
# Needs Xcode or the Command Line Tools (xcode-select --install).
# Model: downloaded from the public "models" release (~420 MB).
#   --verify   also check the Swift pipeline against PyTorch (downloads another 420 MB)
set -euo pipefail
cd "$(dirname "$0")/.."
command -v swift >/dev/null || { echo "需要 Xcode 或 Command Line Tools：xcode-select --install"; exit 1; }
mkdir -p Models
fetch() {  # fetch <asset...>  (public release, plain curl)
  for a in "$@"; do
    echo "下載 $a …"
    curl -fL --retry 3 -o "Models/$a" "https://github.com/znikang/ai-stemdj-mac/releases/download/models/$a"
  done
}
if [ ! -d Models/StemModel.mlpackage ]; then
  [ -f Models/StemModel.mlpackage.zip ] && [ -f Models/StemModel.json ] || fetch StemModel.mlpackage.zip StemModel.json
  (cd Models && ditto -x -k StemModel.mlpackage.zip .)
fi
echo "== 單元測試"
swift test || echo "!! 單元測試沒通過（上面的訊息請貼給 Claude）。還是會繼續建置 app。"
if [ "${1:-}" = "--verify" ]; then
  [ -d Models/verify.mlpackage ] && [ ! -d Models/VerifyModel.mlpackage ] && mv Models/verify.mlpackage Models/VerifyModel.mlpackage
  [ -d Models/VerifyModel.mlpackage ] || { fetch VerifyModel.mlpackage.zip VerifyModel.json fixtures.zip; (cd Models && ditto -x -k VerifyModel.mlpackage.zip . && mkdir -p fixtures && ditto -x -k fixtures.zip fixtures); }
  # the first published zip holds "verify.mlpackage"
  [ -d Models/verify.mlpackage ] && [ ! -d Models/VerifyModel.mlpackage ] && mv Models/verify.mlpackage Models/VerifyModel.mlpackage
  swift build -c release --arch arm64 --product stemsep
  echo "== 驗證：Swift 流程 vs PyTorch"
  if ! "$(swift build -c release --arch arm64 --show-bin-path)/stemsep" --model Models/VerifyModel.mlpackage --meta Models/VerifyModel.json --fixtures Models/fixtures; then
    echo "!! 驗證沒通過（上面的訊息請貼給 Claude）。還是會繼續建置 app。"
  fi
fi
echo "== 建置 StemDJ.app"
scripts/make_app.sh Models/StemModel.mlpackage Models/StemModel.json "local $(git rev-parse --short HEAD 2>/dev/null || echo dev)" build
echo
echo "完成：$(pwd)/build/StemDJ.app"
echo "把它拖到「應用程式」，或直接執行：open build/StemDJ.app"
