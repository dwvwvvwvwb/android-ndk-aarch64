#!/usr/bin/env bash
# 成品自检：版本串、宿主架构、x86_64 残留、CMake 工具链、ndk-build。
# 用法: verify.sh <NDK目录>
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NDK=$(cd "${1:?用法: verify.sh <NDK目录>}" && pwd)
BIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin

say() { printf '\n== %s\n' "$*"; }

say "clang 版本"
"$BIN/clang" --version
"$BIN/clang" --version | grep -q 'clang version 19\.'

say "宿主二进制架构"
for f in "$BIN/clang" "$BIN/lld"; do
  file -L "$f"
  file -L "$f" | grep -q 'ARM aarch64' || { echo "$f 不是 aarch64" >&2; exit 1; }
done

say "x86_64 ELF 残留（只查宿主 bin/ 与 lib/ 顶层）"
# sysroot/ 和 lib/clang/ 里的 x86_64-linux-android 运行库是官方目标侧内容，
# 供 x86_64 ABI 用，属于正常。
PREL=$NDK/toolchains/llvm/prebuilt/linux-x86_64
BAD=0
for f in "$PREL"/bin/* "$PREL"/lib/*; do
  [ -f "$f" ] || continue
  [ "$(head -c4 "$f" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || continue
  [ "$(od -An -tx1 -j18 -N2 "$f" | tr -d ' \n')" = "3e00" ] || continue
  echo "x86_64 ELF: $f" >&2
  BAD=1
done
[ "$BAD" = "0" ] || exit 1
echo "clean"

say "CMake 工具链：arm64 PIE"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cmake -S "$ROOT/tests" -B "$TMP/cmake" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-29 \
  -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$TMP/cmake" -j"$(nproc)" >/dev/null
file "$TMP/cmake/testbin" | grep -q 'ARM aarch64'
file "$TMP/cmake/libtest.so" | grep -q 'ARM aarch64'
echo "ok"

say "ndk-build：libhello.so + libc++_shared.so"
cp -a "$ROOT/tests/ndk-build" "$TMP/proj"
(cd "$TMP/proj" && ANDROID_NDK_HOME="$NDK" "$NDK/ndk-build" \
  NDK_PROJECT_PATH=. APP_BUILD_SCRIPT=jni/Android.mk NDK_APPLICATION_MK=jni/Application.mk >/dev/null)
ls "$TMP/proj/libs/arm64-v8a"
test -f "$TMP/proj/libs/arm64-v8a/libhello.so"
test -f "$TMP/proj/libs/arm64-v8a/libc++_shared.so"
echo "ok"

say "全部通过"
