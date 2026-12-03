#!/usr/bin/env bash
# scripts/deps-termux-chroot.sh 的冒烟测试：只验环境判定与报错，不真的建 chroot。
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

S=$ROOT/scripts/deps-termux-chroot.sh

say "非 Termux"
( unset PREFIX TERMUX_VERSION; "$S" > "$T/np.log" 2>&1 ) && bad "没有 PREFIX 却通过了"
check "指出这不是 Termux"            "grep -q '这不是 Termux' \"$T/np.log\""
check "指向 deps-debian.sh"          "grep -q 'deps-debian.sh' \"$T/np.log\""

say "假 Termux + 非 aarch64"
mkdir -p "$T/prefix/bin" "$T/fakebin"
printf '#!/bin/sh\necho x86_64\n' > "$T/fakebin/uname"
chmod +x "$T/fakebin/uname"
( PATH="$T/fakebin:$PATH" PREFIX="$T/prefix" "$S" > "$T/arch.log" 2>&1 ) && bad "x86_64 却通过了"
check "拒绝非 aarch64"               "grep -q '只服务 aarch64' \"$T/arch.log\""

say "假 Termux + aarch64 + 没有 rootfs"
printf '#!/bin/sh\necho aarch64\n' > "$T/fakebin/uname"
( PATH="$T/fakebin:$PATH" PREFIX="$T/prefix" ROOTFS="$T/nope" "$S" > "$T/check.log" 2>&1 ) \
  && bad "没有 rootfs 时检查模式却返回 0"
check "报出缺 rootfs"                "grep -q '\\[缺\\]' \"$T/check.log\""
check "提示 --install"               "grep -q '\\-\\-install 会建' \"$T/check.log\""

say "参数与帮助"
( "$S" --help >/dev/null 2>&1 ) || bad "--help 非零退出"
( "$S" --bogus > "$T/bogus.log" 2>&1 ) && bad "未知参数却通过了"
check "未知参数报错"                 "grep -q '未知参数' \"$T/bogus.log\""

printf '\n通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
