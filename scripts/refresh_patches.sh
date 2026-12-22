#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

write_patch() {
  local repo="$1"
  local output="$2"
  local include_untracked="$3"
  local exclude_prefix="${4:-}"

  if ! git -C "$repo" diff --cached --quiet; then
    echo "错误: $repo 存在已暂存改动，请先处理后再生成补丁。" >&2
    exit 1
  fi

  local files=()
  if [ "$include_untracked" = "yes" ]; then
    while IFS= read -r file; do
      [ -z "$file" ] && continue
      if [ -n "$exclude_prefix" ] && [[ "$file" == "$exclude_prefix"* ]]; then
        continue
      fi
      files+=("$file")
    done < <(git -C "$repo" ls-files --others --exclude-standard)
  fi

  if [ "${#files[@]}" -gt 0 ]; then
    git -C "$repo" add -N -- "${files[@]}"
  fi

  git -C "$repo" diff > "$output"

  if [ "${#files[@]}" -gt 0 ]; then
    git -C "$repo" reset -- "${files[@]}" >/dev/null 2>&1
  fi

  echo "已生成: $output"
}

write_patch "$ROOT/source/SideSign" \
  "$ROOT/patches/SideSign.patch" yes

write_patch "$ROOT/source/LiveContainer-SideStore/Dependencies/SideSign" \
  "$ROOT/patches/LiveContainer-SideStore-SideSign.patch" yes

write_patch "$ROOT/source/SideStore" \
  "$ROOT/patches/SideStore.patch" no

write_patch "$ROOT/source/LiveContainer-SideStore" \
  "$ROOT/patches/LiveContainer-SideStore.patch" no

write_patch "$ROOT/source/LiveContainer" \
  "$ROOT/patches/LiveContainer.patch" no

write_patch "$ROOT/source/AnisetteKit" \
  "$ROOT/patches/AnisetteKit.patch" yes "Vendor/"
