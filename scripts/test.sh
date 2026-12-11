#!/bin/bash
# 生成样例归档 → 编译测试 → 运行
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

argument_count=$#
optimization=-O
test_args=()
while [ "$#" -gt 0 ]; do
    case "$1" in
        --fast) optimization=-Onone ;;
        --only)
            if [[ $# -lt 2 || -z "$2" || "$2" == -* ]]; then
                echo '错误：--only 需要逗号分隔的测试组名' >&2
                exit 2
            fi
            test_args+=("$1" "$2")
            shift
            ;;
        -h|--help)
            if [ "$argument_count" -ne 1 ]; then
                echo '错误：-h/--help 必须单独使用' >&2
                exit 2
            fi
            printf '%s\n' '用法：./scripts/test.sh [--fast] [--only group1,group2]' \
                '      ./scripts/test.sh -h | --help' \
                '  --fast  使用 -Onone 编译（默认 -O）' \
                '  --only  按组名的前缀筛选，忽略大小写（默认运行全部组）'
            exit 0
            ;;
        *)
            printf '错误：未知选项 %s（用 --help 查看用法）\n' "$1" >&2
            exit 2
            ;;
    esac
    shift
done

# 测试期止血："在访达中显示"每调一次就新开一个访达窗口（不复用），一轮完整套件会在
# 临时目录里唤起好几次，跑几轮累积几十个窗口后 Finder 常驻内存与 CPU 都下不来。
# 只关测试进程里的唤起，真实用户不设这个变量，行为不变。
# 开关与注入点在 Sources/FinderReveal.swift。
export RRZIP_SUPPRESS_REVEAL=1

FIX=$(mktemp -d)
# 清理失败不能改写测试结果：Finder 在测试期间生成的 .DS_Store 会让 rm -rf 报
# "Directory not empty"，trap 的退出码会顶掉真正的结果（CI 上已复现）。
cleanup() {
    status=$?
    for _ in 1 2 3; do
        rm -rf "$FIX" 2>/dev/null || true
        [ ! -e "$FIX" ] && break
        find "$FIX" -name '.DS_Store' -delete 2>/dev/null || true
        chmod -R u+w "$FIX" 2>/dev/null || true
    done
    exit "$status"
}
trap cleanup EXIT

source "$ROOT/scripts/sources.sh"

SRC="$FIX/src"
mkdir -p "$SRC/照片/城市"
printf 'hello\n' > "$SRC/说明.txt"
printf 'space\n' > "$SRC/带 空格.txt"
printf 'x\n' > "$SRC/readme.txt"
head -c 200000 /dev/urandom > "$SRC/照片/城市/001.jpg"
head -c 80000 /dev/urandom > "$SRC/照片/002.jpg"

(cd "$SRC" && /usr/bin/tar -a -cf "$FIX/basic.zip" 说明.txt "带 空格.txt" 照片)
(cd "$SRC" && /usr/bin/tar -czf "$FIX/bundle.tgz" readme.txt)
# 改名的包：后缀不可信，只能靠魔数认出来
cp "$FIX/basic.zip" "$FIX/renamed.bin"

if [ -x "$ROOT/Assets/7zz" ]; then
    (cd "$SRC" && "$ROOT/Assets/7zz" a -t7z -y -ppw123 -mhe=on "$FIX/secret.7z" 说明.txt >/dev/null)
fi

python3 Tests/Fixtures/indexed_zip.py "$FIX"

echo "==> 编译测试"
mkdir -p build
xcrun swiftc -D RRZIP_TEST "$optimization" -swift-version 5 -strict-concurrency=complete -warnings-as-errors \
    -target arm64-apple-macos14.0 \
    -framework UserNotifications -framework QuickLookUI -larchive \
    -o build/rrzip-tests \
    "${ARCHIVE_CORE[@]}" "${SHARED_STATE[@]}" "${APP_ONLY[@]}" "${FINDER_CORE[@]}" \
    "${QUICKLOOK_CORE[@]}" Tests/*.swift

if [ -x "$ROOT/Assets/7zz" ]; then cp "$ROOT/Assets/7zz" build/7zz; fi

echo "==> 运行"
mkdir -p "$FIX/home/Library/Caches" "$FIX/tmp"
CFFIXED_USER_HOME="$FIX/home" TMPDIR="$FIX/tmp/" ./build/rrzip-tests "$FIX" "${test_args[@]}"
