#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${SWIFT_IMAGE:-swift:6.0-noble}"
BUILD_VOLUME="${SWIFT_BUILD_VOLUME:-sidestore-oda-swift-build}"
STUB_DIR="$(mktemp -d /tmp/sidestore-oda-unicorn.XXXXXX)"

cleanup() {
  rm -rf "$STUB_DIR"
}
trap cleanup EXIT

cat > "$STUB_DIR/unicorn_stub.c" <<'EOF'
#include <stddef.h>
int uc_open(void) { return 0; }
int uc_close(void) { return 0; }
const char *uc_strerror(void) { return "unicorn stub"; }
int uc_mem_map(void) { return 0; }
int uc_mem_unmap(void) { return 0; }
int uc_mem_read(void) { return 0; }
int uc_mem_write(void) { return 0; }
int uc_hook_add(void) { return 0; }
int uc_emu_start(void) { return 0; }
int uc_emu_stop(void) { return 0; }
int uc_reg_read(void) { return 0; }
int uc_reg_write(void) { return 0; }
int uc_ctl(void) { return 0; }
EOF

# Linux 上没有 Apple 的 Unicorn xcframework。测试使用 FakeCoreADI，
# 不会执行 Unicorn；这里只提供链接所需的符号。
docker run --rm --network host \
  -e LIBRARY_PATH=/tmp/unicorn-stub \
  -e LD_LIBRARY_PATH=/tmp/unicorn-stub \
  -v "$STUB_DIR:/tmp/unicorn-stub" \
  -v "$ROOT:/workspace" \
  -v "$BUILD_VOLUME:/build" \
  -w /workspace/source/LiveContainer-SideStore/Dependencies/SideSign \
  "$IMAGE" sh -c '
    set -e
    clang -shared -fPIC -o /tmp/unicorn-stub/libunicorn.so /tmp/unicorn-stub/unicorn_stub.c
    swift test --scratch-path /build
  '
