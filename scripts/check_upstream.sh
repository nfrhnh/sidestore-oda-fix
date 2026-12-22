#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

patch_files() {
  local patch
  for patch in "$@"; do
    [ -f "$patch" ] || continue
    sed -n 's|^diff --git a/\([^ ]*\) b/.*|\1|p' "$patch"
  done | sort -u
}

check_repo() {
  local name="$1"
  local dir="$2"
  local branch="$3"
  shift 3
  local patch_paths=("$@")

  echo "==> $name ($branch)"
  git -C "$dir" fetch --quiet origin "$branch"
  local current
  current="$(git -C "$dir" rev-parse --short HEAD)"
  local upstream
  upstream="$(git -C "$dir" rev-parse --short "origin/$branch")"
  echo "    local:    $current"
  echo "    upstream: $upstream"
  if [ "$current" = "$upstream" ]; then
    echo "    已是最新"
    return
  fi

  local changed
  changed="$(git -C "$dir" diff --name-only "HEAD..origin/$branch")"
  local overlap
  overlap="$(comm -12 \
    <(printf '%s\n' "$changed" | sort -u) \
    <(patch_files "${patch_paths[@]}"))"

  if [ -n "$overlap" ]; then
    echo "    触及我们的补丁文件，建议跑 scripts/test_swift_docker.sh:"
    printf '%s\n' "$overlap" | sed 's/^/      /'
  else
    echo "    未触及我们的补丁文件，可跳过测试和构建"
  fi

  echo "    新提交:"
  git -C "$dir" log --oneline "HEAD..origin/$branch" | sed 's/^/      /'
}

check_repo "SideSign" "$ROOT/source/SideSign" "main" \
  "$ROOT/patches/SideSign.patch"

check_repo "SideStore" "$ROOT/source/SideStore" "develop" \
  "$ROOT/patches/SideStore.patch"

check_repo "LiveContainer-SideStore" "$ROOT/source/LiveContainer-SideStore" "LiveContainerSupport" \
  "$ROOT/patches/LiveContainer-SideStore.patch" \
  "$ROOT/patches/SideSign.patch"

check_repo "LiveContainer" "$ROOT/source/LiveContainer" "main" \
  "$ROOT/patches/LiveContainer.patch"

check_repo "AnisetteKit" "$ROOT/source/AnisetteKit" "main" \
  "$ROOT/patches/AnisetteKit.patch"
