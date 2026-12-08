#!/usr/bin/env bash
#
# LLVM 自举训练：用插桩 clang 再编一遍 LLVM/Clang 自身。
#
# 这是官方发布版的 PGO 训法 —— 几千个又大又深的 TU，覆盖前端、中端、后端、
# MC、TableGen 全链路。缺点是慢，只编 clang 目标 + X86/AArch64 也要一小时。
#
# 由 pgo.sh 调用（--with-llvm-bootstrap），也可以单独跑：
#   CLANG=/path/to/instrumented/clang CLANGXX=... \
#   LLVM_SRC=~/llvm-project training/llvm-bootstrap.sh
#
# 环境: LLVM_SRC(必填) CLANG CLANGXX JOBS BOOTSTRAP_OUT
set -euo pipefail

PROG=$(basename "$0")
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
CLANG=${CLANG:-clang}
CLANGXX=${CLANGXX:-clang++}
LLVM_SRC=${LLVM_SRC:-}
OUT=${BOOTSTRAP_OUT:-${LLVM_SRC:+$LLVM_SRC/../llvm-bootstrap}}
DRY=0

# 自举编哪些后端，决定会执行插桩 clang 的哪部分后端代码 —— 所以要和最终产物
# 一致，否则采到的 profile 在最终二进制里匹配不到。默认继承调用方的 TARGETS。
#
# 但仍要补上本机后端：LLVM 的 CMake 在 host 架构不在 LLVM_TARGETS_TO_BUILD 里
# 时会把 LLVM_DEFAULT_TARGET_TRIPLE 置空（配置能过，产物那个 clang 却报
# Target: unknown）。
host_llvm_target() {
  case $(uname -m) in
    x86_64|amd64)         echo X86 ;;
    aarch64|arm64)        echo AArch64 ;;
    armv7*|armv8l|armv6*) echo ARM ;;
    *)                    echo "" ;;
  esac
}
if [ -z "${BOOTSTRAP_TARGETS:-}" ]; then
  _t=${TARGETS:-AArch64;ARM}
  _h=$(host_llvm_target)
  if [ -n "$_h" ]; then
    case ";$_t;" in
      *";$_h;"*) BOOTSTRAP_TARGETS=$_t ;;
      *)         BOOTSTRAP_TARGETS="$_t;$_h" ;;
    esac
  else
    BOOTSTRAP_TARGETS=$_t
  fi
fi
TARGETS=$BOOTSTRAP_TARGETS

say()  { printf '[%s] %s\n' "$PROG" "$*"; }
warn() { printf '[%s] 警告: %s\n' "$PROG" "$*" >&2; }
die()  { printf '[%s] 错误: %s\n' "$PROG" "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY=1 ;;
    --jobs) JOBS=${2:?}; shift ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

[ -n "$LLVM_SRC" ] || die "需要 LLVM_SRC=<llvm-project 目录>"
[ -f "$LLVM_SRC/llvm/CMakeLists.txt" ] || die "$LLVM_SRC 下没有 llvm/CMakeLists.txt"
[ -n "$OUT" ] || die "需要 BOOTSTRAP_OUT"
command -v "$CLANGXX" >/dev/null 2>&1 || die "找不到 $CLANGXX"

if ! "$CLANGXX" --version 2>/dev/null | head -1 | grep -qi clang; then
  die "$CLANGXX 不是 clang，自举没有意义"
fi

say "插桩 clang: $("$CLANGXX" --version | head -1)"
say "构建目录: $OUT   目标: clang（后端 $TARGETS）"

LINKER=()
# 不能只看 `command -v ld.lld`：
#   - 只装了 lld-19 时，命令叫 ld.lld-19，ld.lld 这个链接位很可能没建；
#   - 反过来，链接位建了、底层包没装全，CMake 也会一直跑到
#     HandleLLVMOptions 才报 "Host compiler does not support '-fuse-ld=lld'"。
# 直接编一个最小程序探一次，几十秒的事，比跑到一半炸强。
if command -v ld.lld >/dev/null 2>&1; then
  probe=$(mktemp -d)
  printf 'int main(void){return 0;}\n' > "$probe/t.c"
  if "$CLANG" -fuse-ld=lld "$probe/t.c" -o "$probe/t" >/dev/null 2>&1; then
    LINKER=(-DLLVM_USE_LINKER=lld)
  else
    echo "  [注意] ld.lld 在 PATH 里，但 -fuse-ld=lld 编不过最小程序；这次用默认 linker" >&2
  fi
  rm -rf "$probe"
fi

# lld 也是插桩的（如果 PATH 里有），链接动作同样会写 profile，算白送的训练量。
cmd=(cmake -G Ninja -S "$LLVM_SRC/llvm" -B "$OUT"
  -DCMAKE_BUILD_TYPE=Release
  # 显式清掉宿主环境继承的 CFLAGS/CXXFLAGS：shell 里若有 `-g`，每个 TU 都会带
  # 一整套 debug_info，自举这一遍白写几十 GB，对 profile 精度毫无帮助。
  -DCMAKE_C_FLAGS=-g0 -DCMAKE_CXX_FLAGS=-g0
  -DCMAKE_C_COMPILER="$CLANG" -DCMAKE_CXX_COMPILER="$CLANGXX"
  -DLLVM_ENABLE_PROJECTS=clang
  -DLLVM_TARGETS_TO_BUILD="$TARGETS"
  -DLLVM_ENABLE_ASSERTIONS=OFF
  -DLLVM_ENABLE_LTO=OFF -DBUILD_SHARED_LIBS=OFF
  -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF
  -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF
  -DLLVM_BUILD_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF
  ${LINKER[@]+"${LINKER[@]}"})

if [ "$DRY" = 1 ]; then
  printf '  $ %s\n' "${cmd[*]}"
  printf '  $ cmake --build %s --target clang -j %s\n' "$OUT" "$JOBS"
  exit 0
fi

mkdir -p "$OUT"
"${cmd[@]}"
cmake --build "$OUT" --target clang -j "$JOBS"

say "完成：$OUT/bin/clang-*"
