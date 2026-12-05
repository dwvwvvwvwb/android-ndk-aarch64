#!/usr/bin/env bash
# fetch-ndk.sh 的离线冒烟测试：用假 zip 验证「解包后不多套一层」和幂等。
#   用法: tests/fetch-ndk-smoke.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0

check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    PASS=$((PASS + 1))
    printf '  [ok]   %s\n' "$name"
  else
    FAIL=$((FAIL + 1))
    printf '  [FAIL] %s\n' "$name"
  fi
}

# 假 NDK 包：结构与官方一致（顶层 android-ndk-r28b/）
ZIP=$T/ndk.zip
python3 - "$ZIP" <<'PY'
import sys, zipfile

with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("android-ndk-r28b/source.properties", "Pkg.Revision = 28.1.13356709\n")
    z.writestr("android-ndk-r28b/toolchains/llvm/prebuilt/linux-x86_64/bin/clang", "fake")
    z.writestr("android-ndk-r28b/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/include/stdio.h", "fake-hdr")
PY

export NDK_URL="file://$ZIP"
export NDK_SKIP_VERIFY=1
export CACHE=$T/cache

echo "== 首次解包"
bash "$ROOT/scripts/fetch-ndk.sh" "$T/ndk-r28b" >"$T/out1.log" 2>&1 || {
  cat "$T/out1.log"
  exit 1
}
check "目标目录本身就是 NDK 根" test -f "$T/ndk-r28b/source.properties"
check "没有多套一层 android-ndk-r28b/" test ! -e "$T/ndk-r28b/android-ndk-r28b"
check "内容完整" grep -q fake "$T/ndk-r28b/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
check "不残留临时目录" bash -c "! ls -d '$T'/.ndk-unpack.* 2>/dev/null | grep -q ."

echo "== 幂等"
bash "$ROOT/scripts/fetch-ndk.sh" "$T/ndk-r28b" >"$T/out2.log" 2>&1
check "重跑跳过下载" grep -q '已存在，跳过' "$T/out2.log"

echo "== 拒绝危险目标"
bash "$ROOT/scripts/fetch-ndk.sh" / >"$T/out3.log" 2>&1 && check "拒绝 /" false || check "拒绝 /" true
bash "$ROOT/scripts/fetch-ndk.sh" "$ROOT" >"$T/out4.log" 2>&1 && check "拒绝仓库根" false || check "拒绝仓库根" true
check "仓库仍完好" test -f "$ROOT/scripts/fetch-ndk.sh"

echo "== --sysroot-only 只解 sysroot"
SY=$T/ndk-sys
bash "$ROOT/scripts/fetch-ndk.sh" --sysroot-only "$SY" >"$T/sys1.log" 2>&1 || {
  cat "$T/sys1.log"
  exit 1
}
PRE=$SY/toolchains/llvm/prebuilt/linux-x86_64
check "sysroot 到位" test -f "$PRE/sysroot/usr/include/stdio.h"
check "不带 host 工具" test ! -e "$PRE/bin/clang"
check "source.properties 还在（探测靠它）" test -f "$SY/source.properties"
check "留下 sysroot-only 标记" test -f "$SY/.sysroot-only"
check "提示只有 sysroot" grep -q '只有 sysroot' "$T/sys1.log"

bash "$ROOT/scripts/fetch-ndk.sh" --sysroot-only "$SY" >"$T/sys2.log" 2>&1
check "重跑跳过" grep -q '已存在，跳过' "$T/sys2.log"

echo "== sysroot-only 目录再补成完整包"
bash "$ROOT/scripts/fetch-ndk.sh" "$SY" >"$T/sys3.log" 2>&1
check "识别出只有 sysroot 并重解" grep -q '只有 sysroot，按完整包重新解' "$T/sys3.log"
check "host 工具补上" test -f "$PRE/bin/clang"
check "标记被清掉" test ! -e "$SY/.sysroot-only"

echo "== makedk.sh 兼容旧的多套一层布局"
SKEL=$T/skel
mkdir -p "$SKEL/ndk-r28b/toolchains/llvm/prebuilt/linux-x86_64/bin"
printf 'Pkg.Revision = 28.1.13356709\n' >"$SKEL/ndk-r28b/source.properties"
mkdir -p "$T/inst/bin"
printf '#!/bin/sh\n' >"$T/inst/bin/clang"
chmod +x "$T/inst/bin/clang"
bash "$ROOT/scripts/makedk.sh" "$SKEL" "$T/inst" "$T/out" >"$T/out5.log" 2>&1 || true
check "提示并自动下钻" grep -q '还套了一层' "$T/out5.log"

printf '\n通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
