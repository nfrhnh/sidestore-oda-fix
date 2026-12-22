#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/dist/github-repo}"

if [ -e "$OUT" ]; then
  rm -rf "$OUT"
fi

mkdir -p "$OUT/.github/workflows"

rsync -a \
  --exclude '.git' \
  --exclude '.build' \
  --exclude 'dist' \
  --exclude 'LiveContainer-SideStore/Dependencies/AnisetteKit' \
  "$ROOT/source" "$OUT/"

cp -R "$ROOT/patches" "$OUT/"
cp -R "$ROOT/scripts" "$OUT/"
cp "$ROOT/README.md" "$ROOT/BUILD.md" "$ROOT/UPSTREAM.md" "$OUT/"
cp "$ROOT/.github/workflows/build-oda-fix.yml" "$OUT/.github/workflows/"

echo "已导出干净的 GitHub 仓库目录: $OUT"
echo "下一步: 在该目录初始化/推送仓库，然后在 Actions 里运行 Build LiveContainer+SideStore ODA Fix。"
