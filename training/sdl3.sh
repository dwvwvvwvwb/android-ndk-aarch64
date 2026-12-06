#!/usr/bin/env bash
#
# SDL3 训练 workload：用插桩 clang 编 SDL3（host 上再叠 image / ttf / mixer），边编边采 profile。
#
# 为什么编 SDL3 也算语料：CDDA 的 tiles 档要 SDL3 >= 3.4.0，外加 SDL3_image、
# SDL3_ttf，bookworm 一个都不带，只能自己编。而 PGO 采的是 **clang 进程自己**
# 的轨迹 —— 用插桩 clang 编 SDL3 的二百多个 C TU（叠上 image/ttf/mixer 更多），
# 就多走一遍 C 前端、SIMD intrinsics 的 lowering 和各平台 backend 的条件编译。
# 边际成本是零：被编的代码不需要加任何插桩 flag，产物和普通编译一模一样。
#
# 两种目标：
#   host     本机，SDL3 + SDL3_image + SDL3_ttf + SDL3_mixer（找得到源码才编），
#            产物能直接喂给 CDDA tiles；CDDA 的 SOUND=1 走的是 sdl3-mixer.pc
#   android  aarch64-linux-android，只编 SDL3 本体（image/ttf 要交叉
#            freetype/harfbuzz，代价不成比例），覆盖 Target/AArch64 后端
#
# 用法:
#   training/sdl3.sh --src ~/SDL --prefix /opt/sdl3
#   training/sdl3.sh --src ~/SDL --target android --ndk ~/android-ndk-r28b --prefix /opt/sdl3-arm64
#   training/sdl3.sh --src ~/SDL --libs sdl3,sdl3_image --dry-run
#
# 由 pgo.sh 调用时环境里已有: CLANG / CLANGXX / JOBS / LLVM_PROFILE_FILE
set -euo pipefail

PROG=$(basename "$0")
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${SDL3_OUT:-$ROOT/pgo-work/sdl3}
# 先不兜底：--out 可能后到，等参数解析完再算 $OUT/prefix
PREFIX=${SDL3_PREFIX:-}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
CLANG=${CLANG:-clang}
CLANGXX=${CLANGXX:-clang++}
OPT=${OPT_FLAGS:-"-O3 -DNDEBUG"}
SRC=${SDL3_SRC:-}
IMG_SRC=${SDL3_IMAGE_SRC:-}
TTF_SRC=${SDL3_TTF_SRC:-}
MIX_SRC=${SDL3_MIXER_SRC:-}
TARGET=${SDL3_TARGET:-host}
NDK=${ANDROID_NDK_HOME:-${ANDROID_NDK_ROOT:-}}
API=${ANDROID_API:-24}
LIBS=${SDL3_LIBS:-}
DRY=0

say()  { printf '[%s] %s\n' "$PROG" "$*"; }
warn() { printf '[%s] 警告: %s\n' "$PROG" "$*" >&2; }
die()  { printf '[%s] 错误: %s\n' "$PROG" "$*" >&2; exit 1; }

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

while [ $# -gt 0 ]; do
  case $1 in
    --src)    SRC=${2:?--src 需要目录}; shift ;;
    --src=*)  SRC=${1#*=} ;;
    --image)  IMG_SRC=${2:?--image 需要目录}; shift ;;
    --image=*) IMG_SRC=${1#*=} ;;
    --ttf)    TTF_SRC=${2:?--ttf 需要目录}; shift ;;
    --ttf=*)  TTF_SRC=${1#*=} ;;
    --mixer)  MIX_SRC=${2:?--mixer 需要目录}; shift ;;
    --mixer=*) MIX_SRC=${1#*=} ;;
    --prefix) PREFIX=${2:?--prefix 需要目录}; shift ;;
    --prefix=*) PREFIX=${1#*=} ;;
    --target) TARGET=${2:?--target 需要 host 或 android}; shift ;;
    --target=*) TARGET=${1#*=} ;;
    --ndk)    NDK=${2:?--ndk 需要目录}; shift ;;
    --ndk=*)  NDK=${1#*=} ;;
    --api)    API=${2:?--api 需要数字}; shift ;;
    --api=*)  API=${1#*=} ;;
    --libs)   LIBS=${2:?--libs 需要列表}; shift ;;
    --libs=*) LIBS=${1#*=} ;;
    --jobs)   JOBS=${2:?--jobs 需要数字}; shift ;;
    --jobs=*) JOBS=${1#*=} ;;
    --out)    OUT=${2:?--out 需要目录}; shift ;;
    --out=*)  OUT=${1#*=} ;;
    --dry-run) DRY=1 ;;
    -h|--help) usage ;;
    *) die "未知参数: $1" ;;
  esac
  shift
done

[ -n "$SRC" ] || die "请用 --src <SDL 源码目录> 指定源码"
SRC=$(cd "$SRC" && pwd) || die "源码目录不存在: $SRC"
[ -n "$PREFIX" ] || PREFIX=$OUT/prefix
[ -f "$SRC/CMakeLists.txt" ] && [ -f "$SRC/include/SDL3/SDL.h" ] \
  || die "$SRC 不像 SDL3 源码（缺 CMakeLists.txt 或 include/SDL3/SDL.h）"

case $TARGET in
  host|android) ;;
  *) die "--target 只能是 host 或 android（给的是 $TARGET）" ;;
esac

# 默认 library 列表：android 只编本体
if [ -z "$LIBS" ]; then
  if [ "$TARGET" = android ]; then LIBS=sdl3; else LIBS=sdl3,sdl3_image,sdl3_ttf,sdl3_mixer; fi
fi

# image / ttf 默认在同级目录找
[ -n "$IMG_SRC" ] || { [ -d "$(dirname "$SRC")/SDL_image" ] && IMG_SRC="$(dirname "$SRC")/SDL_image"; } || true
[ -n "$TTF_SRC" ] || { [ -d "$(dirname "$SRC")/SDL_ttf" ] && TTF_SRC="$(dirname "$SRC")/SDL_ttf"; } || true
[ -n "$MIX_SRC" ] || { [ -d "$(dirname "$SRC")/SDL_mixer" ] && MIX_SRC="$(dirname "$SRC")/SDL_mixer"; } || true

in_list() { case ",$LIBS," in *",$1,"*) return 0 ;; esac; return 1; }
want() { in_list "$1"; }

# --- 交叉参数 -------------------------------------------------------------
SYSROOT=
NDK_CC=
if [ "$TARGET" = android ]; then
  [ -n "$NDK" ] || die "android 目标需要 --ndk 或 ANDROID_NDK_HOME"
  for p in "$NDK/toolchains/llvm/prebuilt/linux-x86_64/sysroot" \
           "$NDK/toolchains/llvm/prebuilt/linux-aarch64/sysroot"; do
    [ -d "$p" ] && { SYSROOT=$p; break; }
  done
  [ -n "$SYSROOT" ] || die "$NDK 里找不到 NDK sysroot"
  # 官方 NDK 骨架里 host 工具是 x86_64，aarch64 上执行不了 —— 名字对不代表能跑。
  # 真跑一次 --version 才算数；跑不了就跳过，别让 CMake 报一堆看不懂的。
  for h in linux-aarch64 linux-x86_64; do
    c=$NDK/toolchains/llvm/prebuilt/$h/bin/clang
    [ -x "$c" ] || continue
    "$c" --version >/dev/null 2>&1 || continue
    NDK_CC=$c
    break
  done
  # dry-run 只打印命令，不需要真能执行
  if [ -z "$NDK_CC" ] && [ "$DRY" = 1 ]; then
    NDK_CC=$CLANG
  fi
  if [ -z "$NDK_CC" ]; then
    warn "NDK 里没有能在本机运行的 clang（$NDK/toolchains/llvm/prebuilt/*/bin/clang）"
    warn "官方骨架的 host 工具是 x86_64，aarch64 上执行不了；CMake 的 Android 平台模块"
    warn "又必须拿到能跑的宿主 clang，所以跳过 android SDL3（CDDA 的 android 档只读"
    warn "sysroot，不受影响；训练只要 scripts/fetch-ndk.sh --sysroot-only 就够了）"
    warn "要编 SDL3 的 android 版才需要 scripts/makedk.sh 打出的 aarch64 NDK"
    exit 0
  fi
fi

# --- 公共 cmake 参数 ------------------------------------------------------
common_args() {
  local b=$1 src=$2 cc=${NDK_CC:-$CLANG}
  printf '%s\0' -G Ninja -S "$src" -B "$b" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_FLAGS_RELEASE="$OPT" \
    -DCMAKE_INSTALL_PREFIX="$PREFIX" \
    -DCMAKE_C_COMPILER="$cc"
  # 这三个项目（SDL3 / image / ttf）都是纯 C；传 CMAKE_CXX_* 只会换来一句
  # "Manually-specified variables were not used" 的黄字，所以不传。
  # 它们就算 project() 里写了 CXX，也只在开 test 时才真编 C++。
  if [ "$TARGET" = android ]; then
    printf '%s\0' -DCMAKE_SYSTEM_NAME=Android -DCMAKE_SYSTEM_VERSION="$API" \
      -DCMAKE_ANDROID_ARCH_ABI=arm64-v8a -DCMAKE_ANDROID_NDK="$NDK" \
      -DCMAKE_C_COMPILER_TARGET="aarch64-linux-android$API" \
      -DCMAKE_SYSROOT="$SYSROOT"
  fi
}

build_one() {  # $1=名字 $2=源码目录 余下=额外 -D
  local name=$1 src=$2; shift 2
  local b="$OUT/$name"
  local -a a
  mapfile -d '' -t a < <(common_args "$b" "$src")
  say "编 $name：$src"
  if [ "$DRY" = 1 ]; then
    printf '  $ cmake'; printf ' %q' "${a[@]}" "$@"; printf '\n'
    printf '  $ cmake --build %q -j %s && cmake --install %q\n' "$b" "$JOBS" "$b"
    return 0
  fi
  cmake "${a[@]}" "$@" >"$OUT/$name-configure.log" 2>&1 || {
    # CMake 3.25 及以前只认 linux-x86_64 这个 host tag，aarch64 宿主上即使
    # NDK 是 aarch64 版也推不出来，报「不是指向已存在编译器的完整路径」。
    if [ "$TARGET" = android ] && \
       grep -q 'is not a full path to an existing compiler tool' "$OUT/$name-configure.log"; then
      warn "CMake 在 aarch64 宿主上推不出 NDK 的 host 目录（只认 linux-x86_64），跳过 android SDL3"
      exit 0
    fi
    tail -20 "$OUT/$name-configure.log" >&2
    die "$name 配置失败（日志 $OUT/$name-configure.log）"
  }
  cmake --build "$b" -j "$JOBS" >"$OUT/$name-build.log" 2>&1 || {
    tail -30 "$OUT/$name-build.log" >&2
    die "$name 编译失败（日志 $OUT/$name-build.log）"
  }
  cmake --install "$b" >>"$OUT/$name-build.log" 2>&1 || {
    tail -20 "$OUT/$name-build.log" >&2
    die "$name 安装失败（日志 $OUT/$name-build.log）"
  }
  say "  ok: $PREFIX"
}

mkdir -p "$OUT" "$PREFIX"

# --- SDL3 本体 ------------------------------------------------------------
sdl3_args=()
if [ "$TARGET" = host ]; then
  # 训练只编不跑，dummy 视频/音频后端足够；这样不需要任何 X11/Wayland/ALSA 头文件。
  # SDL_UNIX_CONSOLE_BUILD 是 SDL 3.4 起强制要求 X11/Wayland 时的放行开关。
  sdl3_args=(
    -DSDL_UNIX_CONSOLE_BUILD=ON
    -DSDL_TESTS=OFF -DSDL_INSTALL_TESTS=OFF -DSDL_EXAMPLES=OFF
    -DSDL_X11=OFF -DSDL_WAYLAND=OFF -DSDL_KMSDRM=OFF
    -DSDL_ALSA=OFF -DSDL_PULSEAUDIO=OFF -DSDL_PIPEWIRE=OFF
    -DSDL_JACK=OFF -DSDL_OSS=OFF -DSDL_DBUS=OFF -DSDL_IBUS=OFF
    -DSDL_HIDAPI_LIBUSB=OFF
    -DSDL_OPENGL=OFF -DSDL_OPENGLES=OFF -DSDL_VULKAN=OFF
  )
else
  sdl3_args=(-DSDL_TESTS=OFF -DSDL_INSTALL_TESTS=OFF -DSDL_EXAMPLES=OFF)
fi
build_one sdl3 "$SRC" "${sdl3_args[@]}"

# --- SDL3_image -----------------------------------------------------------
if want sdl3_image; then
  if [ -n "$IMG_SRC" ] && [ -f "$IMG_SRC/CMakeLists.txt" ]; then
    [ "$TARGET" = android ] && { warn "android 目标跳过 SDL3_image（要交叉 libpng/libjpeg）"; }
    if [ "$TARGET" = host ]; then
      build_one sdl3_image "$IMG_SRC" \
        -DBUILD_SHARED_LIBS=OFF -DSDLIMAGE_INSTALL=ON \
        -DSDLIMAGE_SAMPLES=OFF -DSDLIMAGE_TESTS=OFF \
        -DCMAKE_PREFIX_PATH="$PREFIX" \
        -DCMAKE_C_FLAGS="$OPT -I$PREFIX/include" \
        -DCMAKE_EXE_LINKER_FLAGS="-L$PREFIX/lib -Wl,-rpath,$PREFIX/lib"
    fi
  elif [ "$DRY" = 0 ]; then
    warn "没找到 SDL3_image 源码（--image），跳过；tiles 档会因缺 sdl3-image.pc 编不过"
  fi
fi

# --- SDL3_ttf -------------------------------------------------------------
if want sdl3_ttf; then
  if [ -n "$TTF_SRC" ] && [ -f "$TTF_SRC/CMakeLists.txt" ]; then
    [ "$TARGET" = android ] && { warn "android 目标跳过 SDL3_ttf（要交叉 freetype/harfbuzz）"; }
    if [ "$TARGET" = host ]; then
      ttf_args=(-DBUILD_SHARED_LIBS=OFF -DSDLTTF_INSTALL=ON -DSDLTTF_SAMPLES=OFF
                -DCMAKE_PREFIX_PATH="$PREFIX"
                -DCMAKE_C_FLAGS="$OPT -I$PREFIX/include"
                -DCMAKE_EXE_LINKER_FLAGS="-L$PREFIX/lib -Wl,-rpath,$PREFIX/lib")
      # harfbuzz / plutosvg 一律关：静态编进 libSDL3_ttf.a 的 hb_* 符号，链接方
      # （CDDA 的 Makefile）不会补 -lharfbuzz，于是链接期一堆 undefined reference。
      # 这两个库只影响文字整形质量与彩色 emoji，对「编 TU 采 profile」零价值，
      # 留着只会让下游多踩一个坑。
      ttf_args+=(-DSDLTTF_HARFBUZZ=OFF -DSDLTTF_PLUTOSVG=OFF)
      build_one sdl3_ttf "$TTF_SRC" "${ttf_args[@]}"
    fi
  elif [ "$DRY" = 0 ]; then
    warn "没找到 SDL3_ttf 源码（--ttf），跳过；tiles 档会因缺 SDL3_ttf 编不过"
  fi
fi

# --- SDL3_mixer -----------------------------------------------------------
# CDDA 的 tiles 档是 TILES=1 SOUND=1，SOUND 那半走 sdl3-mixer.pc。
if want sdl3_mixer; then
  if [ -n "$MIX_SRC" ] && [ -f "$MIX_SRC/CMakeLists.txt" ]; then
    [ "$TARGET" = android ] && { warn "android 目标跳过 SDL3_mixer"; }
    if [ "$TARGET" = host ]; then
      # 自带的 stb_vorbis / dr_flac / dr_mp3 / timidity 够 CDDA 用了，
      # 不用额外拉 mpg123 / fluidsynth / wavpack。
      build_one sdl3_mixer "$MIX_SRC" \
        -DBUILD_SHARED_LIBS=OFF -DSDLMIXER_INSTALL=ON \
        -DSDLMIXER_TESTS=OFF -DSDLMIXER_EXAMPLES=OFF \
        -DCMAKE_PREFIX_PATH="$PREFIX" \
        -DCMAKE_C_FLAGS="$OPT -I$PREFIX/include" \
        -DCMAKE_EXE_LINKER_FLAGS="-L$PREFIX/lib -Wl,-rpath,$PREFIX/lib"
    fi
  elif [ "$DRY" = 0 ]; then
    warn "没找到 SDL3_mixer 源码（--mixer），跳过；tiles 档会因缺 sdl3-mixer.pc 编不过"
  fi
fi

say "装好了：$PREFIX"
if [ "$DRY" = 0 ] && [ -d "$PREFIX/lib/pkgconfig" ]; then
  say "给 CDDA 用：PKG_CONFIG_PATH=$PREFIX/lib/pkgconfig make TILES=1 SOUND=1"
fi
