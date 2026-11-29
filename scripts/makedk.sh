#!/usr/bin/env bash
# 把自编译的 LLVM 装进官方 NDK 骨架，产出一个解包即用的 aarch64 NDK。
#
# 用法: makedk.sh <官方NDK目录> <LLVM安装目录> <输出NDK目录>
# 环境变量: PACKAGE=0 跳过打 tar.xz；PREBUILT 宿主目录名，默认 linux-x86_64
set -euo pipefail

if [ $# -lt 3 ]; then
  sed -n '2,8p' "$0" >&2
  exit 1
fi

SRC=$(cd "$1" && pwd)
INST=$(cd "$2" && pwd)
DST=$3
PACKAGE=${PACKAGE:-1}
PREL=${PREBUILT:-linux-x86_64}
ARCHIVE_TOP=${ARCHIVE_TOP:-$(basename "$DST")}

[ -f "$SRC/source.properties" ] || { echo "不是 NDK 目录: $SRC" >&2; exit 1; }
[ -d "$INST/bin" ] || { echo "LLVM 安装目录里没有 bin/: $INST" >&2; exit 1; }
[ -x "$INST/bin/clang" ] || { echo "找不到 $INST/bin/clang" >&2; exit 1; }

echo "== 0) 复制官方骨架到 $DST"
rm -rf "$DST"
mkdir -p "$DST"
cp -a "$SRC/." "$DST/"

cd "$DST/toolchains/llvm/prebuilt/$PREL"

echo "== 1) 删除 x86_64 宿主可执行文件（保留 bash 包装脚本与符号链接）"
for f in bin/*; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  if head -c4 "$f" | od -An -tx1 | grep -q "7f 45 4c 46"; then rm -f "$f"; fi
done

echo "== 2) 安装自编译工具"
find bin -xtype l -delete
cp -a --remove-destination "$INST/bin/." bin/

echo "== 3) 删除宿主侧共享库，保留目标侧内容"
# prebuilt/lib 顶层的 libc++.so / libLLVM.so 之类都是 x86_64 宿主运行库，
# 在 aarch64 上加载不了。宿主工具是静态的，不需要它们。
# sysroot/ 与 lib/clang/ 里的是目标侧内容（各 ABI 的 sysroot、运行时），不动。
if [ -d "$INST/lib" ]; then
  cp -a --remove-destination "$INST/lib/." lib/
fi
for f in lib/*; do
  [ -f "$f" ] || continue
  if head -c4 "$f" | od -An -tx1 | grep -q "7f 45 4c 46"; then rm -f "$f"; fi
done
find lib -maxdepth 1 -xtype l -delete
rm -rf lib/liblldb* lib/libear lib/libscanbuild lib/python3.* 2>/dev/null || true

echo "== 4) 平台别名、python3 转发、多入口宿主识别补丁"
cd ../..
[ -e "prebuilt/linux-aarch64" ] || ln -s "$PREL" "prebuilt/linux-aarch64"
rm -rf "prebuilt/$PREL/python3"
mkdir -p "prebuilt/$PREL/python3/bin"
printf '#!/bin/sh\nexec python3 "$@"\n' > "prebuilt/$PREL/python3/bin/python3"
chmod +x "prebuilt/$PREL/python3/bin/python3"

cd "$DST"
if ! grep -q 'aarch64) HOST_ARCH=aarch64' build/tools/ndk_bin_common.sh; then
  sed -i 's/^  arm64) HOST_ARCH=arm64;;/  aarch64) HOST_ARCH=aarch64;;\n  arm64) HOST_ARCH=arm64;;/' \
    build/tools/ndk_bin_common.sh
fi
grep -q 'aarch64) HOST_ARCH=aarch64' build/tools/ndk_bin_common.sh \
  && echo "patched ndk_bin_common.sh"

python3 - "$DST/build/ndk-build" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
anchor = 'PROGDIR=$(dirname "$0")'
add = '''
if [ -z "$HOST_ARCH" ]; then
  case "$(uname -m)" in
    aarch64) HOST_ARCH=aarch64; export HOST_ARCH ;;
  esac
fi
'''
if 'HOST_ARCH=aarch64' not in s:
    if anchor not in s:
        sys.exit("ndk-build 里找不到锚点，未打补丁: %s" % p)
    s = s.replace(anchor, anchor + add, 1)
    open(p, 'w').write(s)
print('patched ndk-build')
PY

echo "== 5) Termux: CMAKE_HOST_SYSTEM_NAME 报 Android 时的宿主识别"
# 官方脚本只认 Linux/Darwin/Windows；在 Termux 里 CMAKE_HOST_SYSTEM_NAME 是
# Android，导致 ANDROID_HOST_TAG 为空、编译器路径退化成 prebuilt/bin/clang。
for f in build/cmake/android.toolchain.cmake build/cmake/android-legacy.toolchain.cmake; do
  if [ -f "$f" ]; then
    sed -i -E 's/STREQUAL "Linux"/MATCHES "Linux|Android"/g; s/STREQUAL Linux/MATCHES "Linux|Android"/g' "$f"
    grep -q 'MATCHES "Linux|Android"' "$f" && echo "patched $f"
  else
    echo "警告: 缺少 $f，跳过 Termux 宿主识别补丁" >&2
  fi
done

echo "== 6) 自检：宿主工具必须是静态链接"
for f in bin/*; do
  [ -f "$f" ] || continue
  [ "$(head -c4 "$f" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || continue
  if ldd "$f" >/dev/null 2>&1; then
    echo "$f 是动态链接，缺 aarch64 运行库会跑不起来" >&2
    exit 1
  fi
done

echo "== 7) 自检：prebuilt 的 bin/ 与 lib/ 顶层不能残留 x86_64 ELF"
# 注意只查顶层：sysroot/ 和 lib/clang/ 里本来就有 x86_64-linux-android
# 目标 ABI 的运行库，那是官方目标侧内容，不算宿主残留。
BAD=0
for f in bin/* lib/*; do
  [ -f "$f" ] || continue
  [ "$(head -c4 "$f" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ] || continue
  # ELF e_machine 在偏移 18，x86_64 是 0x003e（小端 3e 00）
  [ "$(od -An -tx1 -j18 -N2 "$f" | tr -d ' \n')" = "3e00" ] || continue
  echo "x86_64 ELF: $f" >&2
  BAD=1
done
[ "$BAD" = "0" ] || exit 1
echo "no x86_64 ELF in prebuilt bin/ and lib/"

echo "== 完成: $DST"
grep '^Pkg.Revision' source.properties || true

if [ "$PACKAGE" = "1" ]; then
  OUTTAR="$(dirname "$DST")/$ARCHIVE_TOP.tar.xz"
  echo "== 打包 $OUTTAR (顶层目录 $ARCHIVE_TOP)"
  tar -C "$(dirname "$DST")" --transform "s,^$(basename "$DST"),${ARCHIVE_TOP}," -cf - "$(basename "$DST")" \
    | xz -T0 -9 > "$OUTTAR"
  echo "MD5  $(md5sum "$OUTTAR" | cut -d' ' -f1)  $(du -h "$OUTTAR" | cut -f1)"
  echo "SHA256 $(sha256sum "$OUTTAR" | cut -d' ' -f1)"
fi
echo "MAKENDK_OK $DST"
