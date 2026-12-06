#!/usr/bin/env bash
# shellcheck disable=SC2034  # check() 用 eval，变量引用在字符串里，shellcheck 看不到
#
# training/cdda.sh 的离线冒烟测试：不需要 ncurses、SDL3、CDDA 真源码。
# 造一棵假的 CDDA 树（git 仓库 + Makefile），只验证参数处理、worktree 隔离、
# dry-run 输出和 pgo.sh 的接线。
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
CDDA=$ROOT/training/cdda.sh
PGO=$ROOT/scripts/pgo.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok    %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$*"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- 造假源码树 ------------------------------------------------------------
SRC=$TMP/CDDA
mkdir -p "$SRC/src" "$SRC/doc/c++"
cat > "$SRC/Makefile" <<'EOF'
CXX ?= c++
all: cataclysm
cataclysm: version prefix
	$(CXX) -c src/main.cpp -o main.o
version prefix:
	@:
EOF
printf 'int main(){return 0;}\n' > "$SRC/src/main.cpp"
printf '#define VERSION "0.H-test"\n' > "$SRC/src/version.h"
printf '# COMPILING\n' > "$SRC/doc/c++/COMPILING.md"
git -C "$SRC" init -q
git -C "$SRC" add -A
git -C "$SRC" -c user.email=t@t -c user.name=t commit -qm init

# --- 参数处理 --------------------------------------------------------------
echo "== 参数校验"
out=$("$CDDA" 2>&1); rc=$?
check "不给 --src 时报错退出" '[ "$rc" != 0 ]'
check "错误信息提到 --src" 'echo "$out" | grep -q -- "--src"'

out=$("$CDDA" --src "$TMP/nope" 2>&1); rc=$?
check "源码目录不存在时失败" '[ "$rc" != 0 ]'

mkdir -p "$TMP/notcdda"
out=$("$CDDA" --src "$TMP/notcdda" 2>&1); rc=$?
check "目录里没有 Makefile 时失败" '[ "$rc" != 0 ]'

out=$("$CDDA" --src "$SRC" --modes bogus --dry-run 2>&1); rc=$?
check "未知配置报错" '[ "$rc" != 0 ]'

# --- dry-run ---------------------------------------------------------------
echo "== dry-run"
out=$("$CDDA" --src "$SRC" --out "$TMP/out" --modes curses,tiles --dry-run 2>&1); rc=$?
check "dry-run 退出码 0" '[ "$rc" = 0 ]'
check "读到版本号" 'echo "$out" | grep -q "0.H-test"'
check "curses 档不传 TILES=0（ifdef 会误判为开）" \
  'echo "$out" | grep -q "RELEASE=1 LOCALIZE=0 CLANG=1 ASTYLE=0 TESTS=0 CC=clang" && ! echo "$out" | grep -q "TILES=0"'
check "tiles 档带 TILES=1 SOUND=1" 'echo "$out" | grep -q "TILES=1 SOUND=1"'
check "curses 和 tiles 用不同 worktree" \
  'echo "$out" | grep -q "worktree add.*out/curses" && echo "$out" | grep -q "worktree add.*out/tiles"'
check "dry-run 不真的建目录" '[ ! -d "$TMP/out/curses" ]'

# GitHub 的 ubuntu runner 预装了 NDK 并设了 ANDROID_NDK_HOME，这里必须显式清掉，
# 否则测的就不是「没有 NDK」这条路径了（CI 上就是这么挂的）。
out=$(ANDROID_NDK_HOME='' ANDROID_NDK_ROOT='' "$CDDA" --src "$SRC" --out "$TMP/out" --modes android --dry-run 2>&1)
check "没 NDK 时 android 档只警告不失败" 'echo "$out" | grep -q "跳过 android"'

mkdir -p "$TMP/ndk/toolchains/llvm/prebuilt/linux-x86_64/sysroot"
# 上游的 android 构建只有 TILES=1 SOUND=1；没有 SDL3 头时这一档会跳过。
# 造一套假 .pc，让 pkg-config 看得到（Cflags 只是 -I，dry-run 不会用到文件）。
mkdir -p "$TMP/pc" "$TMP/sdl3pre/include"
for m in sdl3 sdl3-image sdl3-ttf sdl3-mixer; do
  printf 'prefix=%s\nincludedir=${prefix}/include\n\nName: %s\nDescription: fake\nVersion: 3.4.0\nCflags: -I${includedir}\nLibs: -l%s\n' \
    "$TMP/sdl3pre" "$m" "$m" > "$TMP/pc/$m.pc"
done
out=$(PKG_CONFIG_PATH='' ANDROID_NDK_HOME=$TMP/ndk "$CDDA" --src "$SRC" --out "$TMP/ndkout" --modes android --dry-run 2>&1)
check "缺 SDL3 头时 android 档跳过并说明原因" \
  'echo "$out" | grep -q "pkg-config 找不到: sdl3" && echo "$out" | grep -q "TILES=1 SOUND=1 这一种"'

out=$(PKG_CONFIG_PATH=$TMP/pc ANDROID_NDK_HOME=$TMP/ndk "$CDDA" --src "$SRC" --out "$TMP/ndkout" --modes android --dry-run 2>&1)
check "给了有效 NDK 就编 android 档" 'echo "$out" | grep -q -- "--target=aarch64-linux-android"'
check "有 NDK 时不再提示跳过" '! echo "$out" | grep -q "跳过 android"'
# 上游 android 只有 tiles 配置：curses + __ANDROID__ 会去 include SDL3/JNI 头。
check "android 档跟上游一致用 TILES=1 SOUND=1" 'echo "$out" | grep -q "TILES=1 SOUND=1"'
# 上游 android 走 CMake，不带这套 -Werror；JNI 那几处老式转换本来就过不了。
check "android 档清空 WARNINGS/CXX_WARNINGS（不拿 -Werror 卡住）" \
  'echo "$out" | grep -q "WARNINGS= CXX_WARNINGS="'
# -fuse-ld=lld 放进 CC/CXX 会污染每个 -c 编译，CDDA 开着 -Werror，整档必挂。
check "android 档的 CC/CXX 不带 -fuse-ld" \
  '! echo "$out" | grep -qE "(CC|CXX)=\"[^\"]*fuse-ld"'
check "CC/CXX 带 -Wno-unused-command-line-argument" 'echo "$out" | grep -q -- "-Wno-unused-command-line-argument"'
# 默认目标 all 会连 style-json / zzip 一起编：它们是「在本机跑」的小工具，
# 用交叉 clang 编出来是 android 二进制，执行时必然报 cannot locate symbol。
check "android 档只要 cataclysm-tiles，不编 all 的宿主工具" \
  'echo "$out" | grep -q -- "-k cataclysm-tiles " && ! echo "$out" | grep -q -- "-k all"'
check "android 档关掉 json 风格检查（LINTJSON=0）" 'echo "$out" | grep -q "LINTJSON=0"'

# --- android runtime 接线 ---------------------------------------------------
# clang 19 按 <资源目录>/lib/<归一化 triple>/ 找 builtins 与 libunwind，名字还去掉了
# -<arch>-android 后缀。这里用假 clang + 假 NDK 验 link_android_runtimes 的接线。
echo "== android runtime 接线"
say(){ :; }
warn(){ printf 'WARN %s\n' "$*" >&2; }
eval "$(sed -n '/^link_android_runtimes() {/,/^}/p' "$CDDA")"
FRES=$TMP/fakeres; mkdir -p "$FRES"
cat > "$TMP/fcc" <<EOF
#!/usr/bin/env bash
case "\$1" in
  -print-resource-dir) echo "$FRES" ;;
  --target=*) echo aarch64-unknown-linux-android24 ;;
esac
EOF
chmod +x "$TMP/fcc"
FNDK=$TMP/fndk/toolchains/llvm/prebuilt/linux-x86_64/lib/clang/19
mkdir -p "$FNDK/lib/linux/aarch64"
: > "$FNDK/lib/linux/libclang_rt.builtins-aarch64-android.a"
: > "$FNDK/lib/linux/aarch64/libunwind.a"
check "link_android_runtimes 成功" 'link_android_runtimes "$TMP/fcc" aarch64-linux-android24 "$TMP/fndk"'
FSY=$FRES/lib/aarch64-unknown-linux-android24
check "builtins 链到归一化 triple 目录" '[ -f "$FSY/libclang_rt.builtins.a" ]'
check "libunwind 也链上了" '[ -f "$FSY/libunwind.a" ]'
check "只有 sysroot 时给出说明并失败" '! link_android_runtimes "$TMP/fcc" aarch64-linux-android24 "$TMP/nort" 2>/dev/null'

# --- 真建 worktree ---------------------------------------------------------
echo "== worktree 隔离"
out=$("$CDDA" --src "$SRC" --out "$TMP/out" --modes curses --jobs 1 2>&1)
check "worktree 建出来了" '[ -d "$TMP/out/curses/src" ]'
check "worktree 里有标记文件" '[ -f "$TMP/out/curses/.cdda-ready" ]'
check "原仓库多了这条 worktree" 'git -C "$SRC" worktree list | grep -q "out/curses"'
check "构建日志落在 out 下" '[ -f "$TMP/out/curses.log" ]'

# --- pgo.sh 接线 -----------------------------------------------------------
echo "== pgo.sh 接线"
mkdir -p "$TMP/llvm/llvm/cmake/modules"
touch "$TMP/llvm/llvm/CMakeLists.txt"
cat > "$TMP/llvm/llvm/cmake/modules/HandleLLVMOptions.cmake" <<'EOF'
set(LLVM_BUILD_INSTRUMENTED)
"LLVM_PROFDATA_FILE can only be specified when compiling with clang"
EOF

out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work CDDA_SRC=$SRC CDDA_MODES=curses \
      "$PGO" round --rounds 1 --with-llvm-bootstrap --dry-run 2>&1); rc=$?
check "pgo round --dry-run 退出码 0" '[ "$rc" = 0 ]'
check "profile 指到 profiles/%m" 'echo "$out" | grep -q "profiles/%m.profraw"'
check "调用了 cdda.sh" 'echo "$out" | grep -q "cdda.sh --src"'
check "调用了 llvm-bootstrap.sh" 'echo "$out" | grep -q "llvm-bootstrap.sh"'
# 自举编哪些后端决定执行插桩 clang 的哪部分后端代码，必须跟最终产物一致
# （外加本机后端，否则 LLVM 的 CMake 会把 LLVM_DEFAULT_TARGET_TRIPLE 置空）。
_ht=$(case $(uname -m) in x86_64|amd64) echo X86 ;; aarch64|arm64) echo AArch64 ;; *) echo X86 ;; esac)
check "自举后端含本机后端" 'echo "$out" | grep -q "后端 .*$_ht"'
out_t=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work TARGETS='AArch64;ARM' \
        "$PGO" round --rounds 1 --with-llvm-bootstrap --dry-run 2>&1)
check "自举后端跟随 TARGETS（不是写死 X86;AArch64）" \
  'echo "$out_t" | grep -q "后端 AArch64;ARM;$_ht"'
check "CDDA 用独立轮次目录" 'echo "$out" | grep -q "cdda-r1"'

_o=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work CDDA_SRC=$TMP/nope "$PGO" round --dry-run 2>&1); rc=$?
check "CDDA_SRC 无效时前置检查就失败" '[ "$rc" != 0 ]'

# --- append 增量 -----------------------------------------------------------
echo "== append 增量"
out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work2 "$PGO" append --dry-run 2>&1); rc=$?
check "没有插桩 clang 时 append 报错" '[ "$rc" != 0 ]'
check "报错提示去跑 round" 'echo "$out" | grep -q "round"'

# 造一个可执行的假插桩 clang，模拟「上一轮构建还在」
mkdir -p "$TMP/work2/train-build-r1/bin"
printf '#!/bin/sh
echo "clang version 19.0.0"
' > "$TMP/work2/train-build-r1/bin/clang"
printf '#!/bin/sh
echo "clang version 19.0.0"
' > "$TMP/work2/train-build-r1/bin/clang++"
chmod +x "$TMP/work2/train-build-r1/bin/clang" "$TMP/work2/train-build-r1/bin/clang++"
out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work2 CDDA_SRC=$SRC CDDA_MODES=curses \
      "$PGO" append --dry-run 2>&1); rc=$?
check "append 选中第 1 轮" 'echo "$out" | grep -q "第 1 轮"'
check "dry-run 不报错" '[ "$rc" = 0 ]'
check "append 不清空 profiles（无 rm 提示）" '! echo "$out" | grep -q "rm -rf.*profiles"'

out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work2 CDDA_SRC=$SRC CDDA_MODES=curses \
      "$PGO" append --only cdda --dry-run 2>&1); rc=$?
check "--only 不碰合成语料" '! echo "$out" | grep -q "training/corpus.sh"'
check "--only 仍跑 CDDA" 'echo "$out" | grep -q "training/cdda.sh"'
check "--only 退出码 0" '[ "$rc" = 0 ]'

# --- 收尾统计口径 -----------------------------------------------------------
# profile 写在 LLVM_PROFILE_FILE 指向的目录，不在 --out 里。以前脚本数的是
# --out 下的 profraw，永远报「0 个 profraw」，看着像训练白跑。
echo "== profraw 统计口径"
if command -v clang++ >/dev/null 2>&1; then
  _pf=$TMP/pfdir; mkdir -p "$_pf"; printf 'x' > "$_pf/x.profraw"
  out=$(LLVM_PROFILE_FILE="$_pf/%m.profraw" JOBS=2 CLANG=clang CLANGXX=clang++ \
        "$CDDA" --src "$SRC" --out "$TMP/outstat" --modes curses 2>&1); rc=$?
  check "真跑一次 curses 成功" '[ "$rc" = 0 ]'
  check "统计指向真实 profile 目录" 'echo "$out" | grep -q "$_pf"'
  check "不再谎报「0 个 profraw」" '! echo "$out" | grep -q "0 个 profraw"'
  check "报告了 profraw 个数" 'echo "$out" | grep -q "1 个 profraw"'
  check "tiles 前置检查包含 glslangValidator" 'grep -q glslangValidator "$CDDA"'
else
  echo "  skip  没装 clang++，跳过统计口径真跑"
fi

echo
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" -eq 0 ]
