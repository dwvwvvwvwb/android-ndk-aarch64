#!/usr/bin/env bash
# 检查（可选：安装）构建所需的宿主依赖。适用于 Debian 系（Debian 12/13、Ubuntu 22.04/24.04）与 WSL2。
#
#   scripts/deps-debian.sh              # 只检查，缺什么打印什么，退出码 1
#   scripts/deps-debian.sh --install    # 用 apt 装（需要 sudo）
#   scripts/deps-debian.sh --fetch-musl # 下载 musl.cc 的 aarch64 交叉工具链
#   scripts/deps-debian.sh --cdda       # 额外检查/安装 CDDA 训练语料的依赖
#
# 为什么不做成"跑构建时自动装"：构建脚本可能被 root、可能在没有网络的机器上、
# 也可能在别人机器上跑。悄悄 apt-get 是不礼貌的，所以默认只检查。
set -euo pipefail

MODE=check
FETCH_MUSL=0
CDDA=0
MUSL_DIR=${MUSL_DIR:-$HOME/toolchains/aarch64-linux-musl-cross}
MUSL_URL=${MUSL_URL:-https://musl.cc/aarch64-linux-musl-cross.tgz}
CMAKE_MIN=3.20

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case $1 in
    --check) MODE=check ;;
    --install) MODE=install ;;
    --fetch-musl) FETCH_MUSL=1 ;;
    --cdda) CDDA=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "未知参数: $1（--help 看用法）" >&2; exit 2 ;;
  esac
  shift
done

ok() { printf '  [ok]   %s\n' "$*"; }
no() { printf '  [缺]   %s\n' "$*"; MISSING=$((MISSING + 1)); }
warn() { printf '  [注意] %s\n' "$*"; }

MISSING=0

# ---------------------------------------------------------------- 环境判定
case $(uname -s) in
  Linux) ;;
  *)
    cat >&2 <<'EOF'
这不是 Linux。本仓库的产物是 aarch64 的 Linux ELF，构建脚本依赖 POSIX 语义
（符号链接、文件权限位、tar 保留属主/权限、ELF 机器类型判定）。

MSYS2 / Cygwin 下这些语义不成立：
  - ln -s 默认退化成复制（需要 MSYS=winsymlinks:nativestrict 且常需管理员）
  - chmod +x 在 noacl 挂载上是空操作，tar 解出来的可执行位可能丢失
  - 打出来的包里符号链接会变成实体文件，NDK 的 clang/clang-19 布局直接错
  - 交叉编译链最终落盘的是 PE/COFF，不是 Linux ELF

请用 WSL2（Debian / Ubuntu）或一台 Linux 机器，详见 README「构建依赖」。
EOF
    exit 1
    ;;
esac

# ---------------------------------------------------------------- 发行版识别
# Debian 与 Ubuntu 都走 apt，包名一致；只有 apt.llvm.org 的仓库路径用的是
# 发行版代号（jammy / bookworm ...），所以这里要认出代号。
distro_codename() {
  if command -v lsb_release >/dev/null 2>&1; then
    lsb_release -cs 2>/dev/null && return 0
  fi
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    printf '%s\n' "${VERSION_CODENAME:-}"
    return 0
  fi
  printf '\n'
}
CODENAME=$(distro_codename)
DISTRO_ID=""
[ -r /etc/os-release ] && { DISTRO_ID=$(. /etc/os-release; printf '%s' "${ID:-}"); }

# apt.llvm.org 目前支持这些代号。新的发行版出来后往这里加。
case $CODENAME in
  jammy | noble | focal | bookworm | bullseye | trixie | buster) APT_LLVM_OK=1 ;;
  *) APT_LLVM_OK=0 ;;
esac

if [ -n "$CODENAME" ]; then
  echo "== 系统：${DISTRO_ID:-unknown} / $CODENAME"
else
  warn "认不出发行版代号，--install 时不会自动添加 apt.llvm.org"
fi

# 版本比较：$1 < $2 时返回真
ver_lt() {
  [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" = "$1" ]
}

echo "== 基础工具"
BASECMDS=(git curl wget tar xz ninja python3 gcc g++ make file)
for c in "${BASECMDS[@]}"; do
  if command -v "$c" >/dev/null 2>&1; then ok "$c"; else no "$c"; fi
done

# cmake 单独检查版本：Debian 11 自带 3.18，低于 LLVM 19 要求的 3.20
if command -v cmake >/dev/null 2>&1; then
  cmake_ver=$(cmake --version 2>/dev/null | awk 'NR==1{print $3}')
  if ver_lt "${cmake_ver:-0}" "$CMAKE_MIN"; then
    no "cmake $cmake_ver < $CMAKE_MIN（Debian 11 需要 backports 或 cmake.org 的二进制）"
  else
    ok "cmake $cmake_ver"
  fi
else
  no "cmake（需要 >= $CMAKE_MIN）"
fi

echo "== 宿主 LLVM 19（tablegen 版本必须与源码对齐，否则 .inc 不兼容）"
TBLGEN=""
CTBLGEN=""
for cand in llvm-tblgen-19 llvm-tblgen; do
  if command -v "$cand" >/dev/null 2>&1; then TBLGEN=$(command -v "$cand"); break; fi
done
for cand in clang-tblgen-19 clang-tblgen; do
  if command -v "$cand" >/dev/null 2>&1; then CTBLGEN=$(command -v "$cand"); break; fi
done

if [ -n "$TBLGEN" ]; then
  v=$("$TBLGEN" --version 2>/dev/null | head -1 || true)
  case $v in
    *"version 19."*) ok "llvm-tblgen 19.x（$TBLGEN）" ;;
    *) warn "llvm-tblgen 不是 19.x：$v（会生成不兼容的 .inc，建议装 llvm-19）"; MISSING=$((MISSING + 1)) ;;
  esac
else
  no "llvm-tblgen-19（apt: llvm-19）"
fi

if [ -n "$CTBLGEN" ]; then ok "clang-tblgen（$CTBLGEN）"; else no "clang-tblgen-19（apt: clang-tools-19）"; fi

if command -v clang >/dev/null 2>&1; then
  ok "clang（$(clang --version | head -1)）"
  command -v clang++ >/dev/null 2>&1 && ok "clang++" || no "clang++"
  # -fprofile-generate 链接时要 libclang_rt.profile.a。Debian/Ubuntu 把它拆在
  # libclang-rt-<ver>-dev 里，只装 clang-19 是不带的 —— 缺了会让所有
  # try_compile 探测静默失败（连 sys/resource.h 都"找不到"），配置出个残废
  # 的 LLVM，最后卡在第一个链接。
  rtdir=$(clang -print-runtime-dir 2>/dev/null || true)
  if [ -n "$rtdir" ] && ls "$rtdir"/libclang_rt.profile*.a >/dev/null 2>&1; then
    ok "profile runtime（$rtdir）"
  else
    no "libclang_rt.profile.a（PGO 插桩必需，apt: libclang-rt-19-dev）"
  fi
else
  no "clang（PGO 训练与最终交叉都要用，apt: clang-19）"
fi

if command -v ld.lld >/dev/null 2>&1; then ok "ld.lld"; else no "ld.lld（apt: lld-19）"; fi

echo "== aarch64-linux-musl 交叉工具链"
MUSL_PREFIX=""
for p in "$MUSL_DIR/bin/aarch64-linux-musl-" /opt/aarch64-linux-musl-cross/bin/aarch64-linux-musl-; do
  if [ -x "${p}gcc" ]; then MUSL_PREFIX=$p; break; fi
done
if [ -n "$MUSL_PREFIX" ]; then
  ok "交叉 GCC（$MUSL_PREFIX）"
else
  no "aarch64-linux-musl-gcc（用 --fetch-musl 下载，或自己放一份）"
fi

if [ "$CDDA" = 1 ]; then
  echo "== CDDA 训练语料依赖"
  if pkg-config --exists ncursesw 2>/dev/null; then
    ok "ncursesw（curses 版必需）"
  else
    no "ncursesw 开发包（apt: libncurses-dev）"
  fi
  if pkg-config --exists sdl3 2>/dev/null; then
    sdlv=$(pkg-config --modversion sdl3)
    if pkg-config --atleast-version=3.4.0 sdl3 2>/dev/null; then
      ok "SDL3 $sdlv（tiles 版）"
    else
      warn "SDL3 $sdlv 低于 3.4.0，tiles 档要靠 ~/SDL 源码现编（没有就跳过）"
    fi
  else
    warn "系统没有 SDL3 3.4+：放一份 SDL 源码到 ~/SDL（同级带 SDL_image/SDL_ttf），"
    warn "  training/sdl3.sh 会自己编；不编也只是 tiles 档跳过，curses 档照常"
  fi
  command -v git >/dev/null 2>&1 && ok "git（建 worktree 用）" || no "git"
fi

echo "== 资源"
mem_gb=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
if [ "${mem_gb:-0}" -lt 8 ]; then
  warn "内存 ${mem_gb}GB，LLVM 静态链接 lld 时容易 OOM，建议 16GB + 8GB swap"
else
  ok "内存 ${mem_gb}GB"
fi
jobs=$(nproc)
ok "CPU ${jobs} 核"
# 构建目录默认落在仓库下的 pgo-work/，所以量仓库所在分区，而不是 /tmp
repo_root=$(cd "$(dirname "$0")/.." && pwd)
avail_gb=$(df -Pk "$repo_root" | awk 'NR==2{printf "%d", $4/1024/1024}')
if [ "${avail_gb:-0}" -lt 40 ]; then
  warn "可用磁盘 ${avail_gb}GB（$repo_root 所在分区）。"
  warn "  只编 LLVM：两轮 PGO 峰值 25~40GB；"
  warn "  加编 CDDA 三档：再加 30~50GB（每档源码树 + obj 各 2~4GB，profraw 几个 GB）。"
  warn "  空间不够先 scripts/pgo.sh prune，或把 WORK 指到大分区。"
else
  ok "可用磁盘 ${avail_gb}GB（$repo_root 所在分区）"
fi

# ---------------------------------------------------------------- 安装
if [ "$MODE" = install ]; then
  echo
  echo "== 安装系统包（需要 sudo）"
  SUDO=""
  [ "$(id -u)" -ne 0 ] && SUDO=sudo
  $SUDO apt-get update -qq
  $SUDO apt-get install -y --no-install-recommends \
    build-essential cmake ninja-build python3 git curl wget ca-certificates \
    xz-utils file binutils lsb-release gnupg

  if ! command -v clang-19 >/dev/null 2>&1; then
    if [ "$APT_LLVM_OK" = 1 ]; then
      echo "  添加 apt.llvm.org（$CODENAME / llvm-19）"
      curl -fsSL https://apt.llvm.org/llvm-snapshot.gpg.key |
        $SUDO tee /etc/apt/trusted.gpg.d/apt.llvm.org.asc >/dev/null
      echo "deb http://apt.llvm.org/$CODENAME/ llvm-toolchain-$CODENAME-19 main" |
        $SUDO tee /etc/apt/sources.list.d/llvm19.list >/dev/null
      $SUDO apt-get update -qq
    else
      echo "  未识别的发行版代号 '$CODENAME'，跳过 apt.llvm.org。" >&2
      echo "  请手动安装 clang-19/lld-19/llvm-19/clang-tools-19，或从 apt.llvm.org 加源。" >&2
    fi
  fi
  # libclang-rt-19-dev 是 -fprofile-generate 的 runtime，缺了 PGO 第一个链接就崩
  $SUDO apt-get install -y --no-install-recommends \
    clang-19 lld-19 llvm-19 clang-tools-19 libclang-rt-19-dev ||
    echo "  clang-19 系列安装失败（Debian 11 或更早请先用 backports，见 README）" >&2

  if [ "$CDDA" = 1 ]; then
    $SUDO apt-get install -y --no-install-recommends libncurses-dev gettext || true
    # 仓库里的 SDL3 够 3.4.0 就直接用；不够时 training/sdl3.sh 自己编，
    # 这组是编 SDL3_image / SDL3_ttf 要的头文件。
    $SUDO apt-get install -y --no-install-recommends \
      libpng-dev libjpeg-dev libfreetype-dev libharfbuzz-dev >/dev/null 2>&1 || true
    # SDL3 只有部分发行版够 3.4.0；装不上就算了，tiles 档训练时会自动跳过
    $SUDO apt-get install -y --no-install-recommends libsdl3-dev libsdl3-ttf-dev \
      libsdl3-image-dev libsdl3-mixer-dev glslang-tools >/dev/null 2>&1 || {
      warn "仓库的 SDL3 不够 3.4.0（tiles 档要靠 training/sdl3.sh 现编，需要 SDL 源码）"
    }
  fi

  # Debian/Ubuntu 都只提供版本化的名字，给 PGO 脚本用的裸名补上软链
  for pair in clang-19:clang clang++-19:clang++ ld.lld-19:ld.lld; do
    src=${pair%%:*}; dst=${pair##*:}
    if command -v "$src" >/dev/null 2>&1 && ! command -v "$dst" >/dev/null 2>&1; then
      $SUDO ln -sfn "$(command -v "$src")" "/usr/local/bin/$dst"
    fi
  done
  echo "  完成"
fi

if [ "$FETCH_MUSL" = 1 ]; then
  echo
  # musl.cc 的包全是 x86_64 宿主，拿到 aarch64 上解出来是一堆跑不了的 x86_64 ELF。
  # 而且 aarch64 机器本来就不需要它：目标是 aarch64-musl，musl 在那种机器上是
  # native 的（musl-dev 就够），犯不上用交叉工具链。
  if [ "$(uname -m)" != x86_64 ]; then
    cat >&2 <<EOF
== 跳过 --fetch-musl
  当前是 $(uname -m)，musl.cc 的 aarch64-linux-musl-cross 是 x86_64 宿主工具链，
  解出来跑不了。aarch64 机器上要打 NDK 包，用 native musl 就够了：
    apt install -y musl-dev musl-tools
    SYSROOT=/usr scripts/pgo.sh build
  （musl-dev 提供 /usr/lib/aarch64-linux-musl/libc.a；clang 用 compiler-rt，
    不需要 --gcc-toolchain。只是跑 round 训练的话，这两样都不需要。）
EOF
    exit 1
  fi
  echo "== 下载 aarch64-linux-musl-cross 到 $MUSL_DIR"
  echo "   （musl.cc 约 103MB，国内直连可能只有几十 KB/s；慢的话先手动下载再解压到同一位置）"
  if [ -x "$MUSL_DIR/bin/aarch64-linux-musl-gcc" ]; then
    echo "  已存在，跳过"
  else
    mkdir -p "$(dirname "$MUSL_DIR")"
    # 固定缓存路径，配合 -C - 才能真正续传（换临时目录等于每次从 0 开始）
    cache=${XDG_CACHE_HOME:-$HOME/.cache}/android-ndk-aarch64
    mkdir -p "$cache"
    curl -fL --retry 3 --retry-delay 5 --connect-timeout 20 -C - \
      -o "$cache/musl.tgz" "$MUSL_URL" ||
      { echo "  下载失败。可换 MUSL_URL=<镜像地址> 重试；已下载部分留在 $cache/musl.tgz" >&2; exit 1; }
    tar -xzf "$cache/musl.tgz" -C "$(dirname "$MUSL_DIR")"
    echo "  解压完成：$MUSL_DIR"
    echo "  校验：$("$MUSL_DIR/bin/aarch64-linux-musl-gcc" --version | head -1)"
  fi
fi

# ---------------------------------------------------------------- 结论
echo
if [ "$MISSING" -gt 0 ]; then
  cat <<EOF
== 还缺 $MISSING 项

一条命令补齐（Debian / Ubuntu / WSL2）：
  scripts/deps-debian.sh --install --fetch-musl
EOF
  exit 1
fi

# musl.cc 的目录布局随版本变过（有的版本有 sysroot/ 子目录，有的直接是 include/ + lib/），
# 所以不猜，直接找含 include/ 与 lib/ 的那一层。
MUSL_ROOT=$(dirname "$(dirname "$MUSL_PREFIX")")
SYSROOT_GUESS=""
for cand in "$MUSL_ROOT/sysroot" "$MUSL_ROOT/aarch64-linux-musl/sysroot" \
  "$MUSL_ROOT/aarch64-linux-musl" "$MUSL_ROOT"; do
  if [ -d "$cand/include" ] && [ -d "$cand/lib" ]; then SYSROOT_GUESS=$cand; break; fi
done
[ -n "$SYSROOT_GUESS" ] || SYSROOT_GUESS="$MUSL_ROOT/aarch64-linux-musl"

cat <<EOF
== 依赖齐全

路线 A（交叉 GCC）：
  export CROSS_PREFIX=$MUSL_PREFIX
  scripts/build-llvm-cross.sh /path/to/llvm-project

PGO（clang 交叉，带 profile）：
  scripts/pgo.sh config                    # 确认它认出的路径都对
  scripts/pgo.sh all --dry-run
  scripts/pgo.sh all

  （SYSROOT / GCC_TOOLCHAIN 会自动取 $MUSL_ROOT，
   LLVM_SRC 在仓库同级和 ~ 下找，CDDA 和 NDK 探测到才加，
   都不用 export。缺 LLVM 源码时用 LLVM_SRC=<目录> 指一下。）

PGO 加真实项目语料（CDDA）：
  CDDA_SRC=$HOME/Cataclysm-DDA 是默认值，放那儿就不用管
  NDK 骨架：scripts/fetch-ndk.sh  （默认下到 <仓库>/ndk-r28b，也会被自动发现）
EOF
