#!/usr/bin/env bash
#
# PGO：把「插桩编译 → 跑训练 → 合并 profile → 带 profile 重编」做成可续跑的一串步骤。
#
# 默认全程在 x86_64 PC 上跑：
#   训练阶段用 x86_64 的 clang（跑得快），最终阶段用宿主的 clang 交叉到 aarch64。
#   profile 在 IR 层按函数名 + CFG 哈希匹配，但跨架构时前端 IR 本身就不同，
#   热的 Sema/SCEV 一类函数会整份丢计数。要完全匹配得在 aarch64 上训练一次，
#   产出的 profdata 用 PROFILE_FROM=<文件> 喂给 build。
#
# 用法:
#   scripts/pgo.sh config                    打印本次实际生效的参数（含探测结果）
#   scripts/pgo.sh status                    看进度（哪一步已完成）
#   scripts/pgo.sh round                     插桩编译 + 跑训练 + merge（默认就够）
#   scripts/pgo.sh build                     用现有 profile 编最终 aarch64 版
#   scripts/pgo.sh all                       连起来跑（round + build）
#   scripts/pgo.sh append                    追加新语料（复用现有插桩 clang，profile 累加）
#   scripts/pgo.sh append --only cdda        只重跑某一档（corpus/bootstrap/sdl3/cdda）
#   scripts/pgo.sh prune                     删掉中间构建目录（磁盘紧张时用）
#   scripts/pgo.sh round --with-llvm-bootstrap   顺带用插桩 clang 编一遍 LLVM 自身
#
# 插桩 clang 只编一次：clang 不允许同一次编译既 -fprofile-generate（IR 插桩）又
# -fprofile-instr-use（应用 profile），所以不存在「用上一轮 profile 重新插桩」的
# 迭代。--rounds N 只是把语料跑 N 遍让计数累加；同一份语料跑两遍没有额外收益，
# 默认 1。真要加语料用 append，它会复用同一份插桩 clang 把新语料跑一遍。
#
# 训练语料（默认全开，探测到才跑）:
#   synthetic corpus   training/corpus.sh，48 次宿主编译 + 交叉那遍
#   LLVM 自举          training/llvm-bootstrap.sh，用插桩 clang 编一遍 LLVM 自己
#   CDDA               ~/Cataclysm-DDA 存在时自动加：
#     curses  原生字符版（一千多个 TU，最有性价比）
#     tiles   原生 SDL3 图形版（需要 SDL3 >= 3.4.0，缺就自动跳过）
#     android NDK sysroot 交叉编 aarch64（没有 NDK 就跳过，不失败）
#   SDL3               ~/SDL 存在且 tiles 档在跑时加：
#     host    SDL3 + SDL3_image + SDL3_ttf + SDL3_mixer。tiles 本来就得自己编
#             （bookworm 的版本不够），插桩 clang 编一遍顺便采 profile；
#             SOUND=1 走的是 sdl3-mixer.pc，少了它 tiles 档照样编不过
#     android 只编 SDL3 本体，覆盖 Target/AArch64（image/ttf 要交叉
#             freetype/harfbuzz，代价不成比例）
#
# 通用选项: --dry-run 只打印命令不执行
#
# 环境变量（全都有默认值，见「默认参数」段；列在这里是为了知道能改什么）:
#   LLVM_SRC=<llvm-project 目录>   默认在仓库同级 / ~ 下自动找
#   WORK=./pgo-work                工作目录（中间产物、profile、stamp 都在这里）
#   JOBS=$(nproc)                  并行度
#   TRAIN=training/corpus.sh       合成语料脚本
#   LLVM_BOOTSTRAP=1               默认 1（置 0 关掉自举语料）
#   CDDA_SRC=<CDDA 源码>           默认 ~/Cataclysm-DDA（不存在则不跑）
#   CDDA_MODES=curses,tiles,android  默认三档，缺依赖的自动跳过
#   SDL3_SRC=<SDL 源码>            默认 ~/SDL；tiles 档要用，存在就编进语料
#   SDL3_LIBS=sdl3,sdl3_image,sdl3_ttf,sdl3_mixer  host 版编哪些（android 固定只编 sdl3）
#   ANDROID_NDK_HOME=<NDK>         默认找 <仓库>/ndk-r28b，再找 ~/Android/Sdk/ndk
#   HOST_CC=clang HOST_CXX=clang++ 训练阶段编译器，必须是 clang
#   VP_COUNTERS=8                  value profile 每站点计数器数（6~8，置空关闭）
#   OPT_FLAGS="-O3 -DNDEBUG"       训练与最终构建共用的优化级别（必须一致）
#   LTO=thin                       最终构建的 LTO（thin/full/off，默认 thin，对齐官方 +lto）
#   LTO_LINK_JOBS=<n>              ThinLTO 链接并行度；默认 min(JOBS/2, 4)，防 OOM
#   PGO_WARN_MISMATCH=0            关掉 hash mismatch 警告（默认不关）
#   PGO_CHECK_PATHS=0              build 前不检查/改写 profile 里的源码路径
#   PGO_RELOCATE=0                 不自动改写 profile 里的源码前缀（默认改写）
#   PROFILE_ROOT_MAP="旧=新 旧2=新2"  profile 里有多个源码根时逐个指定落点
#                                  （默认都落 LLVM_SRC；空格分隔，路径别带空格）
#   PROFILE_FROM=<profdata>        build 直接用这份 profile，代替 WORK/profdata/round-N
#                                  （用于「aarch64 机器上原生训练、拷回来只做构建」）
#   TARGETS=AArch64;ARM            最终产物编哪些后端（shell 里要加引号）
#   TRAIN_TARGETS=<同上>           训练用插桩 clang 的后端集；默认 TARGETS + 本机后端
#   BOOTSTRAP_TARGETS=<同上>       自举编哪些后端；默认同 TRAIN_TARGETS（须与最终产物一致）
#   TARGET_TRIPLE=aarch64-linux-musl
#   SYSROOT=<musl-cross 的 aarch64-linux-musl 目录>   默认从 musl 工具链推
#   GCC_TOOLCHAIN=<musl-cross 根目录>                 默认同 musl 工具链根
#
# 显式设成空字符串表示「明确不要」，例如 CDDA_SRC= 只跑合成语料、
# SYSROOT= 不做最终交叉。scripts/pgo.sh config 会打印每个值的来源。
#
# 每个阶段完成会写 $WORK/stamp/<名字>.done，中断后重跑同一命令会跳过已完成部分。
set -euo pipefail

PROG=$(basename "$0")
ROOT=$(cd "$(dirname "$0")/.." && pwd)

# 记下哪些参数是用户显式传进来的，config 子命令好标来源
_ENV_KEYS=" $(env | sed -n 's/^\(LLVM_SRC\|TARGETS\|TARGET_TRIPLE\|SYSROOT\|GCC_TOOLCHAIN\|MUSL_ROOT\|CDDA_SRC\|CDDA_MODES\|ANDROID_NDK_HOME\|LLVM_BOOTSTRAP\|VP_COUNTERS\|OPT_FLAGS\|PGO_WARN_MISMATCH\|PGO_CHECK_PATHS\|PGO_RELOCATE\|WORK\)=.*/\1/p' | tr '\n' ' ') "
src_of() { case "$_ENV_KEYS" in *" $1 "*) echo 环境变量 ;; *) echo 默认/探测 ;; esac; }

# ---------------------------------------------------------------- 默认参数
# 目标：新开一个终端、什么都不 export，scripts/pgo.sh round 就能跑起来。
# 所有探测都只认「结构上对得上」的目录（有 llvm/CMakeLists.txt、有
# aarch64-linux-musl-gcc、有 source.properties），找不到就留空，由后面的
# preflight 给出明确报错，不会拿一个猜来的路径去跑两小时。

# LLVM 源码：仓库同级、家目录下的常见位置
detect_llvm_src() {
  local c
  for c in "$ROOT/llvm-project" "$HOME/llvm-project" "$HOME/src/llvm-project" \
           "$HOME/llvm/llvm-project" "$HOME/git/llvm-project"; do
    if [ -f "$c/llvm/CMakeLists.txt" ]; then echo "$c"; return 0; fi
  done
  return 1
}

# musl 交叉工具链根目录（里面有 bin/aarch64-linux-musl-gcc）
detect_musl_root() {
  local c
  for c in "$HOME/toolchains/aarch64-linux-musl-cross" \
           /opt/aarch64-linux-musl-cross \
           "$ROOT/toolchains/aarch64-linux-musl-cross"; do
    if [ -x "$c/bin/aarch64-linux-musl-gcc" ]; then echo "$c"; return 0; fi
  done
  return 1
}

# musl.cc 的布局随版本变过，有的带 sysroot/ 子目录，有的直接是 include/ + lib/
detect_sysroot_from() {
  local m=$1 c
  for c in "$m/sysroot" "$m/aarch64-linux-musl/sysroot" \
           "$m/aarch64-linux-musl" "$m"; do
    if [ -d "$c/include" ] && [ -d "$c/lib" ]; then echo "$c"; return 0; fi
  done
  return 1
}

# 官方 NDK 骨架：fetch-ndk.sh 默认放在仓库下 ndk-r28b
detect_ndk() {
  local c
  for c in "$ROOT/ndk-r28b" /opt/android-ndk-r28b \
           "$HOME/Android/Sdk/ndk/28.1.13356709"; do
    if [ -f "$c/source.properties" ]; then echo "$c"; return 0; fi
  done
  for c in "$HOME"/Android/Sdk/ndk/*; do
    if [ -f "$c/source.properties" ]; then echo "$c"; return 0; fi
  done
  return 1
}

# SDL3 源码：CDDA 的 tiles 档要先有 SDL3 >= 3.4.0（bookworm 没有），
# 有源码就顺手编进语料。同级目录下的 SDL_image / SDL_ttf 由 training/sdl3.sh 自己找。
detect_sdl3() {
  local c
  for c in "$HOME/SDL" "$HOME/sdl3" "$HOME/SDL3" "$HOME/src/SDL"; do
    if [ -f "$c/include/SDL3/SDL.h" ]; then echo "$c"; return 0; fi
  done
  return 1
}

# 工作目录：默认在仓库下，但也认 ~/pgo-work。很多人（包括本仓库的
# 磁盘建议）会把 WORK 指到家目录或大分区，终端重开后忘了 export，脚本就
# 跑到一个空目录里，然后报「一个 profdata 都没有」——数据其实在别处。
looks_like_work() {
  [ -n "$1" ] && [ -d "$1" ] && { [ -d "$1/stamp" ] || [ -d "$1/profdata" ]; }
}
detect_work() {
  local c
  if looks_like_work "$ROOT/pgo-work"; then echo "$ROOT/pgo-work"; return; fi
  for c in "$HOME/pgo-work" "$HOME/.pgo-work"; do
    if looks_like_work "$c"; then echo "$c"; return; fi
  done
  echo "$ROOT/pgo-work"
}
# 找出「别的目录里其实有 profile」，用于在 build 找不到 profdata 时给指路
other_works() {
  local c
  for c in "$ROOT/pgo-work" "$HOME/pgo-work" "$HOME/.pgo-work"; do
    [ "$c" = "$WORK" ] && continue
    [ -d "$c/profdata" ] || continue
    ls "$c"/profdata/*.profdata >/dev/null 2>&1 || continue
    echo "$c"
  done
}

MUSL_ROOT=${MUSL_ROOT:-$(detect_musl_root || true)}

# 用 ${VAR-default}（没有冒号）区分「没设」和「设成空」：设成空 = 明确不要
LLVM_SRC=${LLVM_SRC-$(detect_llvm_src || true)}
TARGETS=${TARGETS-"AArch64;ARM"}
TARGET_TRIPLE=${TARGET_TRIPLE-aarch64-linux-musl}
SYSROOT=${SYSROOT-$( [ -n "$MUSL_ROOT" ] && detect_sysroot_from "$MUSL_ROOT" || true )}
GCC_TOOLCHAIN=${GCC_TOOLCHAIN-${MUSL_ROOT:-}}
CDDA_SRC=${CDDA_SRC-$( [ -f "$HOME/Cataclysm-DDA/Makefile" ] && echo "$HOME/Cataclysm-DDA" || true )}
CDDA_MODES=${CDDA_MODES-curses,tiles,android}
# SDL3 源码：bookworm 的 SDL3 低于 3.4.0（CDDA tiles 要），有源码就用插桩 clang
# 编一遍 —— 那一遍本来就逃不掉，编的时候顺手把 profile 也采了，边际成本为零。
SDL3_SRC=${SDL3_SRC-$(detect_sdl3 || true)}
SDL3_LIBS=${SDL3_LIBS-sdl3,sdl3_image,sdl3_ttf,sdl3_mixer}
ANDROID_NDK_HOME=${ANDROID_NDK_HOME-$(detect_ndk || true)}
LLVM_BOOTSTRAP=${LLVM_BOOTSTRAP-1}

# 训练构建与最终构建必须用同一套优化级别。
# IR PGO 的 CFG 哈希由「每条边目标块索引的 CRC + select 数 + 间接调用点数 +
# memop 数 + 边数」构成，-O2 和 -O3 的内联阈值与循环变换不同，同一个函数优化完
# 的 CFG 就不一样，哈希对不上，整个函数的计数被丢弃：
#   warning: ... function control flow change detected (hash mismatch) ... count discarded
# CMake 的 Release 默认是 -O3 -DNDEBUG，训练构建一直吃这个默认值；最终构建原先
# 显式写 -O2，于是两边错位。统一成 -O3（=训练现状），这样已有的插桩构建和
# profile 不用重跑，只重跑最终构建。
OPT_FLAGS=${OPT_FLAGS-"-O3 -DNDEBUG"}

# 最终构建的 LTO。官方 NDK 的 clang 版本串带 +lto，就是 LLVM_ENABLE_LTO=Thin
# 编出来的（Android 的 toolchain build 脚本一直是这么组合 PGO 与 ThinLTO）。
# 上游只有 OFF/ON/Thin/Full 四档，ON 等于 Full；Full 对 clang 这种单一大二进制
# 峰值内存十几 GB、链接一两个小时，收益比 Thin 高不了多少，所以默认 Thin。
# 注意 profile 与 LTO 不冲突：哈希在编译期按模块算，LTO 在链接期，顺序是对的。
LTO=${LTO-thin}

WORK=${WORK-$(detect_work)}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
TRAIN=${TRAIN:-$ROOT/training/corpus.sh}
CDDA_SH=${CDDA_SH:-$ROOT/training/cdda.sh}
SDL3_SH=${SDL3_SH:-$ROOT/training/sdl3.sh}
BOOTSTRAP_SH=${BOOTSTRAP_SH:-$ROOT/training/llvm-bootstrap.sh}
HOST_CC=${HOST_CC:-clang}
HOST_CXX=${HOST_CXX:-clang++}
DRY=0
ROUNDS=1

die() { echo "[$PROG] 错误: $*" >&2; exit 1; }
warn() { echo "[$PROG] 注意: $*" >&2; }
say() { printf '\n== %s\n' "$*"; }

# LTO 取值规整成 CMake 认识的形式。空、off、no、0 都算关。
# LLVM_ENABLE_LTO 内部 string(TOUPPER) 后比 "THIN"/"FULL"，其余非 OFF 值一律
# 走 `-flto`（等于 Full），所以 off 必须明确传 OFF，不能传空。
lto_cmake() {
  case $(printf '%s' "${LTO-}" | tr 'A-Z' 'a-z') in
    ""|off|no|0|none) echo OFF ;;
    thin)             echo Thin ;;
    full|on|yes|1)    echo Full ;;
    *) die "LTO=$LTO 不认识（可取值：thin / full / off，默认 thin）" ;;
  esac
}

lto_on() { [ "$(lto_cmake)" != OFF ]; }

# 最终构建是交叉编译：host 是 x86_64，LLVM_TARGETS_TO_BUILD 里只有 AArch64/ARM，
# 于是 LLVM 的 CMake 认为「host 架构的后端都没编」，把 LLVM_DEFAULT_TARGET_TRIPLE
# 置空 —— 产物 clang --version 就报 `Target: unknown`，不显式 --target 时行为
# 依赖宿主探测。显式给 host/default 两个 triple 就能钉死，且不改变交叉编译本身：
# 真正编目标代码时 CMAKE_CXX_COMPILER_TARGET 仍然是 $TARGET_TRIPLE。
#
# 两段式 triple（aarch64-linux-musl）补成三段，LLVM 的 Triple 解析才稳定。
triple_norm() {
  case $1 in
    *-linux-*)
      case $1 in
        *-*-linux-*) printf '%s\n' "$1" ;;   # 已经是 arch-vendor-linux-env
        *) printf '%s\n' "$(printf '%s' "$1" | sed -E 's/^([^-]+)-linux-(.*)$/\1-unknown-linux-\2/')" ;;
      esac
      ;;
    *) printf '%s\n' "$1" ;;
  esac
}

run() {
  if [ "$DRY" = 1 ]; then printf '  $ %s\n' "$*"; else "$@"; fi
}

# 长时间步骤的输出同时写一份到 $WORK/logs/。Ninja / clang 的警告只在 stderr，
# 终端滚过去就没了；PGO 这种几小时的构建事后想查「到底报了多少 mismatch」，
# 没有文件就只能靠回忆。tee 之后仍是普通文本，可以直接 grep。
run_log() {  # $1=日志名 其余=命令
  local name=$1; shift
  if [ "$DRY" = 1 ]; then printf '  $ %s\n' "$*"; return 0; fi
  mkdir -p "$WORK/logs"
  "$@" 2>&1 | tee "$WORK/logs/$name.log"
}

stamped()   { [ -f "$WORK/stamp/$1.done" ]; }

# 只跑部分语料：ONLY=cdda / ONLY=sdl3,cdda。修一档的重跑它，不用把
# 合成语料和 LLVM 自举再空转一遍（它们编过就是编过了，增量也要几十秒到几分钟）。
want_stage() {
  [ -n "${ONLY:-}" ] || return 0
  case ",${ONLY}," in *",$1,"*) return 0 ;; esac
  return 1
}

# 训练用的插桩 clang 跑在本机，必须编进本机后端。少了它，CMake 会把
# LLVM_DEFAULT_TARGET_TRIPLE 置空，clang --version 报 "Target: unknown"，
# 连 host 语料都编不了。TARGETS 只决定最终产物编哪些后端。
host_llvm_target() {
  case $(uname -m) in
    x86_64|amd64)        echo X86 ;;
    aarch64|arm64)       echo AArch64 ;;
    armv7*|armv8l|armv6*) echo ARM ;;
    *)                   echo "" ;;
  esac
}

train_targets() {
  local t=${TRAIN_TARGETS:-$TARGETS} h
  h=$(host_llvm_target)
  [ -n "$h" ] || { echo "$t"; return 0; }
  case ";$t;" in
    *";$h;"*) echo "$t" ;;
    *)        echo "$t;$h" ;;
  esac
}
mark()      { [ "$DRY" = 1 ] || { mkdir -p "$WORK/stamp"; date -u '+%FT%TZ' > "$WORK/stamp/$1.done"; }; }
profdata_of(){ echo "$WORK/profdata/round-$1.profdata"; }

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit 1
}

CMD=${1:-}; [ -n "$CMD" ] || usage; shift || true
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) DRY=1 ;;
    --rounds)  ROUNDS=${2:?--rounds 需要数字}; shift ;;
    --rounds=*) ROUNDS=${1#*=} ;;
    --with-llvm-bootstrap) LLVM_BOOTSTRAP=1 ;;
    --only)    ONLY=${2:?--only 需要列表，如 cdda 或 sdl3,cdda}; shift ;;
    --only=*)  ONLY=${1#*=} ;;
    -h|--help) usage ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

require_src() {
  [ -n "${LLVM_SRC:-}" ] || die "找不到 llvm-project 源码。已自动找过 $ROOT/llvm-project、~/llvm-project 等位置，
       用 LLVM_SRC=<llvm-project 目录> 指定一下"
  [ -d "$LLVM_SRC" ] || die "LLVM_SRC 不是目录: $LLVM_SRC"
  LLVM_SRC=$(cd "$LLVM_SRC" && pwd) || die "进不去 LLVM_SRC"
  [ -f "$LLVM_SRC/llvm/CMakeLists.txt" ] || die "$LLVM_SRC 下没有 llvm/CMakeLists.txt"
}

# ---------------------------------------------------------------- 前置检查
# 这些检查故意放在最前面：PGO 一步就要几十分钟，参数错了别等半小时才发现。

# 插桩编译要能链接 libclang_rt.profile.a。缺了不会有醒目的报错：CMake 的所有
# try_compile 会静默失败（连 sys/resource.h 都显示 not found），配置出一个
# 功能残缺的 LLVM，最后卡在第一个可执行文件上。所以先编一个最小程序探一下。
# 找一个能用的 libclang_rt.profile.a。自编译的 clang 只带 clang;lld，资源目录
# （<build>/lib/clang/19）里没有 compiler-rt；系统装的 libclang-rt-19-dev 只在
# /usr/lib/llvm-19/lib/clang/19/lib/linux/ 下。两边名字对得上、位置对不上，
# 于是 clang 去 <资源目录>/lib/<triple>/ 找，永远找不到。
profile_rt_path() {  # $1=clang；输出绝对路径
  local cc=$1 f dir triple arch c r
  local cands=()
  f=$("$cc" -print-file-name=libclang_rt.profile.a 2>/dev/null || true)
  case $f in /*) [ -f "$f" ] && { printf '%s\n' "$f"; return 0; } ;; esac
  dir=$("$cc" -print-runtime-dir 2>/dev/null || true)
  triple=$("$cc" -dumpmachine 2>/dev/null || true)
  arch=${triple%%-*}
  cands=("$dir/lib/linux/libclang_rt.profile-$arch.a"
         "$dir/lib/$triple/libclang_rt.profile.a"
         /usr/lib/llvm-*/lib/clang/*/lib/linux/libclang_rt.profile-"$arch".a
         /usr/lib/clang/*/lib/linux/libclang_rt.profile-"$arch".a)
  # 非标准布局（Termux 的 $PREFIX/lib/clang/19、交叉工具链的 install 目录）
  local rtlist=${PROFILE_RT_DIRS:-}
  rtlist=${rtlist//:/ }
  for r in $rtlist; do cands+=("$r/libclang_rt.profile-$arch.a"); done
  for c in "${cands[@]}"; do
    [ -f "$c" ] && { printf '%s\n' "$c"; return 0; }
  done
  return 1
}

# 把找到的那份链进 clang 自己的资源目录，让 -print-file-name 能回绝对路径。
# 只在「本来就能找到」时算成功；找不到就交给调用方决定是 die 还是 warn。
ensure_profile_rt() {  # $1=clang
  local cc=$1 f dir triple
  f=$("$cc" -print-file-name=libclang_rt.profile.a 2>/dev/null || true)
  case $f in /*) [ -f "$f" ] && return 0 ;; esac
  f=$(profile_rt_path "$cc") || return 1
  dir=$("$cc" -print-runtime-dir 2>/dev/null || true)
  triple=$("$cc" -dumpmachine 2>/dev/null || true)
  [ -n "$dir" ] && [ -n "$triple" ] || return 1
  mkdir -p "$dir/lib/$triple" 2>/dev/null || return 1
  ln -sf "$f" "$dir/lib/$triple/libclang_rt.profile.a" 2>/dev/null || return 1
  f=$("$cc" -print-file-name=libclang_rt.profile.a 2>/dev/null || true)
  case $f in /*) [ -f "$f" ] ;; *) return 1 ;; esac
}

probe_instrumentation() {
  local d rc=0
  d=$(mktemp -d 2>/dev/null) || die "mktemp 失败"
  ensure_profile_rt "$HOST_CC" || true
  printf 'int main(){return 0;}\n' > "$d/p.c"
  # 用 C（不是 C++）：只验 profile runtime，别把 libstdc++ 之类无关依赖扯进来
  "$HOST_CC" -x c -fprofile-generate="$d" "$d/p.c" -o "$d/p" 2>"$d/log" || rc=$?
  if [ "$rc" -ne 0 ]; then
    sed -n '1,12p' "$d/log" >&2
    rm -rf "$d"
    die "插桩程序链接失败。先看上面链接器的原话；如果是 libclang_rt.profile.a，装：
       Debian/Ubuntu  sudo apt-get install libclang-rt-19-dev
       Fedora         sudo dnf install compiler-rt
     装了还报缺，就查 clang 眼里 runtime 在哪：
       $HOST_CC -print-file-name=libclang_rt.profile.a
       $HOST_CC -print-runtime-dir
     第一条回的是裸名字（不带路径）就说明资源目录里确实没有这个文件 ——
     常见于 clang 和 libclang-rt 来自不同的源，两边的资源目录对不上。
     自编译的 clang（LLVM_ENABLE_PROJECTS=clang;lld）必然是这样：它不带
     compiler-rt，脚本已经试着把系统的 libclang_rt.profile-<arch>.a 链进
     它的资源目录；如果还报，就是系统里根本没有对应架构的那份。"
  fi
  rm -rf "$d"
  echo "  插桩探针通过（profile runtime 可用）"
}

# chroot-distro 在 Termux 上默认把 $PREFIX/bin 追加进容器的 PATH（写进
# /etc/profile.d/chroot-profile.sh，/etc/profile 重置 PATH 之后还会加回来），
# 而 /data 是同一个文件系统、容器里直接能读。于是 clang / ld.lld 这些名字可能
# 解析到 Termux 那份：架构对得上，动态库、runtime、sysroot 全不对 —— 编得出来，
# 但不可信。所以每次启动先把绝对路径亮出来，落在 Termux 目录下就拒绝。
resolve_tool() {  # $1=名字 $2=用途；输出绝对路径
  local p
  # 用 type -P 而不是 command -v：bash 的 hash 表会记住第一次解析到的路径，
  # 之后在同一个 shell 里新建了 /usr/local/bin 的链接也不会刷新，command -v
  # 仍返回旧的那份（Termux 的）。type -P 强制走 PATH 搜索，绕过 hash。
  p=$(type -P "$1" 2>/dev/null) || die "找不到 $1（$2）"
  case $p in
    /data/data/com.termux/*)
      die "$2「$1」解析到了 Termux 自己的 $p。
       这是 chroot 容器里最常见的坑：chroot-distro 默认把 \$PREFIX/bin 追加进
       PATH，而 /data 和容器同在一个文件系统上，那个目录真实可达。架构虽然一样，
       但动态库、runtime、sysroot 都不是容器里的，编出来的东西不可信。

       修法（在容器里跑一遍）：
         ln -sf /usr/bin/clang-19   /usr/local/bin/clang
         ln -sf /usr/bin/clang++-19 /usr/local/bin/clang++
         ln -sf /usr/bin/ld.lld-19  /usr/local/bin/ld.lld
       或者 scripts/deps-termux-chroot.sh --install（会强制建这些链接）。" ;;
  esac
  printf '%s\n' "$p"
}

preflight_train() {  # $1=0 跳过插桩探针（append 只复用已有 clang，不用再编）
  # 先钉成绝对路径：后面 CMake、probe_instrumentation、自举都直接用它，
  # 不能让 PATH 在中间被 /etc/profile.d 再改一次。
  HOST_CC=$(resolve_tool "$HOST_CC" "训练编译器")
  HOST_CXX=$(resolve_tool "$HOST_CXX" "训练编译器")
  "$HOST_CXX" --version 2>/dev/null | head -1 | grep -qi clang \
    || die "训练阶段必须用 clang（$HOST_CXX --version 不是 clang）。LLVM 的 -fprofile-generate=<dir> 只有 clang 支持"
  grep -q 'LLVM_BUILD_INSTRUMENTED' "$LLVM_SRC/llvm/cmake/modules/HandleLLVMOptions.cmake" \
    || die "源码里找不到 LLVM_BUILD_INSTRUMENTED，上游可能改名了，先确认再改脚本"
  [ "${1:-1}" = 0 ] || probe_instrumentation
  [ -f "$TRAIN" ] || die "训练脚本不存在: $TRAIN"
  if [ "$LLVM_BOOTSTRAP" = 1 ] && [ ! -f "$BOOTSTRAP_SH" ]; then
    die "找不到 $BOOTSTRAP_SH"
  fi
  if [ -n "$CDDA_SRC" ]; then
    CDDA_SRC=$(cd "$CDDA_SRC" 2>/dev/null && pwd) || die "CDDA_SRC 不存在"
    [ -f "$CDDA_SRC/Makefile" ] || die "$CDDA_SRC 下没有 Makefile，不是 CDDA 源码树"
    [ -f "$CDDA_SH" ] || die "找不到 $CDDA_SH"
  fi
  if [ -n "$SDL3_SRC" ]; then
    SDL3_SRC=$(cd "$SDL3_SRC" 2>/dev/null && pwd) || die "SDL3_SRC 不存在"
    [ -f "$SDL3_SRC/include/SDL3/SDL.h" ] || die "$SDL3_SRC 下没有 include/SDL3/SDL.h，不像 SDL3 源码"
    [ -f "$SDL3_SH" ] || die "找不到 $SDL3_SH"
  fi
}

preflight_final() {
  HOST_CC=$(resolve_tool "$HOST_CC" "最终构建编译器")
  HOST_CXX=$(resolve_tool "$HOST_CXX" "最终构建编译器")
  # LLVM 的 LLVM_PROFDATA_FILE 明确要求编译器是 clang，GCC 会在 configure 直接失败
  grep -q 'LLVM_PROFDATA_FILE can only be specified when compiling with clang' \
    "$LLVM_SRC/llvm/cmake/modules/HandleLLVMOptions.cmake" \
    || echo "  注意: 源码里的 LLVM_PROFDATA_FILE 检查与预期不同，确认一下" >&2
  [ -n "$SYSROOT" ] || die "找不到 aarch64-linux-musl 的 sysroot。已自动找过 ~/toolchains/aarch64-linux-musl-cross
       与 /opt/aarch64-linux-musl-cross；用 scripts/deps-debian.sh --fetch-musl 下载，
       或 SYSROOT=<sysroot 目录> 指定"
  [ -d "$SYSROOT" ] || die "SYSROOT 不是目录: $SYSROOT"
  # -static 链接要 libgcc.a / crtbeginT.o，这两个不在 sysroot 里，在 GCC 自己的
  # 目录下。缺 --gcc-toolchain 时 ld.lld 只会报 "cannot open crtbeginT.o" 和
  # "unable to find library -lgcc"，看不出根因。先推断或报清楚。
  if [ -z "${GCC_TOOLCHAIN:-}" ]; then
    _g=$(dirname "$SYSROOT")
    if [ -d "$_g/lib/gcc" ]; then
      GCC_TOOLCHAIN=$_g
      echo "  GCC_TOOLCHAIN 未设，按 SYSROOT 推断: $GCC_TOOLCHAIN"
    fi
  fi
  [ -n "${GCC_TOOLCHAIN:-}" ] || die "缺 GCC_TOOLCHAIN。musl-cross 的根目录（里面有 lib/gcc/aarch64-linux-musl/<ver>），
       通常就是 SYSROOT 的上一级：export GCC_TOOLCHAIN=$(dirname "$SYSROOT")"
  [ -d "$GCC_TOOLCHAIN" ] || die "GCC_TOOLCHAIN 不是目录: $GCC_TOOLCHAIN"
  [ -d "$GCC_TOOLCHAIN/lib/gcc" ] || warn "GCC_TOOLCHAIN 下没有 lib/gcc，--gcc-toolchain 可能仍然找不到 libgcc"
  # ThinLTO 的 backend 在链接 clang 时并行跑，每个 job 峰值几百 MB 到 1 GB。
  # final_build 已经把并行度压到 min(JOBS/2,4)，这里只在内存实在太小时提示一句。
  if lto_on; then
    local _avail
    _avail=$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
    if [ "${_avail:-0}" -gt 0 ] && [ "$_avail" -lt 4096 ]; then
      warn "可用内存只剩 ${_avail}MB。ThinLTO 链接 clang 峰值要几 GB，有被 OOM 杀掉的风险。
       要么 LTO=off 重跑，要么 LTO_LINK_JOBS=2，要么先关掉占内存的进程。"
    fi
  fi
  TBLGEN=${LLVM_TABLEGEN:-$(command -v llvm-tblgen-19 || command -v llvm-tblgen || true)}
  CTBLGEN=${CLANG_TABLEGEN:-$(command -v clang-tblgen-19 || command -v clang-tblgen || true)}
  [ -n "$TBLGEN" ] && [ -x "$TBLGEN" ] || die "缺宿主 llvm-tblgen（交叉构建时 tablegen 必须在宿主上跑）"
  [ -n "$CTBLGEN" ] && [ -x "$CTBLGEN" ] || die "缺宿主 clang-tblgen"
  # 交叉链路先探一下，比等 20 分钟再失败强
  if [ "$DRY" = 0 ]; then
    mkdir -p "$WORK"
    echo 'int main(){return 0;}' > "$WORK/probe.c"
    clang -target "$TARGET_TRIPLE" --sysroot="$SYSROOT" -static -fuse-ld=lld \
      ${GCC_TOOLCHAIN:+--gcc-toolchain="$GCC_TOOLCHAIN"} \
      "$WORK/probe.c" -o "$WORK/probe.out" 2>"$WORK/probe.log" \
      || { cat "$WORK/probe.log" >&2; die "交叉链接探测失败（见上面的 clang 报错），先修好 SYSROOT / libstdc++ / lld"; }
    rm -f "$WORK/probe.c" "$WORK/probe.out"
  fi
  echo "  交叉探测通过: $TARGET_TRIPLE"
}

# ---------------------------------------------------------------- 各阶段

# 插桩 clang 只编一次。
#
# 为什么不「用上一轮的 profile 重新插桩」：clang 硬性禁止在同一次编译里既
# -fprofile-generate（IR 插桩）又 -fprofile-instr-use（应用 profile），会直接
# 报 "invalid argument '-fprofile-instr-use=' not allowed with
# '-fprofile-generate='"。LLVM 官方也只做两阶段：stage1 插桩采集，stage2 应用，
# 全程只有一份插桩产物。所以 --rounds N 的含义是「把语料跑 N 遍让 profile 累加」，
# 不是重新插桩。
train_build() {  # $1=轮次
  local r=$1 b=$WORK/train-build-r1
  if [ "$r" -gt 1 ]; then
    [ "$DRY" = 1 ] || [ -x "$b/bin/clang" ] \
      || die "第 1 轮的插桩构建不在了（$b），没法复用"
    echo "  第 $r 轮复用第 1 轮的插桩 clang（插桩与应用 profile 不能同时开）"
    return
  fi
  say "第 $r 轮：插桩编译 x86_64 clang（$b）"
  if stamped "train-build-r1"; then echo "  已完成，跳过"; return; fi
  [ "$DRY" = 1 ] || rm -rf "$b"
  # value profile 计数器：每个「值剖面站点」分配 N 个槽，记录间接调用目标、
  # switch 取值、memcpy 大小等的分布。太小时站点观测到的不同值一多就静默丢弃
  # （只打 "Running out of static counters" 警告），PGO 精度下降；太大则 profraw
  # 膨胀、插桩 clang 运行时开销变大。所以这是精度/开销的权衡，不是「够用就好、
  # 越小越好」——溢出是静默的，根本没法事先知道某个站点刚好够用的点在哪。
  # LLVM 上游 CMake 变量 LLVM_VP_COUNTERS_PER_SITE 默认 1.5（偏保守），社区对
  # LLVM 这种大项目实践取 6~8（Homebrew 6，ClickHouse/AlmaLinux 8）。我们按 8。
  # 想覆盖：VP_COUNTERS=10；想关掉：VP_COUNTERS=（置空）。
  #
  # 不能用 -DLLVM_VP_COUNTERS_PER_SITE 来设：上游只在 LLVM_LINK_LLVM_DYLIB=ON
  # （动态链接 LLVM）时才把它拼进编译标志，我们静态构建（BUILD_SHARED_LIBS=OFF）
  # 不生效。也正因如此，我们自己传的这份不会和上游自动追加的那份撞车 ——
  # 该选项只能出现一次，重复会报 "may only occur zero or one times!"。
  # 同最终构建：显式设 CFLAGS/CXXFLAGS，既带 value-profile 计数器，也用 -g0
  # 清掉宿主环境里继承的 -g。插桩版带 debug_info 只会让每个 TU 更大、链接更慢，
  # 对 profile 精度没有任何好处。
  local vpf="-g0"
  if [ -n "${VP_COUNTERS-8}" ]; then
    vpf="$vpf -Xclang -mllvm -Xclang -vp-counters-per-site=${VP_COUNTERS-8}"
  fi
  local vp=("-DCMAKE_C_FLAGS=$vpf" "-DCMAKE_CXX_FLAGS=$vpf")
  # 插桩构建故意不开 LTO：它只要跑得动、能产 profile，LTO 会让它慢一倍、内存翻倍。
  # profile 是编译期按模块采的，与链接期的 LTO 无关，所以最终构建开 Thin 不影响它。
  run_log train-config cmake -G Ninja -S "$LLVM_SRC/llvm" -B "$b" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS_RELEASE="$OPT_FLAGS" -DCMAKE_CXX_FLAGS_RELEASE="$OPT_FLAGS" \
    -DCMAKE_C_COMPILER="$HOST_CC" -DCMAKE_CXX_COMPILER="$HOST_CXX" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="$(train_targets)" \
    -DLLVM_BUILD_INSTRUMENTED=IR \
    -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_ENABLE_LTO=OFF -DBUILD_SHARED_LIBS=OFF \
    -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_BUILD_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF \
    ${vp[@]+"${vp[@]}"}
  run_log train-build cmake --build "$b" -j "$JOBS"
  # 自编译的 clang 资源目录里没有 compiler-rt。本轮训练不需要它（被编的程序
  # 不加 -fprofile-generate），但一旦有人拿它当 HOST_CC 复用，链接插桩程序就会
  # 卡在 libclang_rt.profile.a 上。顺手把系统的接过来，省得下次才炸。
  ensure_profile_rt "$b/bin/clang" ||
    warn "自编译 clang 的资源目录里没有 libclang_rt.profile.a（系统里也没找到对应架构的）；
       本轮训练不受影响；别把 $b/bin/clang 当 HOST_CC 用"
  mark "train-build-r1"
}

# 实际跑训练的那一段，train_run（清空重跑）和 append（增量累加）共用。
# $1=插桩构建目录 $2=轮次
run_workloads() {
  local b=$1 r=$2
  # %m 让同一二进制的所有进程写同一个文件，runtime 内部加锁在线合并。
  # 不用 %p 是因为 CDDA 一轮就是上万次 clang 调用，%p 会生成上万个几 MB 的
  # profraw，光 merge 就要几十分钟，磁盘也扛不住。
  local pf="$b/profiles/%m.profraw"
  mkdir -p "$WORK/logs"
  if want_stage corpus; then
    (
      export PATH="$b/bin:$PATH" JOBS LLVM_SRC
      export CLANG="$b/bin/clang" CLANGXX="$b/bin/clang++"
      # 把交叉目标也传进去：corpus.sh 会用它额外编一遍 aarch64，覆盖后端热路径
      # （前端与 target 无关，x86_64 那遍已经覆盖了）。
      export LLVM_PROFILE_FILE="$pf" TARGET_TRIPLE SYSROOT GCC_TOOLCHAIN
      bash "$TRAIN"
    ) 2>&1 | tee "$WORK/logs/corpus-r$r.log" \
      || die "第 $r 轮的合成语料失败（日志 $WORK/logs/corpus-r$r.log）"
  fi
  if [ "$LLVM_BOOTSTRAP" = 1 ] && want_stage bootstrap; then
    (
      export PATH="$b/bin:$PATH" JOBS LLVM_SRC
      export CLANG="$b/bin/clang" CLANGXX="$b/bin/clang++"
      # 自举编的是「LLVM 源码里的哪些后端」，决定会走到插桩 clang 的哪部分后端代码。
      # 必须跟最终产物一致（外加本机后端，让 CMake 能定出 default triple），
      # 否则采到的后端 profile 在最终二进制里匹配不到，纯属白采。
      export LLVM_PROFILE_FILE="$pf" BOOTSTRAP_OUT="$WORK/bootstrap-r$r"
      bt=$(train_targets)
      export BOOTSTRAP_TARGETS="$bt"
      bash "$BOOTSTRAP_SH"
    ) 2>&1 | tee "$WORK/logs/bootstrap-r$r.log" \
      || die "第 $r 轮的 LLVM 自举训练失败（日志 $WORK/logs/bootstrap-r$r.log）"
  fi
  # SDL3 有两处用途：tiles 档要链接它，android 档要它的头文件（上游 android
  # 的 CDDA 只有 TILES=1 这一种编法）。它本身那两百多个 C TU 也算语料。
  local want_sdl3=0
  if [ -n "$CDDA_SRC" ]; then
    case ",$CDDA_MODES," in *,tiles,*|*,android,*) want_sdl3=1 ;; esac
  fi
  if [ "$want_sdl3" = 1 ] && [ -n "$SDL3_SRC" ] && [ -f "$SDL3_SH" ] && want_stage sdl3; then
    (
      export PATH="$b/bin:$PATH" JOBS LLVM_PROFILE_FILE="$pf"
      export CLANG="$b/bin/clang" CLANGXX="$b/bin/clang++"
      export SDL3_OUT="$WORK/sdl3-r$r" SDL3_PREFIX="$WORK/sdl3-r$r/prefix"
      bash "$SDL3_SH" --src "$SDL3_SRC" --libs "$SDL3_LIBS" --jobs "$JOBS"
      # aarch64 交叉那遍：覆盖 Target/AArch64 与 Android target 路径。
      # image/ttf 交叉要 freetype/harfbuzz，代价不成比例，只编本体。
      if [ -n "$ANDROID_NDK_HOME" ]; then
        bash "$SDL3_SH" --src "$SDL3_SRC" --target android --ndk "$ANDROID_NDK_HOME" \
          --libs sdl3 --jobs "$JOBS" \
          --out "$WORK/sdl3-arm-r$r" --prefix "$WORK/sdl3-arm-r$r/prefix"
      fi
    ) 2>&1 | tee "$WORK/logs/sdl3-r$r.log" \
      || warn "第 $r 轮的 SDL3 没编过（日志 $WORK/logs/sdl3-r$r.log），CDDA tiles 会跳过，其余照常"
  fi
  if [ -n "$CDDA_SRC" ] && want_stage cdda; then
    (
      export PATH="$b/bin:$PATH" JOBS
      export CLANG="$b/bin/clang" CLANGXX="$b/bin/clang++"
      export LLVM_PROFILE_FILE="$pf" CDDA_OUT="$WORK/cdda-r$r"
      # android 档要 NDK：pgo.sh 里探测到了，但没 export 就传不进子进程
      export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-}"
      export ANDROID_NDK_ROOT="${ANDROID_NDK_ROOT:-}"
      [ -d "$WORK/sdl3-r$r/prefix/lib/pkgconfig" ] \
        && export SDL3_PREFIX="$WORK/sdl3-r$r/prefix"
      bash "$CDDA_SH" --src "$CDDA_SRC" --modes "$CDDA_MODES" --jobs "$JOBS"
    ) 2>&1 | tee "$WORK/logs/cdda-r$r.log" \
      || die "第 $r 轮的 CDDA 训练失败（日志 $WORK/logs/cdda-r$r.log，各档日志在 $WORK/cdda-r$r/）"
  fi
}

train_run() {  # $1=轮次（第 2 轮起复用同一份插桩 clang，只多跑一遍语料）
  local r=$1 b=$WORK/train-build-r1
  local what="$TRAIN"
  [ -n "$CDDA_SRC" ] && what="$what + CDDA:$CDDA_MODES"
  if [ -n "$SDL3_SRC" ] && [ -n "$CDDA_SRC" ]; then
    case ",$CDDA_MODES," in *,tiles,*) what="$what（含 SDL3）" ;; esac
  fi
  [ "$LLVM_BOOTSTRAP" = 1 ] && what="$what + LLVM自举"
  [ -n "${ONLY:-}" ] && what="$what（只跑 $ONLY）"
  say "第 $r 轮：跑训练（$what）"
  if stamped "train-run-r$1"; then echo "  已完成，跳过"; return; fi
  if [ "$DRY" = 1 ]; then
    want_stage corpus && echo "  \$ LLVM_PROFILE_FILE=$b/profiles/%m.profraw PATH=$b/bin:\$PATH bash $TRAIN"
    if [ "$LLVM_BOOTSTRAP" = 1 ] && want_stage bootstrap; then
      echo "  \$ ... bash $BOOTSTRAP_SH（构建目录 $WORK/bootstrap-r$r，后端 $(train_targets)）"
    fi
    if [ -n "$SDL3_SRC" ] && want_stage sdl3; then
      case ",$CDDA_MODES," in
        *,tiles,*|*,android,*) echo "  \$ ... bash $SDL3_SH --src $SDL3_SRC --libs $SDL3_LIBS --out $WORK/sdl3-r$r" ;;
      esac
    fi
    if [ -n "$CDDA_SRC" ] && want_stage cdda; then
      echo "  \$ ... bash $CDDA_SH --src $CDDA_SRC --modes $CDDA_MODES --out $WORK/cdda-r$r"
    fi
    echo "  （训练产物写到 $b/profiles/）"
    mark "train-run-r$1"; return
  fi
  # 只有第 1 轮清空；后续轮次往同一目录里累加，%m 会自动合并
  if [ "$r" -eq 1 ]; then rm -rf "$b/profiles"; fi
  mkdir -p "$b/profiles"
  run_workloads "$b" "$r"
  mark "train-run-r$1"
}

# 增量追加：用**同一个**插桩 clang 再跑一遍新语料，profile 按模块签名在线合并进
# 原有文件，已覆盖的代码不会因此丢失，新跑到的路径计数会加上。
# 之所以必须同一个插桩 clang：PGO 优化过的 clang 会改变 CFG，插桩点哈希跟着变，
# 跨轮次的 profraw 混进去会匹配不上。
append_train() {
  local r=$1 b=$WORK/train-build-r$1
  [ -d "$b" ] || die "找不到第 $r 轮的插桩构建目录（$b）。可能已 prune，只能重跑 scripts/pgo.sh round"
  [ -x "$b/bin/clang" ] || die "$b/bin/clang 不在了，只能重跑 scripts/pgo.sh round"
  say "用第 $r 轮的插桩 clang 追加训练（profile 增量合并，不清空）"
  if [ "$DRY" = 1 ]; then
    want_stage corpus && echo "  \$ LLVM_PROFILE_FILE=$b/profiles/%m.profraw PATH=$b/bin:\$PATH bash $TRAIN"
    if [ -n "$CDDA_SRC" ] && want_stage cdda; then
      echo "  \$ ... bash $CDDA_SH --src $CDDA_SRC --modes $CDDA_MODES --out $WORK/cdda-r$r"
    fi
    return 0
  fi
  mkdir -p "$b/profiles"
  run_workloads "$b" "$r"
  # stamp 要清掉，否则 merge 会以为这轮已完成
  rm -f "$WORK/stamp/train-run-r$r.done" "$WORK/stamp/profdata-r$r.done"
}

merge_profiles() {  # $1=轮次 $2=force（追加语料时重算）
  local r=$1 b=$WORK/train-build-r1 out force=${2:-0}
  out=$(profdata_of "$r")
  say "第 $r 轮：合并 profile -> $out"
  if [ "$force" = 0 ] && stamped "profdata-r$1"; then echo "  已完成，跳过"; return; fi
  mkdir -p "$WORK/profdata"
  [ "$DRY" = 1 ] || {
    # shellcheck disable=SC2012
    ls "$b"/profiles/*.profraw >/dev/null 2>&1 \
      || die "第 $r 轮没有产出任何 .profraw：训练脚本可能根本没调用插桩 clang"
  }
  run_log "merge-r$r" "$b/bin/llvm-profdata" merge -o "$out" "$b"/profiles/*.profraw
  [ "$DRY" = 1 ] || [ -s "$out" ] || die "合并结果为空: $out"
  mark "profdata-r$1"
}

# 训练构建与最终构建的优化级别必须一致，否则 IR PGO 会按 CFG 哈希把计数丢掉。
# 只做提醒：正确的修法是改 OPT_FLAGS 或重跑训练，不是把警告静默掉。
check_opt_consistency() {
  local cache=$WORK/train-build-r1/CMakeCache.txt f
  [ -f "$cache" ] || return 0
  f=$(sed -n 's/^CMAKE_CXX_FLAGS_RELEASE:[A-Z]*=//p' "$cache" | head -1)
  [ -n "$f" ] || return 0
  [ "$f" = "$OPT_FLAGS" ] && return 0
  warn "训练构建的优化级别是「$f」，最终构建是「$OPT_FLAGS」，不一致。
       IR PGO 会按 CFG 哈希丢弃不匹配函数的计数（hash mismatch），PGO 收益打折。
       让两边一致：改 OPT_FLAGS；如果训练那份才是对的，删
       $WORK/stamp/train-build-r1.done 后重跑 round。"
}

# 本地符号（static、匿名命名空间）的 profile 名是「源码绝对路径 + 函数名」，
# 也就是 profile 里记着训练机上的目录。换机器后目录不同，这些条目全部对不上，
# 而 llvm-profdata 一声不吭地丢掉计数 —— 表现是「PGO 似乎生效了，但目标后端里
# 的静态辅助函数一点没优化」。
#
# 修法不是把源码搬过去（要 root、还可能得 chmod /root），而是把 profile 里的
# 前缀改写成本机路径：llvm-profdata merge --remapping-file，写一份新文件，
# 原来那份不动。改完自己再验一遍，没改成功就退回原文件并说明。
#
# 缺失的根可能不止一个（llvm-project 与 compiler-rt/libcxx 分开克隆时就会这样），
# 每个根各自映射，默认都落到 LLVM_SRC，也可以用 PROFILE_ROOT_MAP 逐个指定。
prof_tool() { command -v llvm-profdata-19 || command -v llvm-profdata || true; }

# 从 --all-functions 的输出里认出「源码根」。本地符号的名字形如
#   /root/llvm-project/llvm/lib/Target/AArch64/X.cpp;<mangled>
# 分隔符在不同版本/不同输出模式下有 ; 和 : 两种，所以不按分隔符切，而是找
# 最后一个 /llvm/ /clang/ 这类锚点，前面的就是源码根 —— 两种格式都吃。
# 输出两列：根 + 锚点。判断「本机有没有」要看 <根>/<锚点>：compiler-rt 独立
# 克隆时根是它的**父目录**，而父目录（/root、/home/u）几乎总是存在，只看根
# 会把「根本没有 compiler-rt」误判成「路径都对得上」，然后静默丢计数。
profile_roots() {  # $1=profdata $2=profdata 工具
  "$2" show --all-functions "$1" 2>/dev/null | awk '
    /^  \// {
      line = substr($0, 3)
      n = split(line, p, "/")
      idx = 0
      for (i = 2; i <= n; i++)
        if (p[i] ~ /^(llvm|clang|lld|compiler-rt|libcxx|libcxxabi|runtimes)$/) idx = i
      if (idx > 1) {
        r = ""
        for (i = 2; i < idx; i++) r = r "/" p[i]
        cnt[r "\t" p[idx]]++
      }
    }
    END { for (k in cnt) printf "%d %s\n", cnt[k], k }' | sort -rn
}

# 输出「最终该用哪一份 profdata」。正常情况下就是入参本身。
prepare_profile() {  # $1=profdata
  local pd=$1 prof roots out map m left cnt root r new kv specf spec_h all c
  local -a badroots=()
  if [ ! -f "$pd" ] || [ "${PGO_CHECK_PATHS-1}" = 0 ]; then printf '%s\n' "$pd"; return; fi
  prof=$(prof_tool)
  if [ -z "$prof" ]; then
    echo "  （没有宿主 llvm-profdata，跳过源码路径检查）" >&2
    printf '%s\n' "$pd"; return
  fi
  echo "  检查 profile 里记录的源码路径（本地符号，几秒）" >&2
  roots=$(profile_roots "$pd" "$prof" || true)
  if [ -z "$roots" ]; then
    echo "  profile 里没有带路径的本地符号（或这份 llvm-profdata 读不了），跳过" >&2
    printf '%s\n' "$pd"; return
  fi
  while read -r cnt root anchor; do
    [ -n "${root:-}" ] || continue
    if [ -d "$root/${anchor:-}" ]; then
      echo "  $cnt 个本地符号：$root/${anchor:-}（存在）" >&2
    else
      echo "  $cnt 个本地符号：$root/${anchor:-}（本机没有）" >&2
      case " ${badroots[*]:-} " in
        *" $root "*) ;;
        *) badroots+=("$root") ;;
      esac
    fi
  done <<EOF
$roots
EOF
  [ "${#badroots[@]}" -gt 0 ] || { echo "  源码路径都对得上" >&2; printf '%s\n' "$pd"; return; }

  out=$WORK/profdata/$(basename "${pd%.profdata}").relocated.profdata
  if [ "${PGO_RELOCATE-1}" = 0 ] \
     || { [ ! -d "${LLVM_SRC:-}/llvm" ] && [ -z "${PROFILE_ROOT_MAP:-}" ]; }; then
    warn "profile 记的源码根 ${badroots[*]} 在本机不存在，那些函数的计数会被静默丢弃。"
    warn "两种修法：把源码放到同一路径（软链接，需要 root）；或者让脚本改写 profile："
    warn "    LLVM_SRC=<同一份 llvm-project> scripts/pgo.sh build"
    warn "（上面第二条默认就会做，现在没做是因为 PGO_RELOCATE=0，"
    warn "  或 LLVM_SRC 没设/不是一个 llvm-project）"
    warn "多个根各在各处时用 PROFILE_ROOT_MAP=\"旧1=新1 旧2=新2\" 指定落点。"
    printf '%s\n' "$pd"; return
  fi

  # 每个缺失根落到哪：PROFILE_ROOT_MAP 里显式写了就用它，否则一律 LLVM_SRC。
  # 多个根是正常情况 —— llvm-project 与 compiler-rt/libcxx 分开克隆时，各自的
  # 绝对路径都会进本地符号名。早先一见 nbad>1 就整体放弃，等于白丢。
  mkdir -p "$WORK/profdata"
  specf=$WORK/profdata/.roots.spec
  : > "$specf"
  for r in "${badroots[@]}"; do
    new=${LLVM_SRC:-}
    for kv in ${PROFILE_ROOT_MAP:-}; do
      case $kv in "$r="*) new=${kv#*=} ;; esac
    done
    printf '%s\t%s\n' "$r" "$new" >> "$specf"
  done
  if [ "${#badroots[@]}" -gt 1 ] && [ -z "${PROFILE_ROOT_MAP:-}" ]; then
    warn "${#badroots[@]} 个源码根都落到 $LLVM_SRC；若不是同一棵树（比如 compiler-rt"
    warn "单独克隆），用 PROFILE_ROOT_MAP=\"旧=新 旧2=新2\" 分别指定，否则会多套/少套一层。"
  fi
  while IFS="$(printf '\t')" read -r r new; do
    [ -n "$new" ] || warn "源码根 $r 没有落点（LLVM_SRC 为空），这些计数会丢"
    [ -z "$new" ] || [ -d "$new" ] || warn "映射目标 $new 在本机不存在（来自 $r）"
  done < "$specf"
  if [ -z "${LLVM_SRC:-}" ] && [ -z "${PROFILE_ROOT_MAP:-}" ]; then
    printf '%s\n' "$pd"; return
  fi

  # 换过 LLVM_SRC 之后不能复用旧的 relocated —— 文件名相同、内容却不是这套映射
  spec_h=$(cksum < "$specf" | cut -d' ' -f1)
  if [ -f "$out" ] && [ -f "$out.spec" ] \
     && [ "$(cat "$out.spec")" = "$spec_h" ] && [ "$out" -nt "$pd" ]; then
    echo "  已改写过的 profile: $out" >&2; printf '%s\n' "$out"; return
  fi

  # 名字表先落盘：一次 show 供后面按根匹配，避免每个根都 show 一遍
  all=$WORK/profdata/.names.txt
  "$prof" show --all-functions "$pd" 2>/dev/null \
    | sed -n 's/^  \(.*\):$/\1/p' > "$all"
  map=$WORK/profdata/.remap.txt
  # 最长前缀优先：/root/a 与 /root/a/b 同时缺失时，不能把后者的行算到前者头上
  awk -v specf="$specf" '
    BEGIN { while ((getline line < specf) > 0) {
              p = index(line, "\t"); if (p < 2) continue
              o = substr(line, 1, p - 1); if (o == "") continue
              O[++n] = o; N[o] = substr(line, p + 1) } }
    { best = ""; bl = -1
      for (i = 1; i <= n; i++) { o = O[i]
        if (length(o) > bl && substr($0, 1, length(o) + 1) == o "/") { best = o; bl = length(o) } }
      if (best != "") print $0, N[best] substr($0, length(best) + 1) }
  ' "$all" > "$map"
  m=$(wc -l < "$map" | tr -d ' ')
  if [ "${m:-0}" -eq 0 ]; then
    warn "没能从 profile 里取出 ${badroots[*]} 前缀的本地符号，跳过改写"
    printf '%s\n' "$pd"; return
  fi
  mkdir -p "$WORK/logs"
  rm -f "$out" "$out.spec"
  if ! "$prof" merge --remapping-file="$map" -o "$out" "$pd" >/dev/null 2>"$WORK/logs/profile-relocate.log"; then
    warn "改写 profile 失败（见 $WORK/logs/profile-relocate.log），退回原文件"
    printf '%s\n' "$pd"; return
  fi
  # 自验：改完还残留任一旧根，说明分隔符/名字格式和我猜的不一样，别拿它编一小时
  "$prof" show --all-functions "$out" 2>/dev/null \
    | sed -n 's/^  \(.*\):$/\1/p' > "$WORK/profdata/.names.out.txt"
  left=0
  # 用「旧名集合 ∩ 新名字集」判断，而不是看新名是否以旧根开头：短根是长根的
  # 父目录时（/root 与 /root/llvm-project），新路径本来就落在旧根下面。
  sort -u "$WORK/profdata/.names.out.txt" > "$WORK/profdata/.names.out.sorted"
  for r in "${badroots[@]}"; do
    c=$(comm -12 <(awk -v p="$r/" 'index($0, p) == 1' "$all" | sort -u) \
                 "$WORK/profdata/.names.out.sorted" | wc -l)
    left=$((left + c))
  done
  if [ "$left" -gt 0 ]; then
    warn "profile 改写后仍有 $left 条旧名没变 —— 格式和预期不同，退回原文件"
    warn "那就只能让源码路径一致：sudo ln -s $LLVM_SRC <旧根>（再 sudo chmod 711 /root）"
    rm -f "$out" "$out.spec"
    printf '%s\n' "$pd"; return
  fi
  printf '%s\n' "$spec_h" > "$out.spec"
  echo "  已把 $m 条本地符号的前缀改写 -> $out" >&2
  while IFS="$(printf '\t')" read -r r new; do
    echo "    $r -> $new" >&2
  done < "$specf"
  printf '%s\n' "$out"
}

final_build() {
  local pd=$1 fbuild=$WORK/build-cross fout=$WORK/llvm-install-pgo
  say "最终：clang 交叉编译 aarch64（带 profile）"
  if stamped final-pgo; then
    echo "  已完成，跳过"
    if [ -n "${PROFILE_FROM:-}" ]; then
      warn "$WORK 里已经有 final-pgo 的 stamp（以前编过），这次用的外部 profile 不会生效。"
      warn "要真的重编就换个干净的 WORK：WORK=~/pgo-work-arm PROFILE_FROM=... scripts/pgo.sh build"
    fi
    return
  fi
  check_opt_consistency
  pd=$(prepare_profile "$pd")
  [ "$DRY" = 1 ] || rm -rf "$fbuild" "$fout"
  # --gcc-toolchain 必须同时给 C 和 CXX：CMake 的 CMakeTestCCompiler 用 C 编译器
  # 做第一次链接探测，只给 CXX 的话探测必挂（crtbeginT.o / -lgcc 找不到），
  # 于是 project() 直接失败，连配置都完不成。
  #
  # 跨架构（x86_64 训练 → aarch64 构建）时，-O3 的循环向量化/展开看 TTI，两边
  # 能力不同，仍会有少量函数 CFG 不同、被报 hash mismatch。这些警告多数是
  # 「up to 0 count discarded」（训练时根本没执行过），属于噪音，不影响正确性。
  # PGO_WARN_MISMATCH=0 可以关掉，但不建议默认关。
  local extra="-g0"
  if [ -n "${GCC_TOOLCHAIN:-}" ]; then extra="$extra --gcc-toolchain=$GCC_TOOLCHAIN"; fi
  if [ "${PGO_WARN_MISMATCH-1}" = 0 ]; then
    extra="$extra -Wno-backend-plugin"
  fi
  # 一定要**显式**设 CMAKE_C_FLAGS / CMAKE_CXX_FLAGS：CMake 会用环境里的
  # CFLAGS/CXXFLAGS 初始化这两个变量，宿主 shell 里的 `-O2 -g` 就这样混进
  # 最终构建。生成的命令是 `$CXX_FLAGS $CXX_FLAGS_RELEASE`，所以 -O2 会被
  # 后面的 -O3 顶掉，但 -g 没有对应的关闭项 —— 二进制带着整套 debug_info
  # 出来（未 strip 的 clang 三四百 MB），makedk 的包里也跟着胖。
  # 显式给 -g0，既清了继承，也保证任何一路都不留调试信息。
  local tc=("-DCMAKE_C_FLAGS=$extra" "-DCMAKE_CXX_FLAGS=$extra")

  # 交叉构建时 host 是 x86_64，而 TARGETS 只有 AArch64/ARM —— LLVM 的 CMake
  # 判定「本机后端一个都没编」，把 LLVM_DEFAULT_TARGET_TRIPLE 置空，产物
  # clang --version 就报 `Target: unknown`。显式钉死这两个变量，同时不影响
  # 交叉：真正编目标代码仍走 CMAKE_CXX_COMPILER_TARGET=$TARGET_TRIPLE。
  local host3
  host3=${LLVM_HOST_TRIPLE:-$(triple_norm "$TARGET_TRIPLE")}
  # LTO：官方 NDK 的 +lto 就是 LLVM_ENABLE_LTO=Thin。ThinLTO 的 backend 在链接
  # 期并行跑，单个 clang 二进制（静态链全部 LLVM 库）在 8 GB 机器上全核并行会
  # 被 OOM 杀掉，所以把并行度压到 min(JOBS/2, 4)，可用 LTO_LINK_JOBS 覆盖。
  local lto lto_opts=() link_flags="-static -fuse-ld=lld"
  lto=$(lto_cmake)
  if [ "$lto" != OFF ]; then
    LTO_LINK_JOBS=${LTO_LINK_JOBS:-$(( JOBS / 2 ))}
    [ "$LTO_LINK_JOBS" -lt 2 ] && LTO_LINK_JOBS=2
    [ "$LTO_LINK_JOBS" -gt 4 ] && LTO_LINK_JOBS=4
    lto_opts+=("-DLLVM_PARALLEL_LINK_JOBS=$LTO_LINK_JOBS")
    [ "$lto" = Thin ] && link_flags="$link_flags -Wl,--thinlto-jobs=$LTO_LINK_JOBS"
    echo "  LTO=$lto，链接 backend 并行 $LTO_LINK_JOBS（内存紧就调小 LTO_LINK_JOBS）"
  fi
  run_log final-config cmake -G Ninja -S "$LLVM_SRC/llvm" -B "$fbuild" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_SYSTEM_NAME=Linux -DCMAKE_SYSTEM_PROCESSOR=aarch64 \
    -DCMAKE_C_COMPILER="$HOST_CC" -DCMAKE_CXX_COMPILER="$HOST_CXX" \
    -DCMAKE_C_COMPILER_TARGET="$TARGET_TRIPLE" -DCMAKE_CXX_COMPILER_TARGET="$TARGET_TRIPLE" \
    -DCMAKE_SYSROOT="$SYSROOT" \
    -DCMAKE_C_FLAGS_RELEASE="$OPT_FLAGS" \
    -DCMAKE_CXX_FLAGS_RELEASE="$OPT_FLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$link_flags" \
    -DCMAKE_FIND_LIBRARY_SUFFIXES=".a" \
    -DCMAKE_INSTALL_PREFIX="$fout" \
    -DCMAKE_SKIP_INSTALL_RPATH=TRUE \
    -DLLVM_INSTALL_TOOLCHAIN_ONLY=ON \
    -DLLVM_PROFDATA_FILE="$pd" \
    -DLLVM_TABLEGEN="$TBLGEN" -DCLANG_TABLEGEN="$CTBLGEN" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" \
    -DLLVM_TARGETS_TO_BUILD="$TARGETS" \
    -DLLVM_HOST_TRIPLE="$host3" -DLLVM_DEFAULT_TARGET_TRIPLE="$host3" \
    -DBUILD_SHARED_LIBS=OFF -DLLVM_ENABLE_LTO="$lto" -DLLVM_ENABLE_PIC=OFF \
    ${lto_opts[@]+"${lto_opts[@]}"} \
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_CURL=OFF \
    -DLLVM_ENABLE_FFI=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_MODULES=OFF \
    -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_BUILD_TESTS=OFF -DCLANG_INCLUDE_TESTS=OFF \
    -DCLANG_ENABLE_ARCMT=OFF \
    -DCLANG_VENDOR="${CLANG_VENDOR:-Android NDK r28b aarch64 repack}" \
    -DLLVM_VERSION_SUFFIX="" \
    ${tc[@]+"${tc[@]}"}
  run_log final-build cmake --build "$fbuild" --target install -j "$JOBS"
  mark final-pgo
  say "产物: $fout"
  echo "下一步: scripts/makedk.sh <官方NDK> $fout out/android-ndk-r28b"
}

# 打印本次实际生效的参数。新终端里先跑这个，确认路径都对得上再开两小时的构建。
config() {
  local f
  printf '工作目录      %s（%s）\n' "$WORK" "$(src_of WORK)"
  printf '并行度        %s\n' "$JOBS"
  echo
  local _ccp
  _ccp=$(type -P "$HOST_CC" 2>/dev/null || echo '（找不到）')
  printf '训练编译器    %s / %s\n' "$HOST_CC" "$HOST_CXX"
  printf '              %s\n' "$_ccp"
  case $_ccp in
    /data/data/com.termux/*)
      printf '              ↑ 这是 Termux 的 clang，不是容器里的，先修 PATH/链接\n' ;;
  esac
  printf 'LLVM 源码     %s\n' "${LLVM_SRC:-（没找到，需要 LLVM_SRC=<目录>）}"
  printf '              %s\n' "$(src_of LLVM_SRC)"
  # 手机和 PC 必须同一份源码，不然 profile 白采。这里直接把 commit 摆出来对账。
  if [ -n "${LLVM_SRC:-}" ]; then
    local _c _d
    if _c=$(git -C "$LLVM_SRC" rev-parse --short=12 HEAD 2>/dev/null); then
      _d=$(git -C "$LLVM_SRC" describe --tags --always 2>/dev/null || true)
      printf '               commit %s%s\n' "$_c" "${_d:+（$_d）}"
      # describe 出 "tag-N-gHASH" 说明 HEAD 在 tag 之后还有提交（跟着分支走）。
      # 浅克隆拿不到 tag 对象时 _d 只是一串 hash，不含 -g，这里也就不误报。
      case $_d in
        *-g?*)
          printf '               注意：当前不在任何 tag 上（%s），两台机器各自跟分支会漂，建议 checkout 到 release tag\n' "$_d"
          ;;
      esac
    fi
  fi
  printf '最终后端      %s\n' "$TARGETS"
  printf '              %s\n' "$(src_of TARGETS)"
  printf '训练后端      %s\n' "$(train_targets)"
  printf 'VP 计数器     %s（置空则关闭）\n' "${VP_COUNTERS-8}"
  printf '优化级别      %s（训练与最终共用）\n' "$OPT_FLAGS"
  printf 'LTO           %s（最终构建；LTO=off 关闭，full 慎用）\n' "$(lto_cmake)"
  printf 'mismatch 警告 %s\n' "$([ "${PGO_WARN_MISMATCH-1}" = 0 ] && echo 关 || echo 开)"
  [ -n "${PROFILE_FROM:-}" ] && printf '外部 profile  %s（build 时使用，不读 WORK/profdata）\n' "$PROFILE_FROM"
  echo
  printf '交叉目标      %s\n' "$TARGET_TRIPLE"
  printf 'musl 根       %s\n' "${MUSL_ROOT:-（没找到）}"
  printf 'SYSROOT       %s\n' "${SYSROOT:-（没找到）}"
  [ -n "$SYSROOT" ] && printf '              %s\n' "$(src_of SYSROOT)"
  printf 'GCC_TOOLCHAIN %s\n' "${GCC_TOOLCHAIN:-（没找到）}"
  # 这三项只喂 build（把 NDK 打出来那一步）。round 全程用自己的 clang，
  # 不碰 musl，所以在训练机上它们空着是正常的，别去折腾。
  if [ -z "$MUSL_ROOT" ] && [ -z "$SYSROOT" ]; then
    printf '              ↑ 这三项只有 build 用；round（训练）不需要，空着正常\n'
  fi
  echo
  printf 'LLVM 自举     %s\n' "$([ "$LLVM_BOOTSTRAP" = 1 ] && echo 开 || echo 关)"
  printf 'CDDA 源码     %s\n' "${CDDA_SRC:-（没找到，只跑合成语料）}"
  printf 'CDDA 档       %s\n' "$CDDA_MODES"
  printf 'SDL3 源码     %s\n' "${SDL3_SRC:-（没找到；tiles 档会因 SDL3 低于 3.4.0 跳过）}"
  # SDL3 是本项目自己编到 pgo-work/sdl3-r1/prefix 的，系统 pkg-config 看不到它；
  # 训练时 cdda.sh 会把它的 lib/pkgconfig 塞进 PKG_CONFIG_PATH。这里显示状态，
  # 免得手动 pkg-config --modversion sdl3 失败就以为坏了。
  if [ -d "$WORK/sdl3-r1/prefix/lib/pkgconfig" ]; then
    printf 'SDL3 前缀     %s（训练时自动进 PKG_CONFIG_PATH）\n' "$WORK/sdl3-r1/prefix"
  else
    printf 'SDL3 前缀     （还没编；tiles/android 档会先编它）\n'
  fi
  printf 'NDK           %s\n' "${ANDROID_NDK_HOME:-（没找到，android 档会跳过）}"
  # android 档只读 sysroot，不执行 NDK 里的宿主工具，所以手机上拿个
  # --sysroot-only 的骨架就能采到这一档 profile（不用先打 aarch64 NDK）。
  [ -n "$ANDROID_NDK_HOME" ] ||
    printf '              ↑ android 档只要 sysroot: scripts/fetch-ndk.sh --sysroot-only ./ndk-r28b\n'
  echo
  # 目录/文件级的硬校验；找不到时只提示，不在这里退出（preflight 会给出更准确的话）
  for f in "$LLVM_SRC" "$SYSROOT" "$GCC_TOOLCHAIN" "$CDDA_SRC" "$SDL3_SRC" "$ANDROID_NDK_HOME"; do
    [ -n "$f" ] && [ ! -e "$f" ] && printf '  ! 不存在: %s\n' "$f"
  done
  return 0
}

status() {
  echo "工作目录: $WORK"
  [ -d "$WORK" ] || { echo "  （还没开始）"; return; }
  local f
  for f in "$WORK"/stamp/*.done; do
    [ -e "$f" ] || continue
    printf '  [x] %-22s %s\n' "$(basename "$f" .done)" "$(cat "$f")"
  done
  for f in "$WORK"/profdata/*.profdata; do
    [ -e "$f" ] || continue
    printf '  profile: %-30s %s\n' "$(basename "$f")" "$(du -h "$f" | cut -f1)"
  done
  local d sz total=0
  for d in "$WORK"/train-build-* "$WORK"/build-cross "$WORK"/llvm-install-pgo "$WORK"/sdl3-r* "$WORK"/sdl3-arm-r* "$WORK"/cdda-r* "$WORK"/bootstrap-r*; do
    [ -d "$d" ] || continue
    sz=$(du -sm "$d" 2>/dev/null | cut -f1)
    total=$((total + sz))
    printf '  目录: %-24s %sMB\n' "$(basename "$d")" "$sz"
  done
  if [ "$total" -gt 0 ]; then
    printf '  合计占用 %sMB（scripts/pgo.sh prune 可清中间目录）\n' "$total"
  fi
  if [ -d "$WORK/logs" ]; then
    echo "  日志: $WORK/logs/（train-config / train-build / corpus / bootstrap / cdda / merge / final-*）"
  fi
  return 0
}

# 删掉插桩构建目录和交叉构建目录，保留 profile / stamp / 最终产物。
# 已经落 stamp 的步骤不会自动重跑，所以删目录是安全的；真要重跑就删对应 stamp。
prune() {
  [ -d "$WORK" ] || die "工作目录不存在: $WORK"
  local d sz total=0 sub
  for d in "$WORK"/train-build-* "$WORK"/build-cross "$WORK"/sdl3-r* "$WORK"/sdl3-arm-r* "$WORK"/cdda-r* "$WORK"/bootstrap-r*; do
    [ -d "$d" ] || continue
    sz=$(du -sm "$d" 2>/dev/null | cut -f1)
    echo "  删除 $(basename "$d")（${sz}MB）"
    # CDDA 的构建树是 git worktree，直接 rm 会在 CDDA 的 .git/worktrees 里留脏条目
    if [ -n "$CDDA_SRC" ] && [ -d "$CDDA_SRC/.git" ]; then
      for sub in "$d"/*/; do
        [ -f "$sub/.cdda-ready" ] || continue
        git -C "$CDDA_SRC" worktree remove --force "${sub%/}" 2>/dev/null || true
      done
      git -C "$CDDA_SRC" worktree prune 2>/dev/null || true
    fi
    rm -rf "$d"
    total=$((total + sz))
  done
  echo "共释放 ${total}MB。profile、stamp 和 llvm-install-pgo 都保留了。"
  echo "要重跑某一步：rm $WORK/stamp/<步骤名>.done"
}

# ---------------------------------------------------------------- 主流程

latest_round() {
  local n=0 d k
  for d in "$WORK"/train-build-r*; do
    [ -d "$d" ] || continue
    k=${d##*-r}
    case $k in ''|*[!0-9]*) continue ;; esac
    [ "$k" -gt "$n" ] && n=$k
  done
  echo "$n"
}

# 每个命令开头打印一行生效参数，避免在新终端里对着一堆默认值猜
config_brief() {
  printf '  源码 %s\n' "${LLVM_SRC:-无}"
  printf '  后端 %s（训练 %s）\n' "$TARGETS" "$(train_targets)"
  printf '  sysroot %s | CDDA %s | NDK %s\n' \
    "${SYSROOT:-无}" "${CDDA_SRC:-无}" "${ANDROID_NDK_HOME:-无}"
}

case $CMD in
  config) config ;;
  status) status ;;
  prune) prune ;;
  round)
    require_src
    preflight_train
    mkdir -p "$WORK"
    config_brief
    for r in $(seq 1 "$ROUNDS"); do
      prev=""
      [ "$r" -gt 1 ] && prev=$(profdata_of $((r - 1)))
      train_build "$r" "$prev"
      train_run "$r"
      merge_profiles "$r"
    done
    echo
    echo "第 $ROUNDS 轮完成。提醒：同一份语料重复跑不会提升覆盖率，"
    echo "想扩大覆盖用 scripts/pgo.sh append 加新语料。"
    ;;
  append)
    require_src
    preflight_train 0
    mkdir -p "$WORK"
    ar=$(latest_round)
    [ "$ar" -gt 0 ] || die "还没有可复用的插桩 clang，直接跑 scripts/pgo.sh round --rounds 1"
    append_train "$ar"
    merge_profiles "$ar" 1
    echo
    echo "profile 已更新到 $(profdata_of "$ar")"
    echo "重跑 scripts/pgo.sh build --rounds $ar 才会编出带新 profile 的包"
    ;;
  build)
    require_src
    preflight_final
    mkdir -p "$WORK"
    if [ -n "${PROFILE_FROM:-}" ]; then
      # 外部 profile：通常是别的机器（aarch64 上原生训练）产出的，拷过来直接用。
      # 不给相对路径留坑：final_build 里传的是 cmake -DLLVM_PROFDATA_FILE=，
      # 相对路径会按构建目录解析。
      [ -f "$PROFILE_FROM" ] || die "PROFILE_FROM 指向的文件不存在: $PROFILE_FROM"
      pd=$(cd "$(dirname "$PROFILE_FROM")" && pwd)/$(basename "$PROFILE_FROM")
      echo "使用外部 profile：$pd"
    else
      pd=$(profdata_of "$ROUNDS")
    fi
    if [ "$DRY" = 0 ] && [ -z "${PROFILE_FROM:-}" ] && [ ! -f "$pd" ]; then
      echo "找不到 $pd" >&2
      if ls "$WORK"/profdata/*.profdata >/dev/null 2>&1; then
        echo "当前 WORK 下现有的 profdata：" >&2
        ls -1 "$WORK"/profdata/*.profdata | sed 's/^/  /' >&2
        echo "（round 号对不上？用 --rounds N 指定实际轮次）" >&2
      else
        ow=$(other_works)
        if [ -n "$ow" ]; then
          echo "当前 WORK（$WORK）下没有，但 $ow 里有：" >&2
          ls -1 "$ow"/profdata/*.profdata | sed 's/^/  /' >&2
          echo >&2
          die "数据在别的目录（多半是终端重开后 WORK 丢了）：
       WORK=$ow scripts/pgo.sh build --rounds $ROUNDS"
        fi
        echo "（$WORK 下一个都没有 —— 训练阶段没跑到 merge，通常是插桩构建先挂了）" >&2
      fi
      die "先跑 scripts/pgo.sh round --rounds $ROUNDS"
    fi
    final_build "$pd"
    ;;
  all)
    require_src
    preflight_train; preflight_final
    mkdir -p "$WORK"
    config_brief
    for r in $(seq 1 "$ROUNDS"); do
      prev=""
      [ "$r" -gt 1 ] && prev=$(profdata_of $((r - 1)))
      train_build "$r" "$prev"
      train_run "$r"
      merge_profiles "$r"
    done
    final_build "$(profdata_of "$ROUNDS")"
    ;;
  *) usage ;;
esac
