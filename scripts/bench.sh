#!/bin/bash
# 编译并运行单线程 Release 级基准测试（独立于日常 test.sh / CI）。
# 用法：./scripts/bench.sh [filter...]
# 示例：./scripts/bench.sh stash symlink
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

source "$ROOT/scripts/sources.sh"

mkdir -p build
xcrun swiftc -O -whole-module-optimization -swift-version 5 \
    -strict-concurrency=complete -warnings-as-errors \
    -target arm64-apple-macos14.0 \
    -framework UserNotifications -framework QuickLookUI -larchive \
    -o build/rrzip-bench \
    "${ARCHIVE_CORE[@]}" "${SHARED_STATE[@]}" "${APP_ONLY[@]}" "${FINDER_CORE[@]}" \
    Benchmarks/main.swift

if [ -x "$ROOT/Assets/7zz" ]; then cp "$ROOT/Assets/7zz" build/7zz; fi

./build/rrzip-bench "$@"
