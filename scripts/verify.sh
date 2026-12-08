#!/usr/bin/env bash
#
# 成品自检：版本串、宿主架构、x86_64 残留、静态链接、CMake 工具链、ndk-build。
#
# 用法: verify.sh <NDK目录> [--quick]
#   --quick  只做静态检查（不需要 cmake / make / 宿主是 aarch64）
#
# 注意：CMake 与 ndk-build 两项需要真的编译，只能在 aarch64 机器上跑；
# 在 x86_64 上自检会在这两项之前失败，属正常——用 --quick 跳过即可。
set -euo pipefail

NDK_IN=${1:?用法: verify.sh <NDK目录> [--quick]}
QUICK=${2:-}
[ "$NDK_IN" = "--quick" ] && { QUICK=--quick; NDK_IN=${2:?用法: verify.sh <NDK目录> [--quick]}; }

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NDK=$(cd "$NDK_IN" 2>/dev/null && pwd) || {
  echo "失败: 目录不存在: $NDK_IN" >&2
  exit 1
}
command -v file >/dev/null 2>&1 || { echo "需要 file 命令（file(1)）" >&2; exit 1; }

say() { printf '\n== %s\n' "$*"; }
die() { echo "失败: $*" >&2; exit 1; }
is_elf() { [ "$(head -c4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; }
elf_machine() {
  local m
  m=$(od -An -tx1 -j18 -N2 "$1" 2>/dev/null | tr -d ' \n') || { echo unknown; return; }
  case $m in 3e00) echo x86_64;; b700) echo aarch64;; 0300) echo i386;; *) echo "other:$m";; esac
}

# prebuilt 目录名可能被改成 linux-aarch64，两种都接受
PREL=
for c in linux-x86_64 linux-aarch64; do
  [ -d "$NDK/toolchains/llvm/prebuilt/$c/bin" ] && { PREL=$c; break; }
done
[ -n "$PREL" ] || die "$NDK 下没有 toolchains/llvm/prebuilt/*/bin"
BIN=$NDK/toolchains/llvm/prebuilt/$PREL/bin

say "基本信息"
sed -n 's/^Pkg.Revision *= */Pkg.Revision = /p' "$NDK/source.properties" || die "缺 source.properties"
echo "prebuilt 目录: $PREL"
[ -f "$NDK/BUILD-INFO.txt" ] && echo "BUILD-INFO.txt: 有" || echo "BUILD-INFO.txt: 缺（建议重新打包生成）"

# 宿主不是 aarch64 时，产物里的 clang 跑不起来（exec format error）。
# 这时所有"执行二进制"的检查退化成静态检查，别把它当成包有问题。
HOST=$(uname -m)
CAN_EXEC=0
case $HOST in aarch64 | arm64) CAN_EXEC=1 ;; esac

# 有没有 PT_INTERP 段 → 是否依赖动态 loader。比 ldd 可靠：
# ldd 是"试运行"，宿主架构不对时只会失败，看不出到底动没动态。
is_dynamic() {
  if command -v readelf >/dev/null 2>&1; then
    readelf -l "$1" 2>/dev/null | grep -q 'INTERP'
  else
    ldd "$1" 2>/dev/null | grep -q '=>'
  fi
}

say "clang 版本与宿主架构"
VER=
if [ "$CAN_EXEC" = 1 ]; then
  "$BIN/clang" --version | head -2
  VER=$("$BIN/clang" --version | head -1)
  # 交叉构建时 host 后端不在 LLVM_TARGETS_TO_BUILD 里，LLVM 会把
  # LLVM_DEFAULT_TARGET_TRIPLE 置空，clang 报 "Target: unknown"：
  # 不显式 --target 时的行为就依赖运行时探测，CMake/构建系统会踩坑。
  TV=$("$BIN/clang" --version | sed -n 's/^Target: *//p' | head -1)
  case ${TV:-unknown} in
    ""|unknown) die "clang 的默认 target 是空的（Target: unknown）——构建时没设 LLVM_DEFAULT_TARGET_TRIPLE（pgo.sh 已修，见 docs/pgo-bolt.md）" ;;
  esac
  echo "  默认 target: $TV"
else
  # 宿主跑不了 aarch64 二进制时，别去 grep 二进制里的版本串：
  # clang 的 --version 是运行时把 "clang version " 和 "19.1.7" 两个常量拼起来的，
  # 它们不一定相邻，grep 匹配不到完整串。改从安装元数据推断。
  echo "宿主 $HOST 无法执行 aarch64 二进制，版本取自安装元数据"
  LIBDIR=$NDK/toolchains/llvm/prebuilt/$PREL/lib
  VF=$LIBDIR/cmake/llvm/LLVMConfigVersion.cmake
  if [ -f "$VF" ]; then
    VNUM=$(sed -n 's/^set(PACKAGE_VERSION "\([0-9][0-9.a-zA-Z]*\)")$/\1/p' "$VF" | head -1 || true)
    [ -n "$VNUM" ] && VER="clang version $VNUM"
  fi
  if [ -z "$VER" ]; then
    # LLVM_INSTALL_TOOLCHAIN_ONLY=ON 时不装完整 cmake 包，上面那个文件可能没有。
    # 退而用资源目录名：NDK 里 lib/clang/<major>/ 的 <major> 就是 clang 的 major 版本。
    CLMAJ=
    for d in "$LIBDIR"/clang/*/; do
      [ -d "$d" ] && { CLMAJ=$(basename "$d"); break; }
    done
    [ -n "$CLMAJ" ] && VER="clang version $CLMAJ.x（来自 lib/clang/$CLMAJ 资源目录）"
  fi
  echo "  ${VER:-<无法确定>}"
fi

if [ -n "$VER" ]; then
  printf '%s' "$VER" | grep -q 'clang version 19\.' || die "clang 版本不是 19.x（读到: $VER）"
else
  echo "  提示: 拿不到版本串（非 aarch64 宿主，且没有 LLVMConfigVersion.cmake / lib/clang/*），此处不判失败"
  echo "        到 aarch64 上跑 scripts/verify.sh <NDK> 可确认；或看 BUILD-INFO.txt"
fi
for t in clang clang++ lld ld.lld llvm-ar llvm-strip llvm-objcopy llvm-nm; do
  [ -e "$BIN/$t" ] || die "缺工具: bin/$t"
  file -L "$BIN/$t" | grep -q 'ARM aarch64' || die "bin/$t 不是 aarch64: $(file -L "$BIN/$t")"
done
echo "ok（clang / lld / binutils 均为 aarch64）"

say "宿主工具静态链接"
BAD=0
for f in "$BIN"/*; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  is_elf "$f" || continue
  is_dynamic "$f" && { echo "  动态链接: ${f##*/}" >&2; BAD=1; }
done
[ "$BAD" = 0 ] || die "bin/ 里有动态链接的宿主工具，换到别的机器会缺运行库"
echo "ok"

say "x86_64 ELF 残留（宿主目录顶层）"
# sysroot/ 与 lib/clang/ 里的 x86_64-linux-android 运行库是官方目标侧内容，属正常，不查。
BAD=0
for dir in "$NDK/toolchains/llvm/prebuilt/$PREL/bin" "$NDK/toolchains/llvm/prebuilt/$PREL/lib" \
           "$NDK/prebuilt/$PREL/bin" "$NDK/shader-tools/$PREL"; do
  [ -d "$dir" ] || continue
  for f in "$dir"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    is_elf "$f" || continue
    if [ "$(elf_machine "$f")" = x86_64 ]; then
      echo "  x86_64 ELF: ${f#"$NDK"/}" >&2; BAD=1
    fi
  done
done
[ "$BAD" = 0 ] || die "还有 x86_64 宿主二进制残留，在 aarch64 上会 exec format error"
echo "clean"

say "python3 转发"
PYP=$NDK/toolchains/llvm/prebuilt/$PREL/python3/bin/python3
[ -x "$PYP" ] || die "缺 $PYP"
head -2 "$PYP" | grep -q 'exec python3' || echo "  提示: python3 不是转发 shim，可能是官方 x86_64 版"
echo "ok"

say "缺失工具清单"
if [ -f "$NDK/MISSING-TOOLS.txt" ]; then
  awk '/^## /{sec=$0} /^  [a-zA-Z]/{c[sec]++} END{for (s in c) printf "  %-58s %d 项\n", s, c[s]}' \
    "$NDK/MISSING-TOOLS.txt"
  echo "  （完整列表见 MISSING-TOOLS.txt）"
else
  echo "  警告: 没有 MISSING-TOOLS.txt（旧版本打出来的包），无法核对少了什么"
fi

if [ "$QUICK" = "--quick" ]; then
  say "静态检查通过（--quick：跳过 CMake / ndk-build 实编）"
  echo "  实编只能在 aarch64 上做：ssh 到设备或 Termux 里跑 scripts/verify.sh <NDK目录>"
  exit 0
fi

if [ "$CAN_EXEC" = 0 ]; then
  say "跳过 CMake / ndk-build：宿主是 $HOST，跑不了包里的 aarch64 clang"
  echo "  静态检查已通过；实编请到 aarch64 机器（或 Termux）上跑，且不要加 --quick"
  exit 0
fi

if ! command -v cmake >/dev/null 2>&1; then
  say "跳过 CMake / ndk-build：没装 cmake"
  exit 0
fi

say "CMake 工具链：arm64 PIE + 共享库"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cmake -S "$ROOT/tests" -B "$TMP/cmake" \
  -DCMAKE_TOOLCHAIN_FILE="$NDK/build/cmake/android.toolchain.cmake" \
  -DANDROID_ABI=arm64-v8a \
  -DANDROID_PLATFORM=android-29 \
  -DCMAKE_BUILD_TYPE=Release >/dev/null
cmake --build "$TMP/cmake" -j"$(nproc)" >/dev/null
file "$TMP/cmake/testbin" | grep -q 'ARM aarch64' || die "CMake 产物不是 aarch64"
file "$TMP/cmake/libtest.so" | grep -q 'ARM aarch64' || die "共享库产物不是 aarch64"
echo "ok"

say "ndk-build：libhello.so + libc++_shared.so"
command -v make >/dev/null 2>&1 || echo "  提示: 系统里没有 make。本包已删掉官方自带的 x86_64 make，ndk-build 需要系统 make。"
cp -a "$ROOT/tests/ndk-build" "$TMP/proj"
( cd "$TMP/proj" && ANDROID_NDK_HOME="$NDK" "$NDK/ndk-build" \
    NDK_PROJECT_PATH=. APP_BUILD_SCRIPT=jni/Android.mk NDK_APPLICATION_MK=jni/Application.mk >/dev/null )
ls "$TMP/proj/libs/arm64-v8a"
test -f "$TMP/proj/libs/arm64-v8a/libhello.so"      || die "没产出 libhello.so"
test -f "$TMP/proj/libs/arm64-v8a/libc++_shared.so" || die "没产出 libc++_shared.so"
echo "ok"

say "全部通过"
