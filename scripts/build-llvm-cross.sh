#!/usr/bin/env bash
# 路线 A：在 x86_64 PC 上用交叉 GCC 编译静态 aarch64-musl 的 clang + lld。
#
# 前置：
#   1. musl.cc 的 aarch64-linux-musl-cross（或等价交叉 GCC），
#      通过 CROSS_PREFIX 指向其 bin/ 前缀，例如
#      CROSS_PREFIX=/opt/aarch64-linux-musl-cross/bin/aarch64-linux-musl-
#   2. 宿主 LLVM 19 的 llvm-tblgen-19 / clang-tblgen-19（tablegen 必须宿主运行，
#      版本必须与源码对齐，否则生成的 .inc 不兼容）。
#   3. llvm-project 源码，提交建议 3b5e7c83a6e226d5bd7ed2e9b67449b64812074c。
#
# 用法: build-llvm-cross.sh [llvm-project 源码目录]
# 环境变量: SRC BUILD PREFIX JOBS CROSS_PREFIX TARGETS TOOLCHAIN_ONLY
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)

SRC=${SRC:-${1:-"$ROOT/llvm-project"}}
BUILD=${BUILD:-$ROOT/llvm-build}
PREFIX=${PREFIX:-$ROOT/llvm-install}
JOBS=${JOBS:-$(nproc)}
CROSS_PREFIX=${CROSS_PREFIX:-}
TARGETS=${TARGETS:-AArch64;ARM;X86;RISCV;WebAssembly}
# 1 = 不安装 libLLVM*.a、头文件、CMake 配置（NDK 用不到，能省几百 MB）
# 如果之后发现缺某个 .a 或头文件，设 TOOLCHAIN_ONLY=0 重来
TOOLCHAIN_ONLY=${TOOLCHAIN_ONLY:-1}
# 版本串里的厂商字段。官方是 "Android (13324770, +pgo, +bolt, +lto, +mlgo, ...)"，
# 但那描述的是官方那份二进制；本包没做 PGO/BOLT/LTO，照抄会误导解析版本串的构建系统。
VENDOR=${CLANG_VENDOR:-Android NDK r28b aarch64 repack}

LLVM_SRC=$SRC/llvm
[ -f "$LLVM_SRC/CMakeLists.txt" ] || {
  echo "找不到 $LLVM_SRC/CMakeLists.txt，第一个参数给 llvm-project 根目录" >&2
  exit 1
}

if [ -z "$CROSS_PREFIX" ]; then
  echo "用 CROSS_PREFIX 指定交叉工具链前缀（如 .../aarch64-linux-musl-）" >&2
  exit 1
fi
CC_BIN=${CROSS_PREFIX}gcc
CXX_BIN=${CROSS_PREFIX}g++
for f in "$CC_BIN" "$CXX_BIN"; do
  [ -x "$f" ] || { echo "缺少交叉编译器: $f" >&2; exit 1; }
done

# tablegen：优先 PATH 里的带版本号名字，再退回 -19 后缀的显式路径
TBLGEN=${LLVM_TABLEGEN:-$(command -v llvm-tblgen-19 || command -v llvm-tblgen || true)}
CTBLGEN=${CLANG_TABLEGEN:-$(command -v clang-tblgen-19 || command -v clang-tblgen || true)}
for f in "$TBLGEN" "$CTBLGEN"; do
  [ -n "$f" ] && [ -x "$f" ] || {
    echo "缺少宿主 tablegen（llvm-tblgen-19 / clang-tblgen-19）" >&2
    exit 1
  }
done
"$TBLGEN" --version | grep -q 'version 19\.' || echo "警告: llvm-tblgen 不是 19.x，可能生成不兼容的 .inc" >&2

# 注意：这里显式设 LLVM_BUILD_STATIC=OFF（不是不写）。
# 它会让 clang/tools/c-index-test 走 `if(LLVM_BUILD_STATIC)` 分支，去链接
# target `libclang_static`；而 LLVM_ENABLE_PIC=OFF 时 libclang 只会以 STATIC 类型
# 建成单个 target `libclang`，`libclang_static` 根本不存在 —— CMake 于是把它当
# 裸库名，生成 -llibclang_static，链接器去找 liblibclang_static.a，必然失败。
# 写成 OFF 而不是省略：CMake 不会删除缓存里旧的 ON，省略等于没改。
# 静态链接由 CMAKE_EXE_LINKER_FLAGS=-static + 只找 .a 后缀保证。
echo "== 配置"
cmake -G Ninja -S "$LLVM_SRC" -B "$BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_SYSTEM_NAME=Linux \
  -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
  -DCMAKE_C_COMPILER="$CC_BIN" \
  -DCMAKE_CXX_COMPILER="$CXX_BIN" \
  -DCMAKE_ASM_COMPILER="$CC_BIN" \
  -DCMAKE_C_FLAGS_RELEASE="-O2 -DNDEBUG" \
  -DCMAKE_CXX_FLAGS_RELEASE="-O2 -DNDEBUG" \
  -DCMAKE_EXE_LINKER_FLAGS="-static" \
  -DCMAKE_FIND_LIBRARY_SUFFIXES=".a" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_SKIP_INSTALL_RPATH=TRUE \
  -DLLVM_TABLEGEN="$TBLGEN" \
  -DCLANG_TABLEGEN="$CTBLGEN" \
  -DLLVM_ENABLE_PROJECTS="clang;lld" \
  -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
  -DLLVM_TARGET_ARCH=AArch64 \
  -DBUILD_SHARED_LIBS=OFF \
  -DLLVM_INSTALL_TOOLCHAIN_ONLY="$TOOLCHAIN_ONLY" \
  -DLLVM_BUILD_STATIC=OFF \
  -DLLVM_ENABLE_PIC=OFF \
  -DLLVM_ENABLE_LTO=OFF \
  -DLLVM_ENABLE_ZLIB=OFF \
  -DLLVM_ENABLE_ZSTD=OFF \
  -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_ENABLE_LIBEDIT=OFF \
  -DLLVM_ENABLE_TERMINFO=OFF \
  -DLLVM_ENABLE_CURL=OFF \
  -DLLVM_ENABLE_FFI=OFF \
  -DLLVM_ENABLE_LIBPFM=OFF \
  -DLLVM_ENABLE_MODULES=OFF \
  -DLLVM_ENABLE_ASSERTIONS=OFF \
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

echo "== 结果"
find "$PREFIX/bin" -maxdepth 1 -type f -exec file {} + | grep -v 'ARM aarch64' || true
echo "LLVM_INSTALLED $PREFIX"
echo "下一步: scripts/makedk.sh <官方NDK> $PREFIX <输出目录>"
