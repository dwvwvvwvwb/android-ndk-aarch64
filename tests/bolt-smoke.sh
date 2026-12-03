#!/usr/bin/env bash
# scripts/bolt.sh 的冒烟测试：用一个假 llvm-bolt 走通 probe / apply / 失败路径。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0
check() {
  if eval "$2" >/dev/null 2>&1; then PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; fi
}
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
say() { printf '\n== %s\n' "$*"; }

BIN=$T/bin
mkdir -p "$BIN"
# 假 llvm-bolt：把输入原样复制到 -o，退出 0（够验证流程，不代表真能 BOLT）
cat > "$BIN/llvm-bolt" <<'EOF'
#!/bin/sh
bin=$1; shift
out=""
while [ $# -gt 0 ]; do case $1 in -o) out=$2; shift 2 ;; *) shift ;; esac; done
[ -n "$out" ] || exit 2
cp "$bin" "$out"
EOF
chmod +x "$BIN/llvm-bolt"

W=$T/pgo-work/llvm-install-pgo/bin
mkdir -p "$W"
# 假 clang：能跑 --version
printf '#!/bin/sh\necho "clang version 19.0.0"\n' > "$W/clang"
chmod +x "$W/clang"

export PATH="$BIN:$PATH"

say "probe"
( WORK=$T/pgo-work "$ROOT/scripts/bolt.sh" probe > "$T/probe.log" 2>&1 ) || bad "probe 失败"
check "probe 认出 llvm-bolt"        "grep -q 'llvm-bolt' \"$T/probe.log\""
check "probe 报可行"                "grep -q '结论：可行' \"$T/probe.log\""
check "probe 不动原件"              "[ \"\$(cat \"$W/clang\")\" = \"\$(printf '#!/bin/sh\necho \"clang version 19.0.0\"')\" ]"

say "apply"
printf 'FAKE-FDATA\n' > "$T/x.fdata"
( WORK=$T/pgo-work "$ROOT/scripts/bolt.sh" apply --data="$T/x.fdata" > "$T/apply.log" 2>&1 ) || bad "apply 失败"
check "apply 留了 .prebold 备份"     "[ -f \"$W/clang.prebold\" ]"
check "apply 后二进制可执行"         "[ -x \"$W/clang\" ] && \"$W/clang\" --version >/dev/null"
check "apply 提示下一步 makedk"      "grep -q 'makedk.sh' \"$T/apply.log\""

say "错误路径"
printf '#!/bin/sh\n' > "$BIN/llvm-bolt.fail"
cat > "$BIN/llvm-bolt" <<'EOF'
#!/bin/sh
echo "BOLT-ERROR: cannot handle static pie" >&2
exit 1
EOF
chmod +x "$BIN/llvm-bolt"
( WORK=$T/pgo-work "$ROOT/scripts/bolt.sh" probe > "$T/probe2.log" 2>&1 ) \
  && bad "llvm-bolt 失败时 probe 却成功了"
check "probe 报处理不了"             "grep -q 'BOLT-ERROR' \"$T/probe2.log\""
check "probe 给结论"                 "grep -q 'PGO 已经吃掉了大部分差距' \"$T/probe2.log\""

( WORK=$T/pgo-work "$ROOT/scripts/bolt.sh" apply > "$T/apply2.log" 2>&1 ) \
  && bad "缺 --data 却成功了"
check "apply 缺 --data 报错"         "grep -q 'apply 需要 --data' \"$T/apply2.log\""
( WORK=$T/pgo-work "$ROOT/scripts/bolt.sh" apply --data="$T/nope" > "$T/apply3.log" 2>&1 ) \
  && bad "profile 不存在却成功了"
check "apply profile 不存在报错"     "grep -q 'profile 不存在' \"$T/apply3.log\""

( "$ROOT/scripts/bolt.sh" --help >/dev/null 2>&1 ) || bad "--help 非零退出"

printf '\n通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
