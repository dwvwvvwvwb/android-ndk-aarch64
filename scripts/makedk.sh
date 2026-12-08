#!/usr/bin/env bash
#
# 把自编译的 LLVM 装进官方 NDK 骨架，产出一个解包即用的 aarch64 NDK。
#
# 用法: makedk.sh <官方NDK目录> <LLVM安装目录> <输出NDK目录>
#
# 环境变量:
#   PACKAGE=0        跳过打 tar.xz（只出目录）
#   PREBUILT=...     宿主 prebuilt 目录名，默认 linux-x86_64（故意不改名，见 docs/packaging.md）
#   ARCHIVE_TOP=...  tar 顶层目录名，默认与输出目录同名
#   STRIP_EXTRA=0    保留 NDK 用不到的 LLVM 内部工具（opt / llc / llvm-tblgen ...）
#   LLVM_COMMIT=...  BUILD-INFO 里记 LLVM 源码 commit（profile 必须和它是同一份）
#   PROFILE=...      BUILD-INFO 里记 PGO profile 的来源（文件名或发布 URL）
#   PGO_TRAIN_HOST=... 训练宿主描述，可选（如 aarch64/Termux）
#
# 退出码: 0 成功；非 0 表示输入或自检有问题，此时不要发布产物。
set -euo pipefail

PROG=$(basename "$0")
die() { echo "[$PROG] 错误: $*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

[ $# -ge 3 ] || {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit 1
}

REPO=$(cd "$(dirname "$0")/.." && pwd)
SRC=$(cd "$1" 2>/dev/null && pwd) || die "官方 NDK 目录不存在: $1"

# 兼容旧布局：解包后目标目录下还套了一层 android-ndk-r28b/
if [ ! -f "$SRC/source.properties" ]; then
  cands=()
  for p in "$SRC"/*/source.properties; do
    [ -f "$p" ] && cands+=("$(dirname "$p")")
  done
  if [ "${#cands[@]}" = 1 ]; then
    echo "提示: $SRC 下还套了一层，自动改用 ${cands[0]}"
    SRC=${cands[0]}
  elif [ "${#cands[@]}" -gt 1 ]; then
    die "$SRC 下有多个 NDK 目录，请直接指定其中一个: ${cands[*]}"
  fi
fi
INST=$(cd "$2" 2>/dev/null && pwd) || die "LLVM 安装目录不存在: $2"
DST=$(realpath -m "$3")
PACKAGE=${PACKAGE:-1}
PREL=${PREBUILT:-linux-x86_64}
ARCHIVE_TOP=${ARCHIVE_TOP:-$(basename "$DST")}
STRIP_EXTRA=${STRIP_EXTRA:-1}

# ---------------------------------------------------------------- 输入校验

[ -f "$SRC/source.properties" ] || die "不是 NDK 目录（缺 source.properties）: $SRC"
[ -d "$INST/bin" ]              || die "LLVM 安装目录里没有 bin/: $INST"
[ -x "$INST/bin/clang" ]        || die "找不到可执行的 $INST/bin/clang"
[ -d "$SRC/toolchains/llvm/prebuilt/$PREL/bin" ] \
  || die "官方 NDK 里没有 toolchains/llvm/prebuilt/$PREL/bin（要用官方 linux 版骨架）"

# 输出目录保护：这里一旦 rm -rf 不可逆
# 注意只拒 $HOME 本身，不拒它的子目录——正常用法就是输出到 ~/android-ndk-aarch64/out/
case $DST in
  /|"$HOME"|"$REPO") die "拒绝把输出目录设为 $DST" ;;
esac
case "$REPO" in "$DST"/*) die "输出目录 $DST 包含了仓库本身" ;; esac
[ "$DST" != "$SRC" ] && [ "$DST" != "$INST" ] || die "输出目录不能与输入目录相同"
case "$SRC"  in "$DST"/*) die "输出目录 $DST 包含了输入 NDK $SRC" ;; esac
case "$DST"  in "$SRC"/*) die "输出目录 $DST 在输入 NDK 里面（cp -a 会把骨架复制进它自己）" ;; esac
case "$INST" in "$DST"/*) die "输出目录 $DST 包含了 LLVM 安装目录 $INST" ;; esac

# ---------------------------------------------------------------- ELF 工具

is_elf() { [ "$(head -c4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; }

# 是否依赖动态 loader。用 PT_INTERP 判定，而不是 ldd：
# 在 x86_64 上 ldd 对 aarch64 二进制只会失败，动态/静态都看不出区别。
is_dynamic() {
  if command -v readelf >/dev/null 2>&1; then
    readelf -l "$1" 2>/dev/null | grep -q 'INTERP'
  else
    ldd "$1" 2>/dev/null | grep -q '=>'
  fi
}

elf_machine() {  # 读 e_machine（偏移 18，2 字节小端，ELF32/ELF64 同位置）
  local m
  m=$(od -An -tx1 -j18 -N2 "$1" 2>/dev/null | tr -d ' \n') || { echo unknown; return; }
  case $m in
    3e00) echo x86_64 ;;
    b700) echo aarch64 ;;
    0300) echo i386 ;;
    *)    echo "other:$m" ;;
  esac
}

# 只删“确实是 x86_64 ELF”的文件；aarch64 ELF、脚本、.a 存档、符号链接都留着
rm_x86_64_elfs() {
  local f n=0
  for f in "$@"; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    is_elf "$f" || continue
    [ "$(elf_machine "$f")" = x86_64 ] || continue
    rm -f "$f"; n=$((n + 1))
  done
  echo "  删除 $n 个 x86_64 ELF"
}

list_dir() { ( cd "$1" 2>/dev/null && ls -A ) | sort; }

# 宿主工具在 install 时不 strip（CMake 的 install 规则不 strip），带 debug_info
# 的 clang 三四百 MB，tar.xz 跟着大近一倍，运行时却一点用不上。这里对骨架里
# 的宿主 ELF 统一瘦身。
#
# 打包通常在 x86_64 上做，而包里的 llvm-strip 是 aarch64 二进制：有执行位、但
# 执行时 exec format error。所以「有执行位」不等于「能用」，必须真跑一次。
# 顺序：显式 STRIP > 宿主 llvm-strip（跨架构，最稳）> 系统 strip > 包内 llvm-strip
# （只有在 aarch64 本机打包时它才跑得起来）。
STRIP=${STRIP:-}
pick_strip() {
  local c
  for c in "${STRIP:-}" \
           "$(command -v llvm-strip 2>/dev/null || true)" \
           /usr/lib/llvm-*/bin/llvm-strip \
           "$(command -v strip 2>/dev/null || true)" \
           "$PREB/bin/llvm-strip"; do
    [ -n "$c" ] && [ -x "$c" ] || continue
    "$c" --version >/dev/null 2>&1 || continue
    STRIP=$c; return 0
  done
  return 1
}

strip_host_elfs() {  # $@=候选文件
  local f n=0 bad=0 first=
  if ! pick_strip; then
    echo "  没有可用的 strip，跳过（包会偏大）"
    return 0
  fi
  for f in "$@"; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    is_elf "$f"       || continue
    [ "$(elf_machine "$f")" = aarch64 ] || continue
    if "$STRIP" --strip-unneeded "$f" 2>/tmp/.makedk-strip.$$; then
      n=$((n + 1))
    else
      bad=$((bad + 1))
      [ -n "$first" ] || first=$(head -1 /tmp/.makedk-strip.$$ 2>/dev/null || true)
    fi
  done
  rm -f "/tmp/.makedk-strip.$$"
  echo "  strip $n 个 aarch64 ELF（$STRIP）"
  if [ "$bad" != 0 ]; then
    echo "  [注意] $bad 个未能 strip：${first:-无输出}"
    echo "         $STRIP 多半不支持 aarch64，换宿主 llvm-strip 或加 STRIP=<路径>"
  fi
}

# ---------------------------------------------------------------- 0) 复制骨架

say "0) 复制官方骨架到 $DST"
rm -rf "$DST"
mkdir -p "$DST"
cp -a "$SRC/." "$DST/"

PREB=$DST/toolchains/llvm/prebuilt/$PREL
[ -d "$PREB" ] || die "复制后找不到 $PREB"

# 替换之前先记下官方清单，最后用来生成 MISSING-TOOLS.txt
TMPD=$(mktemp -d)
trap 'rm -rf "$TMPD"' EXIT
list_dir "$PREB/bin"                 > "$TMPD/bin.orig"
list_dir "$DST/prebuilt/$PREL/bin"   > "$TMPD/pre.orig"
list_dir "$DST/shader-tools/$PREL"   > "$TMPD/shader.orig"

cd "$PREB"

# ---------------------------------------------------------------- 1) 清掉宿主 x86_64 工具

say "1) 删除 toolchains 里的 x86_64 宿主可执行文件（bash 包装脚本与符号链接保留）"
# shellcheck disable=SC2086
rm_x86_64_elfs bin/*

# ---------------------------------------------------------------- 2) 装入自编工具

say "2) 安装自编译工具到 bin/ 并补齐符号链接"
find bin -xtype l -delete                        # 官方留下的悬空链接先清掉
cp -a --remove-destination "$INST/bin/." bin/    # --remove-destination: 不顺着旧链接写到别处

# 这些链接官方包里有，但 LLVM 的 install 规则不一定都给（或已被第 1 步删掉）
ensure_link() {  # $1=链接名 $2=目标
  [ -e "bin/$2" ] || return 0
  [ -e "bin/$1" ] && return 0
  ln -s "$2" "bin/$1"
  echo "  link bin/$1 -> $2"
}
for pair in "clang-19 clang" "clang++-19 clang" "clang++ clang" \
            "ld.lld lld" "ld64.lld lld" "lld-link lld" "wasm-ld lld" \
            "llvm-strip llvm-objcopy" "llvm-addr2line llvm-symbolizer"; do
  # shellcheck disable=SC2086
  ensure_link $pair
done

# 没编进来的组件：把残留的包装脚本一起删掉，免得报“找不到 clang-tidy”这种莫名其妙的错
for stale in clang-tidy clang-tidy.sh clangd lldb lldb.sh lldb-server lldb-argdumper \
             llvm-bolt merge-fdata; do
  [ -e "bin/$stale" ] && { rm -f "bin/$stale"; echo "  rm bin/$stale"; }
done

# NDK 构建流程用不到的 LLVM 内部工具，留着只是变大
if [ "$STRIP_EXTRA" = "1" ]; then
  for t in llvm-tblgen clang-tblgen opt llc llvm-mc llvm-diff llvm-bcanalyzer \
           bugpoint llvm-rtdyld llvm-jitlink llvm-jitlink-executor llvm-c-test; do
    rm -f "bin/$t" 2>/dev/null || true
  done
fi

# shellcheck disable=SC2086
strip_host_elfs bin/*

# ---------------------------------------------------------------- 3) lib

say "3) 覆盖 lib/ 并删除宿主侧共享库（sysroot、lib/clang 里的目标侧内容不动）"
if [ -d "$INST/lib" ]; then
  cp -a --remove-destination "$INST/lib/." lib/
fi
# shellcheck disable=SC2086
rm_x86_64_elfs lib/*          # 只查顶层：libc++.so / libLLVM.so 这类宿主运行库
find lib -maxdepth 1 -xtype l -delete
rm -rf lib/liblldb* lib/libear lib/libscanbuild lib/python3.* 2>/dev/null || true
[ -d lib/clang ] || echo "  警告: lib/clang 不存在，clang 找不到资源目录" >&2
# shellcheck disable=SC2086
strip_host_elfs lib/*          # 顶层若有 aarch64 .so（如 libLLVM）一并瘦身

# ---------------------------------------------------------------- 4) 宿主识别

say "4) 平台别名、python3 转发、宿主架构分支"
cd "$DST/toolchains/llvm/prebuilt"
[ -e "linux-aarch64" ] || ln -s "$PREL" "linux-aarch64"   # AGP / CMake 两边的 host tag 都认
echo "  link toolchains/llvm/prebuilt/linux-aarch64 -> $PREL"

rm -rf "$PREL/python3"
mkdir -p "$PREL/python3/bin"
printf '#!/bin/sh\nexec python3 "$@"\n' > "$PREL/python3/bin/python3"
chmod +x "$PREL/python3/bin/python3"

# ndk_bin_common.sh：补 aarch64 分支。官方只有 arm64（会拼出 linux-arm64），
# 没有 aarch64，而 Linux 内核报的是 aarch64。
COMMON="$DST/build/tools/ndk_bin_common.sh"
[ -f "$COMMON" ] || die "缺 build/tools/ndk_bin_common.sh，官方骨架不完整"
if grep -q 'aarch64) HOST_ARCH=aarch64' "$COMMON"; then
  echo "  ndk_bin_common.sh 已含 aarch64 分支"
elif grep -qE '^[[:space:]]*arm64\) HOST_ARCH=arm64;;' "$COMMON"; then
  sed -i 's/^\([[:space:]]*\)arm64) HOST_ARCH=arm64;;/\1aarch64) HOST_ARCH=aarch64;;\n\1arm64) HOST_ARCH=arm64;;/' "$COMMON"
  echo "  patched ndk_bin_common.sh"
else
  die "ndk_bin_common.sh 里找不到 'arm64) HOST_ARCH=arm64;;' 锚点（上游可能改过），未打补丁"
fi

# Termux：CMAKE_HOST_SYSTEM_NAME 是 Android，官方只认 Linux/Darwin/Windows，
# 于是 ANDROID_HOST_TAG 为空、编译器路径退化成 prebuilt/bin/clang。
# 注意实际写法是 `STREQUAL Linux`（不带引号），两种写法都替换。
for f in "$DST/build/cmake/android.toolchain.cmake" "$DST/build/cmake/android-legacy.toolchain.cmake"; do
  rel=${f#"$DST"/}
  [ -f "$f" ] || { echo "  警告: 缺少 $rel，跳过 Termux 补丁" >&2; continue; }
  if grep -q 'MATCHES "Linux|Android"' "$f"; then
    echo "  $rel 已打过 Termux 补丁"
    continue
  fi
  sed -i -E 's/STREQUAL "Linux"/MATCHES "Linux|Android"/g; s/STREQUAL Linux/MATCHES "Linux|Android"/g' "$f"
  grep -q 'MATCHES "Linux|Android"' "$f" \
    || die "$rel 补丁未生效（上游可能改了宿主判定写法，需要人工确认）"
  echo "  patched $rel"
done

# ---------------------------------------------------------------- 5) 外层宿主目录

say "5) 清理外层 prebuilt 与 shader-tools 里的 x86_64 二进制"
# 这两处不在 toolchains 下，以前的版本漏了，在 aarch64 上会 exec format error：
#   prebuilt/<host>/bin/{make,yasm,vsyasm,ytasm}   -> 删掉。删了 make 之后
#     ndk-build 才会稳定回退到系统的 make（见 docs/packaging.md 的说明）。
#   shader-tools/<host>/{glslc,spirv-*}            -> 删掉，Vulkan/GLSL 用，NDK 构建不依赖。
# prebuilt 下的 *.pyz 是与架构无关的 python zipapp，必须保留（ndk-stack / ndk-gdb 靠它）。
if [ -d "$DST/prebuilt/$PREL/bin" ]; then
  ( cd "$DST/prebuilt/$PREL/bin" && rm_x86_64_elfs ./* )
fi
if [ -d "$DST/shader-tools/$PREL" ]; then
  ( cd "$DST/shader-tools/$PREL" && rm_x86_64_elfs ./* )
fi

# ---------------------------------------------------------------- 6) 自检

say "6) 自检：宿主工具必须全是 aarch64、静态链接、且已 strip"
BAD=0
for f in bin/*; do
  [ -f "$f" ] && [ ! -L "$f" ] || continue
  is_elf "$f" || continue
  if [ "$(elf_machine "$f")" != aarch64 ]; then
    echo "  非 aarch64: $f（$(elf_machine "$f")）" >&2; BAD=1; continue
  fi
  if is_dynamic "$f"; then
    echo "  动态链接: $f（缺 aarch64 运行库会跑不起来）" >&2; BAD=1
  fi
  # 未 strip 的 clang 带整套 debug_info，包大一倍、运行时一点用不上。
  # 第 2 步 strip 失败（工具不支持 aarch64）时这里会兜住。
  if file "$f" 2>/dev/null | grep -q 'with debug_info'; then
    echo "  未 strip（带 debug_info）: $f" >&2; BAD=1
  fi
done
[ "$BAD" = 0 ] || die "第 6 步自检失败"

say "7) 自检：宿主目录顶层不能残留 x86_64 ELF"
BAD=0
for dir in "$PREB/bin" "$PREB/lib" "$DST/prebuilt/$PREL/bin" "$DST/shader-tools/$PREL"; do
  [ -d "$dir" ] || continue
  for f in "$dir"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    is_elf "$f" || continue
    if [ "$(elf_machine "$f")" = x86_64 ]; then
      echo "  x86_64 ELF: ${f#"$DST"/}" >&2; BAD=1
    fi
  done
done
[ "$BAD" = 0 ] || die "第 7 步自检失败"
echo "  clean"

# ---------------------------------------------------------------- 8) 对账 + 元信息

say "8) 生成 MISSING-TOOLS.txt（与官方包逐项对照）"
cd "$DST"
{
  echo "# 本包与官方 android-ndk-r28b（linux-x86_64）的宿主工具差异"
  echo "# 生成时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "# 由 scripts/makedk.sh 自动生成，随包发布，方便核对「到底少了什么」。"
  echo "#"
  echo "# 「缺少」= 官方有、本包没有。要不要在意，先看该工具在你的构建里是否真被调用："
  echo "#   lldb / clangd / clang-tidy  -> IDE 与原生调试，Gradle 构建不需要"
  echo "#   llvm-bolt / merge-fdata     -> PGO/BOLT 后处理，本包没做 BOLT"
  echo "#   yasm                        -> 编译 x86 汇编（ffmpeg 之类），aarch64 宿主用不到"
  echo "#   glslc / spirv-*             -> Vulkan/GLSL 编译，NDK 构建流程不依赖"

  echo
  echo "## toolchains/llvm/prebuilt/$PREL/bin 缺少"
  list_dir "$PREB/bin" > "$TMPD/bin.cur"
  miss=$(comm -23 "$TMPD/bin.orig" "$TMPD/bin.cur")
  if [ -z "$miss" ]; then echo "  （无）"; else printf '  %s\n' $miss; fi

  echo
  echo "## bin/ 里多出来的工具（官方没有，一般可忽略）"
  extra=$(comm -13 "$TMPD/bin.orig" "$TMPD/bin.cur")
  if [ -z "$extra" ]; then echo "  （无）"; else printf '  %s\n' $extra; fi

  echo
  echo "## prebuilt/$PREL/bin 缺少"
  list_dir "$DST/prebuilt/$PREL/bin" > "$TMPD/pre.cur"
  miss=$(comm -23 "$TMPD/pre.orig" "$TMPD/pre.cur")
  if [ -z "$miss" ]; then echo "  （无）"; else printf '  %s\n' $miss; fi

  echo
  echo "## shader-tools/$PREL 缺少"
  list_dir "$DST/shader-tools/$PREL" > "$TMPD/shader.cur"
  miss=$(comm -23 "$TMPD/shader.orig" "$TMPD/shader.cur")
  if [ -z "$miss" ]; then echo "  （无）"; else printf '  %s\n' $miss; fi
} > MISSING-TOOLS.txt
echo "  -> $DST/MISSING-TOOLS.txt"

CLANGV=$("$PREB/bin/clang" --version 2>/dev/null | head -1 || true)
if [ -z "$CLANGV" ]; then
  # 在 x86_64 上打包时执行不了 aarch64 clang，退回安装元数据
  VF=$INST/lib/cmake/llvm/LLVMConfigVersion.cmake
  VNUM=$(sed -n 's/^set(PACKAGE_VERSION "\([0-9][0-9.a-zA-Z]*\)")$/\1/p' "$VF" 2>/dev/null | head -1 || true)
  if [ -n "$VNUM" ]; then
    CLANGV="clang version $VNUM（宿主非 aarch64，版本取自 LLVMConfigVersion.cmake）"
  else
    # toolchain-only 安装可能不带 cmake 包，用资源目录的 major 版本兜底
    CLMAJ=
    for d in "$INST"/lib/clang/*/; do
      [ -d "$d" ] && { CLMAJ=$(basename "$d"); break; }
    done
    if [ -n "$CLMAJ" ]; then
      CLANGV="clang version $CLMAJ.x（宿主非 aarch64，版本取自 lib/clang/$CLMAJ）"
    else
      CLANGV="无法执行，且未找到版本元数据"
    fi
  fi
fi
# BUILD-INFO 里的 PGO 指纹：makedk.sh 只拿到安装目录，看不到 pgo.sh 的 WORK，
# 所以这几项只能显式传。没传就写「未记录」，别让 PGO 包看起来像普通构建。
PGO_PROFILE=${PROFILE:-${PROFILE_FROM:-}}
if [ -n "$PGO_PROFILE" ]; then PGO_STATUS='是（IR PGO）'; else PGO_STATUS='未声明'; fi
PGO_TRAIN_LINE=
if [ -n "${PGO_TRAIN_HOST:-}" ]; then PGO_TRAIN_LINE="PGO 训练宿主: $PGO_TRAIN_HOST"; fi
cat > BUILD-INFO.txt <<EOF
Android NDK $(sed -n 's/^Pkg.Revision *= *//p' source.properties)
宿主架构: aarch64（静态链接 musl 宿主工具）
prebuilt 目录: $PREL（另加 linux-aarch64 -> $PREL 符号链接）
LLVM 安装来源: $INST
LLVM commit: ${LLVM_COMMIT:-未记录（用 LLVM_COMMIT=<短hash> 传入）}
PGO: $PGO_STATUS
PGO profile: ${PGO_PROFILE:-未记录（用 PROFILE=<profdata 名或 URL> 传入）}
$PGO_TRAIN_LINE
构建时间: $(date -u '+%Y-%m-%dT%H:%M:%SZ')
clang: $CLANGV
目标侧内容: 取自 Google 官方包，未修改
宿主工具差异: 见 MISSING-TOOLS.txt
EOF
echo "  -> $DST/BUILD-INFO.txt"

# ---------------------------------------------------------------- 9) 打包

grep '^Pkg.Revision' source.properties || true

if [ "$PACKAGE" = "1" ]; then
  say "9) 打包 tar.xz（顶层目录 $ARCHIVE_TOP）"
  OUTTAR="$(dirname "$DST")/$ARCHIVE_TOP.tar.xz"
  tar -C "$(dirname "$DST")" --transform "s,^$(basename "$DST"),${ARCHIVE_TOP}," \
      -cf - "$(basename "$DST")" | xz -T0 -9 > "$OUTTAR"
  ( cd "$(dirname "$OUTTAR")" && sha256sum "$(basename "$OUTTAR")" > "$(basename "$OUTTAR").sha256" )
  echo "  大小 $(du -h "$OUTTAR" | cut -f1)"
  cat "$OUTTAR.sha256" | sed 's/^/  /'
fi

say "完成: $DST"
echo "MAKENDK_OK $DST"
