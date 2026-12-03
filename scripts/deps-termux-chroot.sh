#!/usr/bin/env bash
# 在 Termux（root）里准备一个 Debian arm64 chroot，用来跑 aarch64 原生训练/构建。
#
#   scripts/deps-termux-chroot.sh            # 只检查：环境、rootfs、依赖
#   scripts/deps-termux-chroot.sh --install  # 建 rootfs（若没有）+ 装依赖
#   scripts/deps-termux-chroot.sh --enter    # 进 chroot（挂好 /proc /dev，bind 仓库）
#   scripts/deps-termux-chroot.sh --bolt     # 额外检查 BOLT 能不能用（llvm-bolt / perf）
#
# 为什么要 chroot 而不是直接用 Termux 的 clang：
#   Termux 的 clang 目标是 aarch64-linux-android（bionic），而 NDK 的宿主工具是
#   aarch64-linux-musl 静态二进制。目标三元组不同，前端 IR 就不同，PGO 的 CFG
#   哈希对不上；编出来的东西也不一定能在 proot/普通 Linux 上跑。Debian chroot
#   里用同一套 musl 工具链，才和 x86 上那套流程对齐。
#
# 为什么不用 proot 跑：proot 靠 ptrace 拦系统调用，编译这种 fork/exec 密集的
# 负载会慢好几倍。有 root 就直接 chroot。
#
# 环境变量：
#   ROOTFS=<目录>     默认 $PREFIX/var/lib/proot-distro/installed-rootfs/debian
#   APT_MIRROR=<url>  默认沿用 rootfs 里的 sources.list
set -euo pipefail

PROG=$(basename "$0")
HERE=$(cd "$(dirname "$0")/.." && pwd)
ROOTFS=${ROOTFS:-${PREFIX:-}/var/lib/proot-distro/installed-rootfs/debian}
MODE=check
WITH_BOLT=0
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

# ---------------------------------------------------------------- 环境判定
say "环境"
[ -n "${PREFIX:-}" ] && [ -d "${PREFIX:-}/bin" ] \
  || die "这不是 Termux（没有 \$PREFIX）。普通 Debian 上直接用 scripts/deps-debian.sh"
ok "Termux（$PREFIX）"

case $(uname -m) in
  aarch64 | arm64) ok "架构 aarch64" ;;
  *) die "架构是 $(uname -m)。本脚本只服务 aarch64 的 Termux" ;;
esac

# 有 root 才能 chroot。Termux 默认以普通用户跑，所以先把自己重启成 root。
if [ "$(id -u)" != 0 ]; then
  command -v su >/dev/null 2>&1 || die "没有 su，装不了 root（magisk 之类）"
  echo "  需要 root，正在用 su 重启自己…"
  exec su -c "$(printf '%q ' "$0" "${ORIG_ARGS[@]}")"
fi
ok "root"
command -v chroot >/dev/null 2>&1 || die "没有 chroot 命令（toybox 应当自带；都没有就用 proot 兜底）"

# ---------------------------------------------------------------- rootfs
say "Debian rootfs"
if [ -f "$ROOTFS/etc/debian_version" ]; then
  ok "$ROOTFS（$(cat "$ROOTFS/etc/debian_version" 2>/dev/null | head -1)）"
else
  if [ "$MODE" = install ]; then
    echo "  没有 rootfs，用 proot-distro 下 Debian arm64"
    # proot-distro 以普通用户身份下载并解包，rootfs 落到 $PREFIX/var/lib/...
    command -v proot-distro >/dev/null 2>&1 || {
      echo "  先装 proot-distro：pkg install -y proot-distro"
      die "缺少 proot-distro"
    }
    proot-distro install debian || die "proot-distro install debian 失败"
    [ -d "$ROOTFS" ] || die "装完了但没找到 $ROOTFS（rootfs 位置变了？用 ROOTFS=... 指定）"
    ok "$ROOTFS"
  else
    no "$ROOTFS（--install 会建；也可以 ROOTFS=... 指向已有 rootfs）"
  fi
fi

ismounted() { grep -qs " $1 " /proc/mounts; }

mount_all() {
  mkdir -p "$ROOTFS/proc" "$ROOTFS/sys" "$ROOTFS/dev" "$ROOTFS/dev/pts" "$ROOTFS/root/repo"
  ismounted "$ROOTFS/proc" || mount -t proc proc "$ROOTFS/proc"
  ismounted "$ROOTFS/sys" || mount --bind /sys "$ROOTFS/sys"
  ismounted "$ROOTFS/dev" || mount --bind /dev "$ROOTFS/dev"
  ismounted "$ROOTFS/dev/pts" || mount --bind /dev/pts "$ROOTFS/dev/pts"
  # 仓库 bind 进去，chroot 里就能直接跑 scripts/pgo.sh
  ismounted "$ROOTFS/root/repo" || mount --bind "$HERE" "$ROOTFS/root/repo"
  # Termux 的 DNS 在 $PREFIX/etc/resolv.conf，chroot 里得自己带一份
  if [ -f "${PREFIX:-}/etc/resolv.conf" ]; then
    cp -f "${PREFIX:-}/etc/resolv.conf" "$ROOTFS/etc/resolv.conf"
  elif [ -f /etc/resolv.conf ]; then
    cp -f /etc/resolv.conf "$ROOTFS/etc/resolv.conf"
  fi
}

if [ "$MODE" = enter ]; then
  [ -d "$ROOTFS" ] || die "rootfs 不存在，先 --install"
  mount_all
  echo "进入 $ROOTFS（仓库在 /root/repo，退出用 exit）"
  exec chroot "$ROOTFS" /bin/bash --login
fi

# ---------------------------------------------------------------- 依赖
# 在 chroot 里跑的部分：写成脚本再 chroot 执行，避免多层引号地狱
gen_setup() {
  local out=$ROOTFS/root/setup-deps.sh
  mkdir -p "$ROOTFS/root"
  cat > "$out" <<'INNER'
#!/bin/bash
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
MISS=0
no() { printf '  [缺]   %s\n' "$*"; MISS=$((MISS + 1)); }
ok() { printf '  [ok]   %s\n' "$*"; }
warn() { printf '  [注意] %s\n' "$*"; }

echo "== apt"
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
apt-get update -qq || { echo "apt-get update 失败（网络？镜像源？）"; exit 1; }

# Debian 12 bookworm 没有 clang-19；trixie/13 才自带。没有就加 apt.llvm.org。
if ! apt-cache show clang-19 >/dev/null 2>&1; then
  . /etc/os-release
  codename=${VERSION_CODENAME:-bookworm}
  echo "  仓库里没有 clang-19，添加 apt.llvm.org（$codename）"
  apt-get install -y -qq wget gnupg ca-certificates >/dev/null
  wget -qO- https://apt.llvm.org/llvm-snapshot.gpg.key \
    | gpg --dearmor -o /usr/share/keyrings/llvm.gpg
  echo "deb [signed-by=/usr/share/keyrings/llvm.gpg] http://apt.llvm.org/$codename/ llvm-toolchain-$codename-19 main" \
    > /etc/apt/sources.list.d/llvm19.list
  apt-get update -qq || true
fi

PKGS="clang-19 lld-19 llvm-19 clang-tools-19 libclang-rt-19-dev \
      cmake ninja-build git python3 build-essential pkg-config \
      zlib1g-dev libzstd-dev libxml2-dev libedit-dev libncurses-dev \
      curl xz-utils file ccache"
echo "== 安装（约 1.5–2 GB）"
# shellcheck disable=SC2086
apt-get install -y -qq $PKGS || { no "apt-get install 失败，看上面"; exit 1; }

echo "== 校验"
for t in clang-19 llvm-tblgen-19 clang-tblgen-19 ld.lld-19 cmake ninja git; do
  if command -v "$t" >/dev/null 2>&1; then ok "$t"; else no "$t"; fi
done
command -v clang >/dev/null 2>&1 || ln -sf /usr/bin/clang-19 /usr/local/bin/clang
command -v clang++ >/dev/null 2>&1 || ln -sf /usr/bin/clang++-19 /usr/local/bin/clang++
command -v llvm-tblgen >/dev/null 2>&1 || ln -sf /usr/bin/llvm-tblgen-19 /usr/local/bin/llvm-tblgen
command -v clang-tblgen >/dev/null 2>&1 || ln -sf /usr/bin/clang-tblgen-19 /usr/local/bin/clang-tblgen

clang --version | head -1
rt=$(clang -print-runtime-dir 2>/dev/null || true)
if [ -n "$rt" ] && ls "$rt"/libclang_rt.profile*.a >/dev/null 2>&1; then
  ok "profile runtime（$rt）"
else
  no "libclang_rt.profile.a（PGO 插桩必需）"
fi

echo "== musl 交叉工具链"
if [ -x /root/toolchains/aarch64-linux-musl-cross/bin/aarch64-linux-musl-gcc ]; then
  ok "已有"
elif [ -d /root/repo/scripts ]; then
  bash /root/repo/scripts/deps-debian.sh --fetch-musl || no "musl 工具链下载失败"
else
  no "仓库没 bind 进来，手动跑 scripts/deps-debian.sh --fetch-musl"
fi

echo "== 资源"
mem=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
echo "  内存 ${mem}GB，CPU $(nproc) 核"
if [ "${mem:-0}" -lt 8 ]; then
  warn "内存不足 8GB：JOBS 压到 2–3，LLVM 链接阶段最容易 OOM"
else
  warn "手机散热优先，JOBS 建议 4（大核数，不是 $(nproc)）"
fi
echo
[ "$MISS" = 0 ] && echo "依赖齐全" || echo "缺 $MISS 项，见上"
exit "$MISS"
INNER
  chmod +x "$out"
  echo "$out"
}

if [ "$MODE" = install ]; then
  [ -d "$ROOTFS" ] || die "rootfs 不存在（先不带参数跑一遍看提示）"
  mount_all
  s=$(gen_setup)
  echo
  echo "在 chroot 里装依赖（几分钟到十几分钟，取决于网速）"
  chroot "$ROOTFS" /bin/bash /root/setup-deps.sh || die "依赖安装有失败项，看上面的输出"
  echo
  echo "完成。进入：scripts/deps-termux-chroot.sh --enter"
  echo "进去之后：cd /root/repo && JOBS=4 scripts/pgo.sh config"
else
  # 只检查：不挂载，只看看 rootfs 里有没有东西
  if [ -d "$ROOTFS" ]; then
    s=$ROOTFS/root/setup-deps.sh
    if [ -f "$s" ]; then ok "root/setup-deps.sh 已生成（--install 会重新生成）"; else no "还没跑过 --install"; fi
  fi
  echo
  echo "检查完毕：缺 $MISSING 项"
  [ "$MISSING" = 0 ] && exit 0 || exit 1
fi

# ---------------------------------------------------------------- BOLT（可选）
if [ "$WITH_BOLT" = 1 ]; then
  say "BOLT 可行性"
  mount_all
  chroot "$ROOTFS" /bin/bash -c '
    command -v llvm-bolt >/dev/null 2>&1 && llvm-bolt --version 2>/dev/null | head -1 \
      || command -v llvm-bolt-19 >/dev/null 2>&1 && llvm-bolt-19 --version 2>/dev/null | head -1 \
      || echo "  没有 llvm-bolt（arm64 的 Debian 包里应当自带，apt: llvm-19）"
    if command -v perf >/dev/null 2>&1; then
      echo "  有 perf；试一下 perf_event 权限："
      perf stat -e cycles true 2>&1 | tail -2
    else
      echo "  没有 perf：BOLT 只能走 -instrument 模式采 profile（能用，但慢 2–3 倍）"
    fi
  '
  echo
  echo "结论怎么读："
  echo "  llvm-bolt 有、perf 能用   -> 可以走 perf record 采 BOLT profile"
  echo "  llvm-bolt 有、perf 被拒  -> 走 llvm-bolt -instrument，按 docs/pgo-bolt.md 的步骤"
  echo "  连 llvm-bolt 都没有      -> 放弃 BOLT，把 PGO 做好就够了"
fi
