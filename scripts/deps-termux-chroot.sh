#!/usr/bin/env bash
# aarch64 原生构建环境：装依赖 / 建容器 / 进容器。
#
#   scripts/deps-termux-chroot.sh --check     # 只检查（默认）
#   scripts/deps-termux-chroot.sh --install   # 在 Debian 里装依赖 / 在 Termux 里建容器
#   scripts/deps-termux-chroot.sh --enter     # 进容器（Termux 侧才有意义）
#   scripts/deps-termux-chroot.sh --bolt      # 顺带查 llvm-bolt 与 perf_event 权限
#
# 两种运行位置，脚本自己认：
#
#   A. 已经在 Debian 里（/etc/debian_version 存在、没有 $PREFIX）
#      chroot-distro login / proot-distro login / 普通 Debian 都算。
#      只做「装依赖」：clang-19、lld、tablegen、profile runtime、musl 工具链。
#
#   B. 在 Termux 里（有 $PREFIX）
#      只做「建容器 + 送你进去」，不碰 apt。
#      优先 chroot-distro（内核 chroot，原生速度）；没有就 proot-distro 下 rootfs，
#      再用 chroot 进（不用 proot login，那会慢几倍）。
#
#   注意 chroot-distro 有好几个同名项目，命令语义略有差别，这里都认：
#     - Magisk-Modules-Alt-Repo/chroot-distro：真·Magisk 模块，刷 zip 装，
#       落到 /system/bin/chroot-distro，另需 osm0sis 的 BusyBox-NDK 模块
#     - sabamdarif/chroot-distro（新版）：pip 包，Termux 里
#       `pkg install python && pip install chroot-distro --break-system-packages`
#       没有后端时脚本会自己装这一份（--install 模式），见 ensure_backend
#     - 各种 fork（含 -suse 分支），只要命令在 PATH 里就能用
#   `list` 的输出格式三家都不一样，所以安装与否不靠输出文本判断，见 cd_installed。
#
# 为什么不直接用 Termux 的 clang：它是 aarch64-linux-android（bionic），而 NDK 的
# 宿主工具是 aarch64-linux-musl。三元组不同，前端 IR 就不同，PGO 的 CFG 哈希对
# 不上，编出来的东西也不保证能在 proot/普通 Linux 上跑。
#
# 环境变量：
#   CD_NAME=debian      容器名（list / login 用）
#   CD_IMAGE=$CD_NAME   install 用的镜像名；pip 版认 docker 语法，可写 debian:12
#   ROOTFS=<目录>       proot-distro 的 rootfs 路径
#   DEBIAN_MIRROR=<url> 容器内换 Debian 源，如 https://mirrors.cernet.edu.cn
#   LLVM_APT=<url>      clang-19 的 apt 源根（默认 https://apt.llvm.org）
#   LLVM_APT_KEY=<url>  该源的签名 key（默认官方，镜像站通常不镜像 key）
#   MUSL_DIR=<目录>     musl 工具链位置，默认 ~/toolchains/aarch64-linux-musl-cross
#   PIP_INDEX=<url>     自动装 chroot-distro 时用的 pip 源（国内换 cernet）
#   NO_AUTO_BACKEND=1   没有容器后端时不自动 pip 装，只报错
set -euo pipefail

PROG=$(basename "$0")
HERE=$(cd "$(dirname "$0")/.." && pwd)
MODE=check
WITH_BOLT=0
CD_NAME=${CD_NAME:-debian}
CD_IMAGE=${CD_IMAGE:-$CD_NAME}
# 国内网络：DEBIAN_MIRROR 换 Debian 源，LLVM_APT 换 clang-19 的源（key 仍从官方拿）
DEBIAN_MIRROR=${DEBIAN_MIRROR:-}
LLVM_APT=${LLVM_APT:-https://apt.llvm.org}
LLVM_APT_KEY=${LLVM_APT_KEY:-https://apt.llvm.org/llvm-snapshot.gpg.key}
ROOTFS=${ROOTFS:-${PREFIX:-}/var/lib/proot-distro/installed-rootfs/debian}
# 只为了让冒烟测试能模拟「既不是 Termux 也不是 Debian」
DEB_FILE=${DEB_FILE:-/etc/debian_version}
# 同理，模拟 root / 非 root（沙箱里跑测试本身就是 root，没法真的切换）
MYUID=${FAKE_UID:-$(id -u)}
ORIG_ARGS=("$@")

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "[$PROG] 错误: $*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }
ok() { printf '  [ok]   %s\n' "$*"; }
no() { printf '  [缺]   %s\n' "$*"; MISSING=$((MISSING + 1)); }
warn() { printf '  [注意] %s\n' "$*"; }
MISSING=0

while [ $# -gt 0 ]; do
  case $1 in
    --check) MODE=check ;;
    --install) MODE=install ;;
    --enter) MODE=enter ;;
    --bolt) WITH_BOLT=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die "未知参数: $1（--help 看用法）" ;;
  esac
  shift
done

# ---------------------------------------------------------------- 共用函数
# 找 profile runtime。不用 `clang -print-runtime-dir` 单打独斗：clang 按 argv[0]
# 推资源目录，/usr/local/bin/clang 这种软链在部分版本上会推出
# /usr/local/lib/clang/19（不存在）。-print-file-name 是直接问「链接
# -fprofile-generate 时你给我哪个文件」，拿到绝对路径就是真有。
profile_rt() {  # $1=clang 可执行文件；成功时输出文件路径
  local f d
  f=$("$1" -print-file-name=libclang_rt.profile.a 2>/dev/null || true)
  case $f in
    /*) [ -f "$f" ] && { printf '%s\n' "$f"; return 0; } ;;
  esac
  d=$("$1" -print-runtime-dir 2>/dev/null || true)
  [ -n "$d" ] || return 1
  # 有些发行版文件名带架构后缀：libclang_rt.profile-aarch64.a
  set -- "$d"/libclang_rt.profile*.a
  [ -f "$1" ] && printf '%s\n' "$1"
}

# 缺了别只说「缺」，把 clang 看到的路径摆出来 —— 十有八九是包和编译器的
# 资源目录对不上（比如 clang 来自 apt.llvm.org、runtime 来自发行版源）。
diag_profile_rt() {  # $1=clang
  local d f
  d=$("$1" -print-runtime-dir 2>/dev/null || true)
  f=$("$1" -print-file-name=libclang_rt.profile.a 2>/dev/null || true)
  echo "         clang=$1"
  echo "         -print-runtime-dir=${d:-?}"
  echo "         -print-file-name=${f:-?}"
  if [ -n "$d" ] && [ -d "$d" ]; then
    echo "         $d 里有：$(ls "$d" 2>/dev/null | grep -c 'libclang_rt' || true) 个 libclang_rt*"
  fi
  echo "         dpkg -L libclang-rt-19-dev | grep 'profile.*\\.a' 看文件到底在哪"
}

install_deps() {
  export DEBIAN_FRONTEND=noninteractive
  export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
  local miss=0
  _no() { printf '  [缺]   %s\n' "$*"; miss=$((miss + 1)); }

  echo "== apt"
  # 国内网络：DEBIAN_MIRROR=https://mirrors.cernet.edu.cn 会在 update 前把
  # deb.debian.org / security.debian.org 换掉（deb822 的 debian.sources 也认）。
  if [ -n "${DEBIAN_MIRROR:-}" ]; then
    local f
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
      [ -f "$f" ] || continue
      sed -i -e "s#http://deb.debian.org/debian-security#${DEBIAN_MIRROR%/}/debian-security#g" \
             -e "s#http://deb.debian.org/debian#${DEBIAN_MIRROR%/}/debian#g" "$f"
    done
    echo "  Debian 源已换成 $DEBIAN_MIRROR"
  fi
  apt-get update -qq || die "apt-get update 失败（网络？镜像源？国内可设 DEBIAN_MIRROR）"

  # Debian 12 bookworm 仓库里没有 clang-19（13/trixie 才自带），没有就加 apt.llvm.org
  if ! apt-cache show clang-19 >/dev/null 2>&1; then
    . /etc/os-release
    cn=${VERSION_CODENAME:-bookworm}
    echo "  仓库里没有 clang-19，添加 LLVM 源（$LLVM_APT/$cn）"
    apt-get install -y -qq wget gnupg ca-certificates >/dev/null
    wget -qO- "$LLVM_APT_KEY" |
      gpg --dearmor -o /usr/share/keyrings/llvm.gpg
    echo "deb [signed-by=/usr/share/keyrings/llvm.gpg] $LLVM_APT/$cn/ llvm-toolchain-$cn-19 main" \
      > /etc/apt/sources.list.d/llvm19.list
    apt-get update -qq || true
  fi

  echo "== 安装（约 1.6–2.2 GB）"
  apt-get install -y -qq \
    clang-19 lld-19 llvm-19 clang-tools-19 libclang-rt-19-dev \
    cmake ninja-build git python3 build-essential pkg-config \
    zlib1g-dev libzstd-dev libxml2-dev libedit-dev libncurses-dev \
    libpng-dev libjpeg-dev libfreetype-dev libharfbuzz-dev glslang-tools \
    curl xz-utils file ccache || die "apt-get install 失败，看上面的输出"

  echo "== 校验"
  local t rt md mem
  for t in llvm-tblgen-19 clang-tblgen-19 ld.lld-19 cmake ninja git glslangValidator; do
    if command -v "$t" >/dev/null 2>&1; then ok "$t"; else _no "$t"; fi
  done
  # 统一成不带版本号的名字，pgo.sh / deps-debian.sh 都按 clang、llvm-tblgen 找。
  # 这里**不能**用 `command -v` 判断「有没有」：在 Termux 宿主的 chroot 里，
  # chroot-distro 默认把 $PREFIX/bin 追加进 PATH（/etc/profile.d/chroot-profile.sh
  # 在 /etc/profile 重置 PATH 之后又加回来），而 /data 与容器同一个文件系统、直接
  # 能读。于是 Termux 自己那份 clang / ld.lld 会被找到，判定「已经有了」而跳过，
  # 最后跑的是宿主 Termux 的编译器 —— 架构对，库和 sysroot 全不对。无条件覆盖。
  mkdir -p /usr/local/bin
  for pair in "clang:/usr/bin/clang-19" "clang++:/usr/bin/clang++-19" \
              "llvm-tblgen:/usr/bin/llvm-tblgen-19" "clang-tblgen:/usr/bin/clang-tblgen-19" \
              "ld.lld:/usr/bin/ld.lld-19"; do
    local n=${pair%%:*} p=${pair#*:}
    [ -e "$p" ] || continue
    ln -sf "$p" "/usr/local/bin/$n"
    ok "/usr/local/bin/$n → $p"
  done

  local cbin
  cbin=$(type -P clang 2>/dev/null || true)
  [ -n "$cbin" ] || cbin=/usr/local/bin/clang
  "$cbin" --version | head -1
  if rt=$(profile_rt "$cbin"); then
    ok "profile runtime（$rt）"
  else
    _no "libclang_rt.profile.a（PGO 插桩必需，apt: libclang-rt-19-dev）"
    diag_profile_rt "$cbin"
  fi

  echo "== musl 交叉工具链"
  md=${MUSL_DIR:-$HOME/toolchains/aarch64-linux-musl-cross}
  if [ -x "$md/bin/aarch64-linux-musl-gcc" ]; then
    ok "已有（$md）"
  elif [ -d "$HERE/scripts" ]; then
    MUSL_DIR=$md bash "$HERE/scripts/deps-debian.sh" --fetch-musl || _no "musl 工具链下载失败"
  else
    _no "手动跑 scripts/deps-debian.sh --fetch-musl"
  fi

  echo "== 资源"
  mem=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
  echo "  内存 ${mem}GB，CPU $(nproc) 核"
  if [ "${mem:-0}" -lt 8 ]; then
    warn "内存不足 8GB：JOBS 压到 2–3，LLVM 链接最容易 OOM"
  else
    warn "手机散热优先，JOBS 建议 4（别按 $(nproc) 开）"
  fi
  # bash 的 hash 表会记住旧路径：同一个 shell 里先前解析过 clang（比如建链接
  # 之前敲过一次），command -v 还会返回 Termux 那份，看着像没修好。
  echo "  提示：在同一个 shell 里敲过 clang 的话，先 hash -r 再看 command -v"
  return "$miss"
}

check_deps() {
  local t rt md p ccbin
  for t in clang-19 llvm-tblgen-19 clang-tblgen-19 ld.lld-19 cmake ninja git glslangValidator; do
    if command -v "$t" >/dev/null 2>&1; then ok "$t"; else no "$t"; fi
  done
  # 不带版本号的名字才是 pgo.sh 用的。在 Termux 宿主的 chroot 里这些名字可能
  # 解析到 $PREFIX/bin（chroot-distro 会把那个目录追加进容器 PATH），架构对但
  # 库和 sysroot 全不对，得单独查一遍。
  for t in clang clang++ ld.lld; do
    p=$(type -P "$t" 2>/dev/null || true)
    case $p in
      "") no "$t（没建链接，跑 --install）" ;;
      /data/data/com.termux/*) no "$t → $p（Termux 自己的，跑 --install 建 /usr/local/bin 链接）" ;;
      *) ok "$t → $p" ;;
    esac
  done
  ccbin=$(type -P clang 2>/dev/null || true)
  case $ccbin in /data/data/com.termux/* | "") ccbin=/usr/local/bin/clang ;; esac
  if rt=$(profile_rt "$ccbin"); then
    ok "profile runtime（$rt）"
  else
    no "libclang_rt.profile.a（PGO 插桩必需）"
    diag_profile_rt "$ccbin"
  fi
  md=${MUSL_DIR:-$HOME/toolchains/aarch64-linux-musl-cross}
  if [ -x "$md/bin/aarch64-linux-musl-gcc" ]; then
    ok "musl 工具链（$md）"
  else
    no "musl 工具链（scripts/deps-debian.sh --fetch-musl）"
  fi
}

bolt_check() {
  if command -v llvm-bolt >/dev/null 2>&1; then
    ok "llvm-bolt（$(llvm-bolt --version 2>/dev/null | head -1)）"
  elif command -v llvm-bolt-19 >/dev/null 2>&1; then
    ok "llvm-bolt-19"
  else
    no "llvm-bolt（arm64 的 llvm-19 包里应当自带）"
  fi
  if command -v perf >/dev/null 2>&1; then
    echo "  有 perf，试 perf_event 权限："
    perf stat -e cycles true 2>&1 | tail -2 | sed 's/^/    /' || true
  else
    warn "没有 perf：BOLT 只能走 -instrument 模式采 profile（慢 2–3 倍）"
  fi
}

# ================================================================ A. 在 Debian 里
if [ -f "$DEB_FILE" ] && [ -z "${PREFIX:-}" ]; then
  say "环境"
  ok "Debian/Ubuntu 容器内（$(head -1 /etc/debian_version)）"
  case $(uname -m) in
    aarch64 | arm64) ok "架构 aarch64" ;;
    *) warn "架构是 $(uname -m)，不是 aarch64 —— 采出来的 profile 用不上" ;;
  esac
  if [ "$MYUID" != 0 ]; then
    command -v sudo >/dev/null 2>&1 || die "需要 root（chroot-distro login 默认就是 root）"
    echo "  用 sudo 重启自己…"
    exec sudo bash "$0" "${ORIG_ARGS[@]}"
  fi

  case $MODE in
    enter) echo "  已经在 Debian 里了：cd $HERE 直接干活" ;;
    install)
      install_deps || die "有 $? 项依赖没装上，看上面的输出"
      echo
      echo "依赖齐全。下一步："
      echo "  cd $HERE && JOBS=4 scripts/pgo.sh config"
      echo "  JOBS=4 scripts/pgo.sh round --dry-run"
      ;;
    *)
      say "依赖"
      check_deps
      if [ "$WITH_BOLT" = 1 ]; then say "BOLT"; bolt_check; fi
      echo
      echo "只是检查，没有装任何东西。要装：--install"
      ;;
  esac
  exit 0
fi

# ================================================================ B. 在 Termux 里
say "环境"
if [ -z "${PREFIX:-}" ] || [ ! -d "${PREFIX:-}/bin" ]; then
  die "既不在 Termux 也不在 Debian 里，认不出环境（普通 Debian 上请直接用 scripts/deps-debian.sh）"
fi
ok "Termux（$PREFIX）"
case $(uname -m) in
  aarch64 | arm64) ok "架构 aarch64" ;;
  *) die "架构是 $(uname -m)。本脚本只服务 aarch64" ;;
esac

# 后端要在「还是 Termux 应用用户」时装：pkg 和 pip 都属于 Termux 这个 app，
# su 之后 uid 变成 root，pkg 会直接拒绝（"This program can only be run as
# the Termux app user"），pip 装出来的东西也不在 $PREFIX 里。所以这一段必须
# 排在 su 重启之前 —— 这是个顺序问题，不是有没有权限的问题。
ensure_backend() {
  command -v chroot-distro >/dev/null 2>&1 && return 0
  [ -x "$PREFIX/bin/chroot-distro" ] && return 0
  [ -x /system/bin/chroot-distro ] && return 0
  command -v proot-distro >/dev/null 2>&1 && return 0

  if [ "${NO_AUTO_BACKEND:-0}" = 1 ]; then
    warn "没有容器后端；NO_AUTO_BACKEND=1，不自动装"
    return 0
  fi
  if [ "$MODE" != install ]; then
    echo "  没有容器后端。--install 时会自动装 pip 版 chroot-distro"
    return 0
  fi
  command -v pkg >/dev/null 2>&1 || { warn "没有 pkg，跳过自动装后端"; return 0; }
  command -v pip >/dev/null 2>&1 || {
    echo "  装 python（pip 版 chroot-distro 要用）…"
    pkg install -y python >/dev/null 2>&1 || { warn "pkg install python 失败"; return 0; }
  }
  if ! command -v pip >/dev/null 2>&1; then
    warn "python 装上了但找不到 pip，跳过自动装后端"
    return 0
  fi

  say "容器后端（没有，自动装 pip 版 chroot-distro）"
  local idx=() pkgs=()
  [ -n "${PIP_INDEX:-}" ] && idx=(-i "$PIP_INDEX")
  # 新版 pip 要求显式承认「我在动系统 python」，老 pip 不认识这个参数。
  pip install --help 2>/dev/null | grep -q -- --break-system-packages &&
    pkgs=(--break-system-packages)
  echo "  装 chroot-distro…"
  pip install "${idx[@]}" "${pkgs[@]}" chroot-distro 2>&1 | tail -4 || true
  hash -r 2>/dev/null || true
  if command -v chroot-distro >/dev/null 2>&1 || [ -x "$PREFIX/bin/chroot-distro" ]; then
    ok "chroot-distro（pip 版，$PREFIX/bin/chroot-distro）"
    return 0
  fi
  warn "pip 装完还是找不到 chroot-distro"
  return 1
}

ensure_backend || true

# 有 root 才能 chroot；Termux 默认普通用户，先把自己重启成 root
if [ "$MYUID" != 0 ]; then
  command -v su >/dev/null 2>&1 || die "没有 su（Magisk/KernelSU 授权了吗？）"
  echo "  需要 root，正在用 su 重启自己（Magisk 会弹窗，点允许）…"
  # 两个坑：
  #   1. $0 可能是相对路径（scripts/deps-termux-chroot.sh），su 之后的 cwd
  #      不保证还在原目录，于是 /system/bin/sh 报 No such file；
  #   2. Magisk 的 su 用 /system/bin/sh 执行 -c，PATH 里没有 Termux 的
  #      $PREFIX/bin，只写 `bash` 会得到 "bash: inaccessible or not found"。
  # 所以解释器和脚本都钉成绝对路径；PREFIX/PATH 也得显式带过去 —— su 会清
  # 环境，丢了 PREFIX 脚本会把自己当成 Debian，走错分支。
  # LD_LIBRARY_PATH 是给 pip 版 chroot-distro 准备的：它是个 python 脚本，
  # root 下去跑 Termux 的 python，偶尔会因为找不到 Termux 的 libc++/libssl 挂。
  # TERMUX__* 也必须带：pip 版靠它们判断「我在 Termux 里」，丢了就认为自己在
  # 普通 Linux 上，转去 $HOME/.local/share 找容器 —— 明明装好了也报「没装」。
  SELF=$(cd "$(dirname "$0")" >/dev/null 2>&1 && pwd)/$(basename "$0")
  BASH_BIN=$(command -v bash 2>/dev/null || true)
  [ -n "$BASH_BIN" ] || BASH_BIN=$PREFIX/bin/bash
  ROOT_PATH="$PREFIX/bin:/system/bin:/system/xbin:/sbin:/usr/bin:/bin"
  ROOT_ENV=("PREFIX=$(printf %q "$PREFIX")" "PATH=$(printf %q "$ROOT_PATH")" \
            "LD_LIBRARY_PATH=$(printf %q "$PREFIX/lib")")
  for _v in TERMUX__PREFIX TERMUX__HOME TERMUX__ROOTFS TERMUX_VERSION \
            TERMUX_APP__PACKAGE_NAME TERMUX_APP__APP_VERSION_NAME HOME; do
    [ -n "${!_v:-}" ] && ROOT_ENV+=("$_v=$(printf %q "${!_v}")")
  done
  exec su -c "${ROOT_ENV[*]} $(printf %q "$BASH_BIN") $(printf %q "$SELF") $(printf '%q ' "${ORIG_ARGS[@]}")"
fi
ok "root"

# ---- 后端选择
BACKEND=""
if command -v chroot-distro >/dev/null 2>&1 || [ -x "$PREFIX/bin/chroot-distro" ]; then
  BACKEND=chroot-distro
elif [ -x /system/bin/chroot-distro ]; then
  BACKEND=chroot-raw
elif command -v proot-distro >/dev/null 2>&1; then
  BACKEND=proot-distro
fi

say "容器后端"
case $BACKEND in
  chroot-distro) ok "chroot-distro（$PREFIX/bin 里的包装）" ;;
  chroot-raw) ok "/system/bin/chroot-distro（没建 \$PREFIX/bin 包装，这里直接调）" ;;
  proot-distro) warn "只有 proot-distro：用它下 rootfs，但进去用 chroot，不用 proot login" ;;
  *) no "既没有 chroot-distro 也没有 proot-distro" ;;
esac

# 防呆：termux-chroot 是 proot 包里的假 chroot（把 /usr 等重定向到 $PREFIX），
# 不是 chroot-distro。它装不了发行版，也改不了 triple，别拿它当替代品。
if [ -z "$BACKEND" ] && command -v termux-chroot >/dev/null 2>&1; then
  warn "你有 termux-chroot（来自 proot 包）：那是给 Termux 自身程序用的假 chroot，
     只能把 /usr /etc 指向 \$PREFIX，装不了 Debian，也换不了 glibc/musl，不适用"
fi

# $PREFIX/bin 不一定在 root 的 PATH 里（取决于 su 怎么带环境），直接调绝对路径
cd_run() {
  if [ "$BACKEND" = chroot-distro ]; then
    if command -v chroot-distro >/dev/null 2>&1; then chroot-distro "$@"
    else "$PREFIX/bin/chroot-distro" "$@"
    fi
  else
    /system/bin/chroot-distro "$@"
  fi
}

# 判「装没装」不能只看 list 的文本，各家实现的落点也不一样：
#   Magisk 模块版          /data/local/chroot-distro/<名字>
#   pip 版（Termux 上）    $PREFIX/var/lib/chroot-distro/containers/<名字>/rootfs
#   pip 版（环境判错时）   ~/.local/share/chroot-distro/containers/<名字>/rootfs
# 最后一种真会发生：pip 版靠 TERMUX__PREFIX / TERMUX_VERSION 这些变量判断
# 「我是不是在 Termux 里」，su 会清环境，判错就跑去 root 的 ~/.local/share
# 找容器，于是明明装好了却说没有。所以路径全查一遍，list 只作补充。
cd_dirs() {
  local bare=${CD_NAME%%:*} n
  for n in "$CD_NAME" "$bare"; do
    printf '%s\n' \
      "/data/local/chroot-distro/$n" \
      "${PREFIX:-}/var/lib/chroot-distro/containers/$n/rootfs" \
      "${HOME:-/root}/.local/share/chroot-distro/containers/$n/rootfs" \
      "/root/.local/share/chroot-distro/containers/$n/rootfs" \
      "/data/data/com.termux/files/usr/var/lib/chroot-distro/containers/$n/rootfs"
  done
}

cd_installed() {
  local bare=${CD_NAME%%:*} d out
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] && return 0
  done <<< "$(cd_dirs)"
  out=$(cd_run list 2>/dev/null || true)
  printf '%s\n' "$out" | grep -qw -- "$CD_NAME" && return 0
  printf '%s\n' "$out" | grep -qw -- "$bare" && return 0
  return 1
}

# 找不到时把「查了哪儿、list 说了什么」原样打出来，省得用户猜
cd_why_missing() {
  local d
  echo "  找过的位置（都没有）："
  while IFS= read -r d; do printf '    %s\n' "$d"; done <<< "$(cd_dirs)"
  echo "  chroot-distro list 的输出："
  cd_run list 2>&1 | head -20 | sed 's/^/    /' || true
  echo "  如果上面列着容器但名字不同：CD_NAME=<那个名字> $PROG --enter"
}

if [ "$BACKEND" = chroot-distro ] || [ "$BACKEND" = chroot-raw ]; then
  case $MODE in
    enter)
      if ! cd_installed; then
        echo "[$PROG] 找不到 $CD_NAME" >&2
        cd_why_missing
        die "还没装容器就先 --install；装过但名字不同就 CD_NAME=<那个> 再来"
      fi
      echo "进入 $CD_NAME（退出用 exit）"
      cd_run login "$CD_NAME" || {
        echo "[$PROG] login 失败，诊断：" >&2
        cd_why_missing
        die "进不去 $CD_NAME"
      }
      ;;
    install)
      if cd_installed; then
        ok "$CD_NAME 已经在了，跳过安装"
      else
        echo "  安装 $CD_IMAGE（下载 rootfs，几分钟）"
        if ! cd_run install "$CD_IMAGE"; then
          cd_installed ||
            die "chroot-distro install $CD_IMAGE 失败。
  名字不对：Magisk 模块版用 CD_NAME=debian，pip 版认 docker 名，可试 CD_IMAGE=debian:12
  网络问题：pip 版是从 Docker Hub 拉的，国内经常拉不动 —— 换成能通的镜像源，
            或者改用 Magisk 模块版（支持本地 rootfs tar）"
          warn "install 返回非零，但容器已经在了，继续"
        fi
      fi
      cat <<EOF

容器就绪。接下来都在 Termux 里执行（不是 chroot 里）：

  scripts/deps-termux-chroot.sh --enter      # 进去，默认 root

  # 进去之后：
  apt update && apt install -y git
  git clone <本仓库地址> /root/repo
  cd /root/repo && scripts/deps-termux-chroot.sh --install
  JOBS=4 scripts/pgo.sh round

为什么要在里面重新 clone：chroot-distro 的 --bind 在不同魔改版本上行为不一致，
直接把仓库 bind 进去不一定生效；容器里 clone 一次最省事，容器和 Termux 的 home
本来就是隔离的，权限也不会互相踩。
EOF
      if [ "$WITH_BOLT" = 1 ]; then
        echo
        echo "BOLT：依赖装完后，在容器里跑 scripts/deps-termux-chroot.sh --bolt"
      fi
      ;;
    *)
      if cd_installed; then ok "$CD_NAME 已安装"; else no "$CD_NAME 未安装（--install 会装）"; fi
      echo
      echo "检查完毕：缺 $MISSING 项"
      if [ "$MISSING" = 0 ]; then exit 0; else exit 1; fi
      ;;
  esac
  exit 0
fi

# ---- proot-distro 兜底：下 rootfs，然后 chroot 进去
if [ "$BACKEND" = proot-distro ]; then
  if [ ! -f "$ROOTFS/etc/debian_version" ]; then
    if [ "$MODE" != install ]; then no "$ROOTFS（--install 会下）"; exit 1; fi
    echo "  没有 rootfs，用 proot-distro 下 Debian arm64"
    proot-distro install debian || die "proot-distro install debian 失败"
  fi
  ok "$ROOTFS"

  ismounted() { grep -qs " $1 " /proc/mounts; }
  mount_all() {
    mkdir -p "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev" "$ROOTFS/dev/pts" "$ROOTFS/root/repo"
    ismounted "$ROOTFS/proc" || mount -t proc proc "$ROOTFS/proc"
    ismounted "$ROOTFS/sys" || mount --bind /sys "$ROOTFS/sys"
    ismounted "$ROOTFS/dev" || mount --bind /dev "$ROOTFS/dev"
    ismounted "$ROOTFS/dev/pts" || mount --bind /dev/pts "$ROOTFS/dev/pts"
    ismounted "$ROOTFS/root/repo" || mount --bind "$HERE" "$ROOTFS/root/repo"
    [ -f "${PREFIX:-}/etc/resolv.conf" ] && cp -f "${PREFIX:-}/etc/resolv.conf" "$ROOTFS/etc/resolv.conf"
    return 0
  }
  command -v chroot >/dev/null 2>&1 || die "没有 chroot 命令（toybox 应当自带）"

  case $MODE in
    enter)
      mount_all
      echo "进入 $ROOTFS（仓库在 /root/repo，退出用 exit）"
      exec chroot "$ROOTFS" /bin/bash --login
      ;;
    install)
      mount_all
      echo "在 chroot 里装依赖（几分钟到十几分钟）"
      tmp=$ROOTFS/root/setup-deps.sh
      {
        echo '#!/bin/bash'
        echo 'set -uo pipefail'
        echo "HERE=/root/repo"
        declare -f die ok no warn say install_deps
        echo 'install_deps'
      } > "$tmp"
      chmod +x "$tmp"
      chroot "$ROOTFS" /bin/bash "$tmp" || warn "有依赖没装上，进去后重跑 --install 可补"
      echo
      echo "完成。进入：scripts/deps-termux-chroot.sh --enter"
      ;;
    *)
      ok "rootfs 在：进去用 --enter，装依赖用 --install"
      if [ "$WITH_BOLT" = 1 ]; then warn "BOLT 检查要在容器里跑：--enter 之后 --bolt"; fi
      exit 0
      ;;
  esac
  exit 0
fi

# 走到这里说明后端还是没有。两种情况分开说：
#   - 现在在 root（su 里）：pkg / pip 根本跑不了，说清楚要退出去重跑；
#   - 已经在 Termux 用户下：那就是刚才的 pip 装失败了，多半是网络。
if [ "$(id -u)" = 0 ]; then
  die "没有可用的容器后端。
  现在是 root，pkg / pip 在这里跑不了 —— 自动装必须在 Termux 用户下做。
  退出 root（exit），然后：
    cd ~/repo && scripts/deps-termux-chroot.sh --install
  国内网络建议顺手换 pip 源：
    PIP_INDEX=https://mirrors.cernet.edu.cn/pypi/web/simple scripts/deps-termux-chroot.sh --install
  pip 路线不通就上 Magisk 模块（只能刷 zip，脚本装不了）：
    刷 Magisk-Modules-Alt-Repo/chroot-distro 和 osm0sis 的 BusyBox-NDK（要 v1.36.1）
    落到 /system/bin/chroot-distro 后建 \$PREFIX/bin 包装：
      printf '#!/data/data/com.termux/files/usr/bin/bash\nexec su -c \"/system/bin/chroot-distro \$*\"\n' > \$PREFIX/bin/chroot-distro && chmod +x \$PREFIX/bin/chroot-distro
  或者免 root 的 proot-distro：pkg install proot-distro（慢好几倍）"
fi
die "没有可用的容器后端，自动装也没成功（看上面的 pip 输出，多半是网络）。
  手动重试（国内换源）：
    pkg install -y python
    pip install -i https://mirrors.cernet.edu.cn/pypi/web/simple chroot-distro --break-system-packages
  或者：pkg install proot-distro（免 root，慢好几倍）
  不想让脚本动 pkg/pip：NO_AUTO_BACKEND=1"
