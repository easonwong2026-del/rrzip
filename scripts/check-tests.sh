#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# 每次运行用自己的日志文件：多个工作区并行跑门禁时，共用的 /tmp/test.log
# 会被别人那一轮的输出覆盖，基线解析就变成在数别人的断言。
# 失败时再抄一份到 CI 固定读取的路径（.github/workflows/ci.yml 贴的是 /tmp/test.log），
# 成功时不留垃圾。
log="${TMPDIR:-/tmp}/rrzip-test-$$.log"
keep=0
# bash 3.2 会把紧跟在变量名后的多字节字符当成变量名的一部分，
# 所以变量一律用 ${} 括起来，且 trap 里要把原退出码带出去：
# 不显式 exit，脚本可能以清理函数的 0 退出，CI 就看不到失败。
cleanup() {
    code=$?
    if [ "$keep" -eq 0 ]; then rm -f "$log"; fi
    exit "$code"
}
trap cleanup EXIT

status=0
./scripts/test.sh 2>&1 | tee "$log" || status=$?
if [ "$status" -ne 0 ]; then
    keep=1
    cp "$log" /tmp/test.log || true
    echo "::error::测试失败，完整日志：${log}"
    exit "$status"
fi

# CI 与发版共用完整套件的断言基线（含 7zz）。
minimum=2229
count=$(sed -n 's/^全部通过（\([0-9][0-9]*\) 项）$/\1/p' "$log")
case "$count" in
    ''|*[!0-9]*)
        keep=1
        cp "$log" /tmp/test.log || true
        echo "::error::未找到唯一的测试总数（日志：${log}）"
        exit 1
        ;;
esac
if [ "$count" -lt "$minimum" ]; then
    keep=1
    cp "$log" /tmp/test.log || true
    echo "::error::测试数 ${count} 低于基线 ${minimum}（日志：${log}）"
    exit 1
fi
echo "测试通过 ${count} 项"
