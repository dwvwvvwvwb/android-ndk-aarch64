#!/usr/bin/env bash
# scripts/deps-termux-chroot.sh 的冒烟测试：只验环境判定、后端选择与报错，不装任何东西。
set -uo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0
check() {
  if eval "$2" >/dev/null 2>&1; then PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"
  else FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; fi
}
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
ok() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
say() { printf '\n== %s\n' "$*"; }

S=$ROOT/scripts/deps-termux-chroot.sh

say "在 Debian 里（本机就是，没有 \$PREFIX）"
( unset PREFIX; "$S" --check > "$T/in.log" 2>&1 ); rc=$?
check "识别成 Debian 容器内"         "grep -q 'Debian/Ubuntu 容器内' \"$T/in.log\""
check "只检查不安装（提示 --install）" "grep -q '只是检查，没有装任何东西' \"$T/in.log\""
check "检查模式退出码为 0"           "[ $rc = 0 ]"

say "既不是 Termux 也不是 Debian"
mkdir -p "$T/empty"
# 用一个假 uname 让脚本走 Termux 分支，又不给 PREFIX
printf '#!/bin/sh\necho aarch64\n' > "$T/fakebin_uname"
mkdir -p "$T/fb" && cp "$T/fakebin_uname" "$T/fb/uname" && chmod +x "$T/fb/uname"
( PATH="$T/fb:$PATH" DEB_FILE=/nonexistent "$S" > "$T/none.log" 2>&1 ) || true
check "没有 PREFIX 时给出可读的报错"  "grep -q '认不出环境' \"$T/none.log\""

say "假 Termux + 非 aarch64"
mkdir -p "$T/prefix/bin" "$T/fb32"
printf '#!/bin/sh\necho x86_64\n' > "$T/fb32/uname" && chmod +x "$T/fb32/uname"
( PATH="$T/fb32:$PATH" PREFIX="$T/prefix" "$S" > "$T/arch.log" 2>&1 ) && bad "x86_64 却通过了"
check "拒绝非 aarch64"               "grep -q '只服务 aarch64' \"$T/arch.log\""

say "假 Termux + aarch64 + chroot-distro"
mkdir -p "$T/cdbin"
cat > "$T/cdbin/chroot-distro" <<'EOF'
#!/bin/sh
case $1 in
  list) echo "debian   [installed]  Debian 12" ;;
  *) echo "fake $*" ;;
esac
EOF
chmod +x "$T/cdbin/chroot-distro"
( PATH="$T/cdbin:$T/fb:$PATH" PREFIX="$T/prefix" "$S" > "$T/cd.log" 2>&1 ); rc=$?
check "认到 chroot-distro"           "grep -q 'chroot-distro' \"$T/cd.log\""
check "列出 debian 已安装"           "grep -q 'debian 已安装' \"$T/cd.log\""
check "chroot-distro 就绪时退出 0"   "[ $rc = 0 ]"
check "不再提 proot-distro 兜底"     "! grep -q '只有 proot-distro' \"$T/cd.log\""

say "假 Termux + aarch64 + 只有 proot-distro"
mkdir -p "$T/pdbin"
printf '#!/bin/sh\necho fake\n' > "$T/pdbin/proot-distro" && chmod +x "$T/pdbin/proot-distro"
( PATH="$T/pdbin:$T/fb:$PATH" PREFIX="$T/prefix" ROOTFS="$T/nope" "$S" > "$T/pd.log" 2>&1 ) \
  && bad "没有 rootfs 时检查模式却返回 0"
check "报出缺 rootfs"                "grep -q '\\[缺\\]' \"$T/pd.log\""
check "提醒 --install 会下"          "grep -q '\\-\\-install 会下' \"$T/pd.log\""

say "假 Termux + aarch64 + 什么后端都没有（在 root 下，即 su 里）"
( PATH="$T/empty:$T/fb:$PATH" PREFIX="$T/prefix" "$S" > "$T/nb.log" 2>&1 ) && bad "没有后端却通过了"
check "点明 pkg/pip 在 su 里跑不了"  "grep -q 'pkg / pip 在这里跑不了' \"$T/nb.log\""
check "让用户退出 root 重跑"        "grep -q '退出 root' \"$T/nb.log\""
check "给出 Magisk 模块版的装法"    "grep -q 'Magisk 模块' \"$T/nb.log\""

say "假 Termux + 没有后端 + 普通用户（自动装 pip 版）"
# 用独立的 prefix：pip 会在里面落一个 chroot-distro，别污染后面的用例
mkdir -p "$T/prefix2/bin" "$T/tools"
printf '#!/bin/sh\necho "PKG: $*"\n' > "$T/tools/pkg"
printf '#!/bin/sh\necho "FAKE-SU: $*"\n' > "$T/tools/su"
cat > "$T/tools/pip" <<'PIP'
#!/bin/sh
if [ "$1" = install ] && [ "$2" = "--help" ]; then echo "  --break-system-packages"; exit 0; fi
echo "PIP: $*"
printf '#!/bin/sh\necho fake\n' > "$PREFIX/bin/chroot-distro"
chmod +x "$PREFIX/bin/chroot-distro"
PIP
chmod +x "$T/tools/pkg" "$T/tools/su" "$T/tools/pip"
( PATH="$T/tools:$T/fb:$T/empty2:$PATH" PREFIX="$T/prefix2" FAKE_UID=1000 "$S" --install > "$T/auto.log" 2>&1 ) || true
check "自动 pip 装 chroot-distro"     "grep -q 'PIP: install --break-system-packages chroot-distro' \"$T/auto.log\""
check "装完就认到后端"               "grep -q 'pip 版' \"$T/auto.log\""
check "之后再 su 重启"               "grep -q '正在用 su 重启' \"$T/auto.log\""
check "su 带过 LD_LIBRARY_PATH"      "grep -q 'LD_LIBRARY_PATH=' \"$T/auto.log\""
check "自动装前不碰 pkg（已有 pip）"  "! grep -q 'PKG: install -y python' \"$T/auto.log\""

say "假 Termux + aarch64 + 只有 termux-chroot（proot 的假 chroot）"
mkdir -p "$T/tcbin"
printf '#!/bin/sh\necho fake\n' > "$T/tcbin/termux-chroot" && chmod +x "$T/tcbin/termux-chroot"
( PATH="$T/tcbin:$T/fb:$PATH" PREFIX="$T/prefix" "$S" > "$T/tc.log" 2>&1 ) \
  && bad "只有 termux-chroot 时检查模式却返回 0"
check "点明 termux-chroot 不是容器后端" "grep -q '假 chroot' \"$T/tc.log\""

say "假 Termux + pip 版容器布局（\$PREFIX/var/lib/chroot-distro）"
mkdir -p "$T/prefix3/bin" "$T/prefix3/var/lib/chroot-distro/containers/debian/rootfs"
cat > "$T/prefix3/bin/chroot-distro" <<'EOF'
#!/bin/sh
case $1 in
  list) echo "debian  1.2G  debian:12  ready" ;;
  login) echo "LOGIN $2" ;;
esac
EOF
chmod +x "$T/prefix3/bin/chroot-distro"
( PATH="$T/fb:/usr/bin:/bin" PREFIX="$T/prefix3" "$S" --enter > "$T/pip.log" 2>&1 ) || true
check "认 pip 版的 containers/<名>/rootfs" "grep -q '进入 debian' \"$T/pip.log\""
check "能进容器（login 被调用）"           "grep -q 'LOGIN debian' \"$T/pip.log\""

say "假 Termux + 容器路径对不上时的诊断"
mkdir -p "$T/prefix4/bin"
printf '#!/bin/sh\ncase $1 in list) echo "no containers";; esac\n' > "$T/prefix4/bin/chroot-distro"
chmod +x "$T/prefix4/bin/chroot-distro"
( PATH="$T/fb:/usr/bin:/bin" PREFIX="$T/prefix4" "$S" --enter > "$T/miss.log" 2>&1 ) && bad "找不到容器却成功了"
check "列出查过的位置"                 "grep -q '找过的位置' \"$T/miss.log\""
check "贴上 list 的原样输出"           "grep -q 'chroot-distro list 的输出' \"$T/miss.log\""
check "提示 CD_NAME= 换名字"           "grep -q 'CD_NAME=<那个' \"$T/miss.log\""

say "profile runtime 用 -print-file-name 判"
if grep -Fq -- '-print-file-name=libclang_rt.profile.a' "$S"; then
  ok "用 -print-file-name 问 clang 要文件"
else
  bad "还在只靠 -print-runtime-dir"
fi
if grep -Fq 'diag_profile_rt' "$S"; then
  ok "缺了会把 clang 看到的路径摆出来"
else
  bad "没有诊断输出"
fi

say "容器里不靠 command -v 判断 bare name"
# chroot-distro 会把 $PREFIX/bin 追加进容器 PATH，Termux 自己那份 clang /
# ld.lld 也能被找到；用它判断「已经有了」就会跳过建链接，最后跑错编译器。
if grep -Fq 'ln -sf "$p" "/usr/local/bin/$n"' "$S"; then
  ok "无条件建 /usr/local/bin 链接"
else
  bad "没有无条件建链接"
fi
if grep -Fq 'command -v "$n" >/dev/null 2>&1 || ln -sf' "$S"; then
  bad "还在用 command -v 决定要不要建链接"
else
  ok "不再用 command -v 决定建不建"
fi

say "参数与帮助"
( "$S" --help >/dev/null 2>&1 ) || bad "--help 非零退出"
( "$S" --bogus > "$T/bogus.log" 2>&1 ) && bad "未知参数却通过了"
check "未知参数报错"                 "grep -q '未知参数' \"$T/bogus.log\""

say "su 重启的构造（静态检查）"
# Magisk 的 su 用 /system/bin/sh 执行 -c，PATH 里没有 Termux 的 bin；
# 而且此时 cwd 不保证还是原目录。两样都得钉成绝对路径。
# 这里不用 check()：它的 eval 会把 $( 再解析一遍，改为直接执行。
if grep -Fq 'command -v bash' "$S"; then ok "解释器取绝对路径"; else bad "解释器取绝对路径"; fi
if grep -Fq 'SELF=$(cd' "$S"; then ok "脚本路径钉成绝对"; else bad "脚本路径钉成绝对"; fi
if grep -Fq 'PREFIX=$(printf %q' "$S"; then ok "PREFIX 显式带过 su"; else bad "PREFIX 显式带过 su"; fi
if grep -Fq 'TERMUX__PREFIX TERMUX__HOME' "$S"; then ok "TERMUX__* 也带过 su"; else bad "TERMUX__* 也带过 su"; fi

echo
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" -eq 0 ]
