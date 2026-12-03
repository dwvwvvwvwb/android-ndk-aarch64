#!/usr/bin/env bash
# BOLT：给已经编好的 clang 做后链接优化。
#
#   scripts/bolt.sh probe                  # 只探：llvm-bolt 能不能处理我们这个二进制
#   scripts/bolt.sh apply --data=x.fdata   # 真做：BOLT 后用 --version 验证，坏了自动还原
#
# 默认目标：pgo-work/llvm-install-pgo/bin/clang（PGO 之后、makedk 之前）
#
# 为什么要先 probe：本包的宿主工具是 **静态链接 musl**（-static -pie，无解释器）。
# BOLT 对完全静态的 PIE 支持一向不稳（自举重定位、.eh_frame、跳转表都容易出事），
# 而且失败方式往往是「改坏了但没报错」——所以先在一个副本上试，能跑 --version 再谈。
#
# 采 BOLT profile 的两条路（都得在 aarch64 设备上）：
#   1) perf record -e cycles:u -j any,u -o perf.data -- clang ...   （要 perf_event 权限）
#   2) llvm-bolt clang -instrument -o clang.inst                    （无权限时用，慢 2–3 倍）
#      ./clang.inst ... 跑一轮真实编译，会在 cwd 产生 default.fdata
set -euo pipefail

PROG=$(basename "$0")
HERE=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-$HERE/pgo-work}
TARGET=${TARGET:-$WORK/llvm-install-pgo/bin/clang}
DATA=""
DRY=0
CMD=${1:-}
shift || true

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "[$PROG] 错误: $*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

case $CMD in
  probe | apply) ;;
  -h | --help | "") usage; exit 0 ;;
  *) die "未知子命令: $CMD（probe / apply）" ;;
esac

while [ $# -gt 0 ]; do
  case $1 in
    --bin) TARGET=$2; shift 2 ;;
    --bin=*) TARGET=${1#--bin=}; shift ;;
    --data) DATA=$2; shift 2 ;;
    --data=*) DATA=${1#--data=}; shift ;;
    --dry-run) DRY=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "未知参数: $1" ;;
  esac
done

# ---------------------------------------------------------------- 找工具
BOLT=""
for c in llvm-bolt llvm-bolt-19 /usr/lib/llvm-19/bin/llvm-bolt /usr/bin/llvm-bolt-19; do
  if command -v "$c" >/dev/null 2>&1; then BOLT=$(command -v "$c"); break; fi
  [ -x "$c" ] && { BOLT=$c; break; }
done
[ -n "$BOLT" ] || die "找不到 llvm-bolt（apt: llvm-19；Debian 只在 x86_64/aarch64 上编它）"
say "llvm-bolt"
"$BOLT" --version 2>/dev/null | head -1 || true

[ -f "$TARGET" ] || die "找不到目标二进制：$TARGET（先跑 scripts/pgo.sh build）"
say "目标"
printf '  %s\n' "$TARGET"
file "$TARGET" 2>/dev/null | sed 's/^/  /' || true
command -v readelf >/dev/null 2>&1 && {
  # 静态 PIE 的标志：ET_DYN + 没有 PT_INTERP
  readelf -h "$TARGET" 2>/dev/null | awk -F: '/Type:/{gsub(/^ +/,"",$2); print "  ELF Type: " $2}' || true
  if readelf -l "$TARGET" 2>/dev/null | grep -q INTERP; then
    echo "  PT_INTERP: 有（动态链接）"
  else
    echo "  PT_INTERP: 无（静态）"
  fi
} || true

# ---------------------------------------------------------------- probe
if [ "$CMD" = probe ]; then
  say "试探（在副本上做，不动原件）"
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  out=$tmp/clang.bolt
  set +e
  "$BOLT" "$TARGET" -o "$out" 2> "$tmp/err.log"
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    echo "  llvm-bolt 退出码 $rc："
    sed 's/^/    /' "$tmp/err.log" | head -15
    echo
    echo "结论：这个二进制 BOLT 处理不了。别硬上，PGO 已经吃掉了大部分差距。"
    exit 1
  fi
  echo "  llvm-bolt 处理成功，输出 $(stat -c%s "$out" 2>/dev/null || echo '?') 字节"
  file "$out" 2>/dev/null | sed 's/^/  /' || true
  if [ "$DRY" = 0 ]; then
    if "$out" --version >/dev/null 2>&1; then
      echo "  改写后的二进制能跑 --version"
      echo
      echo "结论：可行。用 scripts/bolt.sh apply --data=<profile.fdata> 正式做。"
    else
      echo "  改写后的二进制跑不起来（或不是本机架构）"
      echo
      echo "结论：结构能改但产物不可用 —— 静态 PIE 的坑。放弃 BOLT，或改用动态链接的产物再试。"
      exit 1
    fi
  fi
  exit 0
fi

# ---------------------------------------------------------------- apply
[ -n "$DATA" ] || die "apply 需要 --data=<profile.fdata>（perf 的用 llvm-bolt <bin> -data=perf.data）"
[ -f "$DATA" ] || die "profile 不存在：$DATA"

say "BOLT 应用"
echo "  profile: $DATA"
# 顺序很重要：BOLT 必须在 strip 之前（makedk.sh 会 strip），否则符号没了没法分析
FLAGS=(-reorder-blocks=ext-tsp -reorder-functions=hfsort -split-functions
       -split-eh -icf=1 -use-gnu-stack)
if [ "$DRY" = 1 ]; then
  printf '  $ %s %s %s -data=%s -o <tmp>\n' "$BOLT" "$TARGET" "${FLAGS[*]}" "$DATA"
  exit 0
fi

bak=$TARGET.prebold
[ -e "$bak" ] || cp -p "$TARGET" "$bak"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if ! "$BOLT" "$TARGET" "${FLAGS[@]}" -data="$DATA" -o "$tmp/out"; then
  echo "  BOLT 失败，原件没动" >&2
  exit 1
fi
chmod +x "$tmp/out"
if ! "$tmp/out" --version >/dev/null 2>&1; then
  echo "  BOLT 产出的二进制跑不起来，保留原件（备份 $bak）" >&2
  exit 1
fi
mv -f "$tmp/out" "$TARGET"
echo "  完成：$TARGET（原件备份在 $bak）"
echo "  验证：$TARGET --version"
echo "  下一步：scripts/makedk.sh <官方NDK> $WORK/llvm-install-pgo out/android-ndk-r28b"
