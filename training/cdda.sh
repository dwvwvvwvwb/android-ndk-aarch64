#!/usr/bin/env bash
#
# CDDA 训练 workload：用插桩 clang 编 Cataclysm-DDA 的真实源码。
#
# 为什么编 CDDA 有用：PGO 记录的是 **clang 进程自己** 的执行轨迹。编一个
# 一千多个 TU 的 C++17 工程，等价于让 clang 把真实项目的重载决议、模板
# 实例化、诊断、后端优化都走一遍 —— 这正是 NDK 用户天天在干的事。
# 编出来的 cataclysm 能不能跑、跑起来对不对，跟 profile 无关，所以这里
# 只编不跑。
#
# 三种配置（对应 doc/c++/COMPILING.md）：
#   curses   Linux 原生字符版        make RELEASE=1 LOCALIZE=0
#   tiles    Linux 原生 SDL3 图形版  make TILES=1 SOUND=1 RELEASE=1
#   android  Linux 交叉到 aarch64    NDK sysroot + --target
#
# 用法:
#   training/cdda.sh --src ~/Cataclysm-DDA --modes curses,tiles,android
#   training/cdda.sh --src ~/Cataclysm-DDA --modes curses --dry-run
#
# 由 pgo.sh 调用时环境里已有: CLANG / CLANGXX / JOBS / LLVM_PROFILE_FILE
#
# 注意：make 是原地构建（obj 目录在源码树里），三种配置的 .o 不能复用，
# 这里给每种配置各开一个 git worktree，互不污染，磁盘只多出源码文本。
set -euo pipefail

PROG=$(basename "$0")
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${CDDA_OUT:-$ROOT/pgo-work/cdda}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
CLANG=${CLANG:-clang}
CLANGXX=${CLANGXX:-clang++}
SRC=${CDDA_SRC:-}
MODES=${CDDA_MODES:-curses}
NDK=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
ANDROID_API=${ANDROID_API:-24}
DRY=0

say()  { printf '[%s] %s\n' "$PROG" "$*"; }
warn() { printf '[%s] 警告: %s\n' "$PROG" "$*" >&2; }
die()  { printf '[%s] 错误: %s\n' "$PROG" "$*" >&2; exit 1; }
run()  { if [ "$DRY" = 1 ]; then printf '  $ %s\n' "$*"; else "$@"; fi; }

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

while [ $# -gt 0 ]; do
  case $1 in
    --src)   SRC=${2:?--src 需要目录}; shift ;;
    --src=*) SRC=${1#*=} ;;
    --out)   OUT=${2:?--out 需要目录}; shift ;;
    --out=*) OUT=${1#*=} ;;
    --modes) MODES=${2:?--modes 需要值}; shift ;;
    --modes=*) MODES=${1#*=} ;;
    --jobs)  JOBS=${2:?--jobs 需要数字}; shift ;;
    --jobs=*) JOBS=${1#*=} ;;
    --ndk)   NDK=${2:?--ndk 需要目录}; shift ;;
    --ndk=*) NDK=${1#*=} ;;
    --api)   ANDROID_API=${2:?--api 需要数字}; shift ;;
    --api=*) ANDROID_API=${1#*=} ;;
    --dry-run) DRY=1 ;;
    -h|--help) usage ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

[ -n "$SRC" ] || die "请用 --src <Cataclysm-DDA 目录> 指定源码"
SRC=$(cd "$SRC" && pwd) || die "源码目录不存在"
[ -f "$SRC/Makefile" ] && [ -d "$SRC/src" ] || die "$SRC 不像 CDDA 源码（缺 Makefile 或 src/）"

# --- 前置信息 -------------------------------------------------------------
cdda_version() {
  local f
  for f in "$SRC/src/version.h" "$SRC/src/version.cpp"; do
    [ -f "$f" ] || continue
    # "0.H-dev" / "0.G" 这种，取第一个带引号的短字符串
    grep -hoE '"[0-9][0-9. G-Za-z_-]{0,20}"' "$f" 2>/dev/null | head -1 | tr -d '"' || true
    return 0
  done
}
# 自己编的 SDL3 装在非系统前缀时，让 pkg-config 先看到它（tiles 与 android 都要）
if [ -n "${SDL3_PREFIX:-}" ] && [ -d "$SDL3_PREFIX/lib/pkgconfig" ]; then
  export PKG_CONFIG_PATH="$SDL3_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  say "SDL3 前缀: $SDL3_PREFIX（已加进 PKG_CONFIG_PATH）"
elif [ -n "${SDL3_PREFIX:-}" ]; then
  warn "SDL3_PREFIX=$SDL3_PREFIX 里没有 lib/pkgconfig，pkg-config 看不到 sdl3"
fi

_v=$(cdda_version || true)
say "源码: $SRC（版本 ${_v:-未知}）"
[ -f "$SRC/doc/c++/COMPILING.md" ] || warn "没找到 doc/c++/COMPILING.md，这可能是很老的 CDDA"

command -v "$CLANGXX" >/dev/null 2>&1 || die "找不到 $CLANGXX"
"$CLANGXX" --version 2>/dev/null | head -1 | grep -qi clang || die "$CLANGXX 不是 clang"

# --- 每种配置一个独立源码树 ------------------------------------------------
# git worktree 只多出工作区文件（源码 + data，几百 MB），obj 各自独立。
# 非 git 源码树退化成完整复制。
prepare_tree() {  # $1=配置名；成功时向 stdout 打出目录
  local name=$1
  local dst=$OUT/$name
  if [ -e "$dst/.cdda-ready" ]; then
    # 复用时源码可能已经往前走了（append 场景），worktree 要跟上；
    # make 会按时间戳重编受影响的部分。
    if git -C "$SRC" rev-parse --git-dir >/dev/null 2>&1; then
      local cur new
      cur=$(git -C "$dst" rev-parse HEAD 2>/dev/null || true)
      new=$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)
      if [ -n "$new" ] && [ "$cur" != "$new" ]; then
        say "  源码有新提交（${cur:0:8} -> ${new:0:8}），worktree 跟上" >&2
        run git -C "$dst" checkout --detach --force "$new" >&2
      fi
    fi
    printf '%s\n' "$dst"; return 0
  fi
  mkdir -p "$OUT"
  if [ -e "$dst" ]; then
    # 上次中途失败留下的目录：make 的 obj 可能是坏的，重建
    [ "$DRY" = 1 ] || rm -rf "$dst"
  fi
  if git -C "$SRC" rev-parse --git-dir >/dev/null 2>&1; then
    run git -C "$SRC" worktree add --detach --force "$dst" HEAD >&2
  else
    say "  非 git 源码，整树复制到 $dst（慢，占用大）"
    [ "$DRY" = 1 ] || { mkdir -p "$dst"; (cd "$SRC" && tar -cf - --exclude=.git .) | tar -xf - -C "$dst"; }
  fi
  [ "$DRY" = 1 ] || : > "$dst/.cdda-ready"
  printf '%s\n' "$dst"
}

# --- 三种配置 --------------------------------------------------------------

# 原生构建会用到的公共 make 参数
make_native() {  # $1=树 $2..=其余参数
  local tree=$1; shift
  local log
  log=$OUT/$(basename "$tree").log
  say "  日志: $log"
  if [ "$DRY" = 1 ]; then
    printf '  $ (cd %s && make -j%s %s)\n' "$tree" "$JOBS" "$*"
    return 0
  fi
  ( cd "$tree" && make -j "$JOBS" "$@" ) >"$log" 2>&1
}

mode_curses() {
  local tree; tree=$(prepare_tree curses)
  say "curses: 原生字符版（ncursesw）"
  if ! pkg-config --exists ncursesw 2>/dev/null && [ "$DRY" = 0 ]; then
    warn "pkg-config 找不到 ncursesw，构建很可能失败；先跑 scripts/deps-debian.sh --install --cdda"
  fi
  # 不传 TILES/CCACHE：CDDA 的 Makefile 用 ifdef 判它们，写成 TILES=0 也算"定义了"，
  # 会误开 tiles 分支。ASTYLE/TESTS 是 ifeq 比值的，可以显式关：
  # ASTYLE=0 省掉那条「does not have astyle」；TESTS=0 不编 tests（它们只为跑
  # 单元测试，链接命令还更短，容易挂）。
  make_native "$tree" version prefix cataclysm \
    RELEASE=1 LOCALIZE=0 CLANG=1 ASTYLE=0 TESTS=0 \
    CC="$CLANG" CXX="$CLANGXX" || {
      tail -30 "$OUT/curses.log" >&2
      die "curses 构建失败（完整日志 $OUT/curses.log）"
    }
  [ "$DRY" = 1 ] || say "  ok: $tree/cataclysm"
}

mode_tiles() {
  local tree; tree=$(prepare_tree tiles)
  say "tiles: 原生 SDL3 图形版"
  # 上游 2026-08 起只有 SDL3，且要求 >= 3.4.0
  if [ "$DRY" = 0 ]; then
    if pkg-config --exists sdl3 2>/dev/null; then
      if ! pkg-config --atleast-version=3.4.0 sdl3 2>/dev/null; then
        warn "SDL3 版本 $(pkg-config --modversion sdl3)，低于要求的 3.4.0，跳过 tiles"
        return 0
      fi
      # TILES=1 要 image/ttf，SOUND=1 要 mixer；缺一个 make 都会在后期炸成一片
      # 头文件找不到，不如在这里说清楚。
      local m miss=()
      for m in sdl3-image sdl3-ttf sdl3-mixer; do
        pkg-config --exists "$m" 2>/dev/null || miss+=("$m")
      done
      if [ ${#miss[@]} -gt 0 ]; then
        warn "缺 ${miss[*]} 的 .pc，跳过 tiles（放 SDL_* 源码到 ~/，pgo.sh 会先编）"
        return 0
      fi
      # CDDA 的 data/shaders 要 tools/build_shaders.py 调 glslangValidator。
      # 缺了会在链接阶段炸，且提示埋在 make 的几百行里，不如提前说。
      if ! command -v glslangValidator >/dev/null 2>&1; then
        warn "缺 glslangValidator（apt: glslang-tools），跳过 tiles"
        return 0
      fi
    elif pkg-config --exists sdl2 2>/dev/null; then
      say "  只有 SDL2（老版 CDDA），按老版走"
    else
      warn "缺 sdl3/sdl2 的 .pc，跳过 tiles（不影响 PGO，只是少一份 workload）"
      return 0
    fi
  fi
  # 显式给目标：默认目标 all 还会编 tests/，而 tests 只链 cataclysm.a、不带 SDL
  # 那串库，一个 cata_test 链接失败就让整档前面几千个 TU 白等。version/prefix
  # 两个 phony 是 all 的第一批依赖，负责生成 version.h / prefix.h，新 worktree
  # 里必须带上（它们是空目标，代价为零）。
  make_native "$tree" version prefix cataclysm-tiles \
    RELEASE=1 LOCALIZE=0 CLANG=1 ASTYLE=0 TILES=1 SOUND=1 \
    CC="$CLANG" CXX="$CLANGXX" || {
      tail -30 "$OUT/tiles.log" >&2
      warn "tiles 主程序构建失败，跳过（curses 的 profile 已经够用）"
      return 0
    }
  [ "$DRY" = 1 ] || say "  ok: $tree/cataclysm-tiles"
}

find_ndk_sysroot() {
  local ndk=$1 p
  for p in "$ndk/toolchains/llvm/prebuilt/linux-x86_64/sysroot" \
           "$ndk/toolchains/llvm/prebuilt/linux-aarch64/sysroot"; do
    [ -d "$p" ] && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}

# 交叉到 android 时 clang 强制 --rtlib=compiler-rt：链接要 libclang_rt.builtins
# 和 libunwind。我们用的是自己编的 clang（只带 clang;lld），资源目录里没有这两样；
# NDK 自带的那份在 <ndk>/toolchains/llvm/prebuilt/*/lib/clang/*/lib/linux/。
# 而 clang 19 按 <资源目录>/lib/<归一化 triple>/ 去找，还去掉了 -<arch> 后缀，
# 于是 ld.lld 报「cannot open .../lib/aarch64-unknown-linux-android24/
# libclang_rt.builtins.a」和「unable to find -l:libunwind.a」。这里把 NDK 的
# 链接成它要的名字，不复制、不改 NDK。
link_android_runtimes() {  # $1=clang $2=aarch64-linux-androidNN $3=NDK
  local cc=$1 t=$2 ndk=$3 res triple dir d ndkres b u
  res=$("$cc" -print-resource-dir 2>/dev/null) || return 1
  triple=$("$cc" --target="$t" -print-target-triple 2>/dev/null) || return 1
  [ -n "$res" ] && [ -n "$triple" ] || return 1
  ndkres=
  for d in "$ndk"/toolchains/llvm/prebuilt/*/lib/clang/*; do
    [ -f "$d/lib/linux/libclang_rt.builtins-aarch64-android.a" ] && { ndkres=$d; break; }
  done
  if [ -z "$ndkres" ]; then
    warn "NDK 里没有 libclang_rt.builtins-aarch64-android.a（--sysroot-only 的骨架就是这样）"
    warn "android 档的链接会失败，编译与 profile 不受影响；要链接就用完整 NDK"
    return 1
  fi
  dir=$res/lib/$triple
  mkdir -p "$dir" || return 1
  b=$ndkres/lib/linux/libclang_rt.builtins-aarch64-android.a
  u=$ndkres/lib/linux/aarch64/libunwind.a
  ln -sf "$b" "$dir/libclang_rt.builtins.a" || return 1
  ln -sf "$b" "$dir/libclang_rt.builtins-aarch64.a" || return 1
  if [ -f "$u" ]; then
    ln -sf "$u" "$dir/libunwind.a" || return 1
  else
    warn "NDK 里没有 lib/linux/aarch64/libunwind.a，链接会卡在 -l:libunwind.a"
  fi
  say "  android runtime: $dir（builtins/libunwind 链自 NDK）"
}

mode_android() {
  local tree; tree=$(prepare_tree android)
  say "android: 交叉到 aarch64-linux-android$ANDROID_API"
  # 交叉只用 sysroot（纯数据），NDK 里的宿主 clang 一个都不会跑 —— 所以
  # --sysroot-only 的目录就够，手机上不必装 4.5GB 的完整 NDK。
  local hint="只要 sysroot 就够: scripts/fetch-ndk.sh --sysroot-only ./ndk-r28b，然后 export ANDROID_NDK_HOME=\$PWD/ndk-r28b"
  [ -n "$NDK" ] || { warn "没设 ANDROID_NDK_HOME / ANDROID_NDK_ROOT，跳过 android（其余档照常跑）"; say "$hint"; return 0; }
  [ -d "$NDK" ] || { warn "NDK 目录不存在: $NDK，跳过 android"; return 0; }
  local sysroot; sysroot=$(find_ndk_sysroot "$NDK") \
    || { warn "$NDK 里找不到 NDK sysroot，跳过 android"; say "$hint"; return 0; }
  say "  sysroot: $sysroot"

  local triple="aarch64-linux-android$ANDROID_API"
  [ "$DRY" = 1 ] || link_android_runtimes "$CLANG" "$triple" "$NDK" || true

  # 上游的 android 构建只有一种配置：TILES=1 SOUND=1（android/app/build.gradle
  # 走 CMake 编的就是 tiles 版）。curses + __ANDROID__ 是上游**不存在**的组合：
  #   - system_locale.cpp 在 __ANDROID__ 下 include "sdl_wrappers.h" → 要 SDL3 头
  #   - uilist.cpp 在 __ANDROID__ 下 include <jni.h> 并调 GetAndroidJNIEnv()，
  #     这条声明来自 sdltiles.h → sdl_wrappers.h，只有 TILES=1 才进得来
  # 所以这里跟着上游走 TILES=1 SOUND=1。SDL3 的头文件与架构无关，直接用宿主
  # 那份前缀（pkg-config 给的 -isystem）；链接必然失败（bionic 对 glibc），
  # 但我们要的只是 clang 编 TU 时的轨迹。
  local need=(sdl3 sdl3-image sdl3-ttf sdl3-mixer) miss=() m
  for m in "${need[@]}"; do pkg-config --exists "$m" 2>/dev/null || miss+=("$m"); done
  if [ "${#miss[@]}" -gt 0 ]; then
    warn "android 档要 SDL3 的头文件，pkg-config 找不到: ${miss[*]}"
    warn "上游的 android 只有 TILES=1 SOUND=1 这一种编法；缺 SDL3 头时 curses 配置在"
    warn "__ANDROID__ 分支上必然报 SDL/JNI 头缺失，所以这一档跳过"
    warn "当前 SDL3_PREFIX=${SDL3_PREFIX:-（未设）}  PKG_CONFIG_PATH=${PKG_CONFIG_PATH:-（空）}"
    warn "先让训练跑 SDL3（pgo.sh 的 round/append 会自动做），或 export PKG_CONFIG_PATH=<SDL3前缀>/lib/pkgconfig"
    return 0
  fi
  say "  跟上游一致：TILES=1 SOUND=1（SDL3 头取自 $(pkg-config --variable=includedir sdl3)）"

  # -fuse-ld=lld 只能出现在链接命令行。放进 CC/CXX 会污染每一次 -c 编译，
  # 而 CDDA 开着 -Werror，于是每个 TU 都挂在
  # "argument unused during compilation: '-fuse-ld=lld'" 上 —— 这是 android 档
  # 只编过几十个 TU 的主因。改用 LDFLAGS 传，编译阶段就干净了。
  # -Wno-unused-command-line-argument 是保险：Makefile 还会塞别的链接期参数。
  local ccx=("$CLANGXX" "--target=$triple" "--sysroot=$sysroot" \
             "-Wno-unused-command-line-argument")
  local cc=("$CLANG" "--target=$triple" "--sysroot=$sysroot" \
            "-Wno-unused-command-line-argument")

  # CDDA 的 Makefile 会按 uname 判 NATIVE=linux64 并塞 -m64，交叉时那是致命的。
  # 先 dry-run 探一下，探到就直接告诉用户，别浪费时间编一半。
  if [ "$DRY" = 0 ]; then
    if ( cd "$tree" && make -n RELEASE=1 CC=cc CXX=c++ 2>/dev/null ) | grep -q -- ' -m64 '; then
      warn "Makefile 给本机会加 -m64，交叉会失败；android 档只能尽量编，跳过"
      return 0
    fi
  fi

  # 链接基本不可能过（SDL3 的 android 库、本地化资源都没有），所以允许失败：
  # 只要有一批 TU 编过，clang 的 profile 就已经采到了。
  local log=$OUT/android.log rc=0
  # 显式给目标 cataclysm-tiles，不要默认的 all：all 会额外编
  #   - style-json（LINTJSON 默认 1）→ 用交叉 clang 编出 json_formatter.cgi，
  #     然后当宿主程序执行 → "cannot locate symbol _ZTTNSt6__ndk1..."
  #   - zzip（另一个宿主工具，同样编成 android 二进制跑不了）
  #   - $(L10N)、tests
  # 这三类都是「在本机跑的小工具」，跨到 android 必然跑不起来，和采 profile
  # 毫无关系的几百条报错就是这么来的。
  #
  # WARNINGS= CXX_WARNINGS= ：上游的 android 代码（JNI 那几处
  # `( JNIEnv * )GetAndroidJNIEnv()`）本来就没打算过 -Wold-style-cast，
  # 他们的 android 构建走 CMake、不带这套 -Werror。我们只是采 profile，
  # 不该因为风格警告中断编译 —— 清空这两组即可（不传 -Werror 也没有噪音）。
  local mkflags=(cataclysm-tiles RELEASE=1 LOCALIZE=0 CLANG=1 ASTYLE=0 TESTS=0
                 LINTJSON=0 TILES=1 SOUND=1 WARNINGS= CXX_WARNINGS=)
  if [ "$DRY" = 1 ]; then
    printf '  $ (cd %s && make -j%s -k %s CC="%s" CXX="%s" LDFLAGS=-fuse-ld=lld)\n' \
      "$tree" "$JOBS" "${mkflags[*]}" "${cc[*]}" "${ccx[*]}"
    return 0
  fi
  ( cd "$tree" && make -j "$JOBS" -k "${mkflags[@]}" \
      "CC=${cc[*]}" "CXX=${ccx[*]}" LDFLAGS=-fuse-ld=lld ) >"$log" 2>&1 || rc=$?
  local objs
  objs=$(find "$tree/obj" -name '*.o' 2>/dev/null | wc -l)
  if [ "$objs" -gt 0 ]; then
    say "  partial ok: 编过 $objs 个 TU（exit=$rc，日志 $log）"
    # 剩下的失败基本只有两类：SDL3 的 android 版库里才有实现（链接期），
    # 以及 NDK sysroot 与宿主前缀混用带来的个别头文件差异。都不是环境坏了。
    local nf
    nf=$(grep -c 'fatal error:.*not found' "$log" 2>/dev/null || true)
    if [ "${nf:-0}" -gt 0 ]; then
      say "  其中 $nf 个 TU 挂在缺失的头文件上（grep 'fatal error' $log 看具体）"
    fi
  else
    warn "  android 档一个 TU 都没编过（exit=$rc），看 $log 前 20 行："
    head -20 "$log" >&2 || true
  fi
  return 0
}

# --- 主流程 ----------------------------------------------------------------
mkdir -p "$OUT"
# append 场景默认复用已有构建树（make 增量），想强制全量重编就 CDDA_FRESH=1
if [ "${CDDA_FRESH:-0}" = 1 ]; then
  say "CDDA_FRESH=1：丢弃构建标记，重新全量编译"
  rm -f "$OUT"/*/.cdda-ready
fi
IFS=',' read -r -a _modes <<< "$MODES"
say "配置: ${_modes[*]}   并行: $JOBS   输出: $OUT"
[ -n "${LLVM_PROFILE_FILE:-}" ] && say "profile: $LLVM_PROFILE_FILE"

for m in "${_modes[@]}"; do
  case $m in
    curses)  mode_curses ;;
    tiles)   mode_tiles ;;
    android) mode_android ;;
    all)     mode_curses; mode_tiles; mode_android ;;
    *) die "未知配置: $m（可选 curses / tiles / android / all）" ;;
  esac
done

if [ "$DRY" = 0 ]; then
  sz=$(du -sh "$OUT" 2>/dev/null | cut -f1)
  # profile 不在 $OUT 里：LLVM_PROFILE_FILE 指到 pgo.sh 的 train-build-r*/profiles/。
  # 以前这里数 $OUT 下的 profraw，永远是 0，看着像训练白跑。
  _pfdir=""
  case ${LLVM_PROFILE_FILE:-} in
    */*) _pfdir=${LLVM_PROFILE_FILE%/*} ;;
  esac
  if [ -n "$_pfdir" ] && [ -d "$_pfdir" ]; then
    n=$(find "$_pfdir" -name '*.profraw' 2>/dev/null | wc -l)
    psz=$(du -sh "$_pfdir" 2>/dev/null | cut -f1)
    say "结束：构建产物 $OUT（$sz）；profile 在 $_pfdir（$n 个 profraw，$psz）"
  else
    say "结束：构建产物 $OUT（$sz）"
    warn "没设 LLVM_PROFILE_FILE，profile runtime 会把 default_*.profraw 写进各编译进程的 cwd"
  fi
fi
