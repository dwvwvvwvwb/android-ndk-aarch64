#!/usr/bin/env bash
# 路线 B：在 aarch64 Linux 本机原生编译 clang + lld（已走通，约 4 小时（-j5））。
# 这条路线是历史路线，慢且依赖 zig 的自定义链接器；有条件请用 build-llvm-cross.sh。
#
# 用法: build-llvm-native.sh [llvm-project 源码目录]
# 环境变量: SRC BUILD PREFIX JOBS CC CXX TARGETS TOOLCHAIN_ONLY
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)

SRC=${SRC:-${1:-"$ROOT/llvm-project"}}
BUILD=${BUILD:-$ROOT/llvm-build}
PREFIX=${PREFIX:-$ROOT/llvm-install}
JOBS=${JOBS:-3}
CC=${CC:-cc}
CXX=${CXX:-c++}
TARGETS=${TARGETS:-AArch64;ARM;X86;RISCV;WebAssembly}
TOOLCHAIN_ONLY=${TOOLCHAIN_ONLY:-1}
VENDOR=${CLANG_VENDOR:-Android NDK r28b aarch64 repack}

LLVM_SRC=$SRC/llvm
[ -f "$LLVM_SRC/CMakeLists.txt" ] || {
  echo "找不到 $LLVM_SRC/CMakeLists.txt，第一个参数给 llvm-project 根目录" >&2
  exit 1
}

echo "== 配置 (CC=$CC CXX=$CXX)"
cmake -G Ninja -S "$LLVM_SRC" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$CC" \
  -DCMAKE_CXX_COMPILER="$CXX" \
  -DCMAKE_ASM_COMPILER="$CC" \
  -DCMAKE_C_FLAGS_RELEASE="-O2 -DNDEBUG" \
  -DCMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_SKIP_INSTALL_RPATH=TRUE \
  -DLLVM_ENABLE_PROJECTS="clang;lld" \
  -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
  -DLLVM_ENABLE_ZLIB=OFF \
  -DLLVM_ENABLE_ZSTD=OFF \
  -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_ENABLE_LIBEDIT=OFF \
  -DLLVM_ENABLE_TERMINFO=OFF \
  -DLLVM_ENABLE_CURL=OFF \
  -DLLVM_ENABLE_FFI=OFF \
  -DLLVM_ENABLE_LIBPFM=OFF \
  -DLLVM_ENABLE_LTO=OFF \
  -DLLVM_ENABLE_MODULES=OFF \
  -DLLVM_ENABLE_ASSERTIONS=OFF \
  -DBUILD_SHARED_LIBS=OFF \
  -DLLVM_INSTALL_TOOLCHAIN_ONLY="$TOOLCHAIN_ONLY" \
  -DLLVM_BUILD_LLVM_DYLIB=OFF \
  -DLLVM_LINK_LLVM_DYLIB=OFF \
  -DLLVM_INCLUDE_TESTS=OFF \
  -DLLVM_INCLUDE_EXAMPLES=OFF \
  -DLLVM_INCLUDE_BENCHMARKS=OFF \
  -DLLVM_INCLUDE_DOCS=OFF \
  -DLLVM_BUILD_TESTS=OFF \
  -DLLVM_BUILD_EXAMPLES=OFF \
  -DLLVM_BUILD_BENCHMARKS=OFF \
  -DCLANG_INCLUDE_TESTS=OFF \
  -DCLANG_BUILD_TESTS=OFF \
  -DCLANG_ENABLE_ARCMT=OFF \
  -DLLVM_PARALLEL_LINK_JOBS=1 \
  -DCLANG_VENDOR="$VENDOR" \
  -DCLANG_REPOSITORY_STRING="https://android.googlesource.com/toolchain/llvm-project" \
  -DBUG_REPORT_URL="https://github.com/android-ndk/ndk/issues" \
  -DLLVM_VERSION_SUFFIX=""

echo "== 编译 (-j$JOBS)"
cmake --build "$BUILD" --target install -j"$JOBS"

echo "LLVM_INSTALLED $PREFIX"
echo "下一步: scripts/makedk.sh <官方NDK> $PREFIX <输出目录>"
