#!/usr/bin/env bash
# shellcheck disable=SC2034  # check() 用 eval，变量引用在字符串里
# corpus.sh 的离线冒烟测试：用 fake clang 只验控制流，不做真编译。
# 重点是 aarch64 目标那一段：有 SYSROOT 才跑、失败不致命、次数对。
set -uo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
CORPUS=$HERE/training/corpus.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$T/bin"
cat > "$T/bin/clang++" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_LOG"
exit 0
EOS
chmod +x "$T/bin/clang++"
cp "$T/bin/clang++" "$T/bin/clang"

say() { printf '\n== %s\n' "$*"; }

say "没有 SYSROOT：只跑 native"
export FAKE_LOG=$T/native.log
out=$(CLANGXX="$T/bin/clang++" CLANG="$T/bin/clang" JOBS=1 bash "$CORPUS" 2>&1)
check "正常完成"                 'echo "$out" | grep -q "完成："'
check "不进入 aarch64 段"        '! echo "$out" | grep -q "附加："'
check "没有任何 --target"        '! grep -q -- "--target=" "$FAKE_LOG"'

say "有 SYSROOT：额外编一遍 aarch64"
mkdir -p "$T/sysroot"
export FAKE_LOG=$T/a64.log
out=$(CLANGXX="$T/bin/clang++" CLANG="$T/bin/clang" JOBS=1 \
      TARGET_TRIPLE=aarch64-linux-musl SYSROOT="$T/sysroot" bash "$CORPUS" 2>&1)
check "打印附加段"               'echo "$out" | grep -q "附加：以 aarch64-linux-musl"'
check "用了 --target"            'grep -q -- "--target=aarch64-linux-musl" "$FAKE_LOG"'
check "aarch64 编了 12 个 TU"    '[ "$(grep -c -- "--target=aarch64-linux-musl" "$FAKE_LOG")" = 12 ]'
check "完成提示对"               'echo "$out" | grep -q "aarch64 目标完成：12"'

say "aarch64 全失败：warn 但不致命"
cat > "$T/bin/clangxx-fail" <<'EOS'
#!/bin/sh
case "$*" in *--target=*) echo "fake: sysroot has no C++ headers" >&2; exit 1 ;; esac
exit 0
EOS
chmod +x "$T/bin/clangxx-fail"
export FAKE_LOG=$T/fail.log
CLANGXX="$T/bin/clangxx-fail" CLANG="$T/bin/clang" JOBS=1 \
  TARGET_TRIPLE=aarch64-linux-musl SYSROOT="$T/sysroot" \
  bash "$CORPUS" >"$T/fail.out" 2>&1
rc=$?
check "整体退出码仍为 0"         '[ "$rc" = 0 ]'
check "有全失败警告"             'grep -q "aarch64 目标编译全部失败" "$T/fail.out"'

echo
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
