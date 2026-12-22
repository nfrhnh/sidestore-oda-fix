#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIDESTORE_DIR="$ROOT/source/LiveContainer-SideStore"
LIVECONTAINER_DIR="$ROOT/source/LiveContainer"
DIST_DIR="$ROOT/dist"

for tool in xcodebuild make ldid zip unzip; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "缺少构建工具: $tool" >&2
    exit 1
  fi
done

if [ -z "${SIDESTORE_IPA:-}" ]; then
  echo "==> 构建 SideStore"
  (
    cd "$SIDESTORE_DIR"
    make build fakesign ipa
  )
  SIDESTORE_IPA="$SIDESTORE_DIR/SideStore.ipa"
fi

if [ ! -f "$SIDESTORE_IPA" ]; then
  echo "找不到 SideStore IPA: $SIDESTORE_IPA" >&2
  exit 1
fi

SIDESTORE_IPA="$(cd "$(dirname "$SIDESTORE_IPA")" && pwd)/$(basename "$SIDESTORE_IPA")"

echo "==> 构建 LiveContainer"
(
  cd "$LIVECONTAINER_DIR"
  xcodebuild archive \
    -archivePath archive \
    -scheme LiveContainer \
    -project LiveContainer.xcodeproj \
    -sdk iphoneos \
    -arch arm64 \
    -configuration Release
)

echo "==> 合并 LiveContainer + SideStore"
(
  cd "$LIVECONTAINER_DIR"
  scheme=LiveContainer \
  archive_path=archive \
  SIDESTORE_IPA="$SIDESTORE_IPA" \
  sh .github/build_github.sh
)

mkdir -p "$DIST_DIR"
cp "$LIVECONTAINER_DIR/LiveContainer+SideStore.ipa" \
   "$DIST_DIR/LiveContainer+SideStore-oda-fix.ipa"

echo "完成: $DIST_DIR/LiveContainer+SideStore-oda-fix.ipa"
