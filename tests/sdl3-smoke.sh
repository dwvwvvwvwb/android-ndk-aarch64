#!/usr/bin/env bash
# shellcheck disable=SC2034  # check() 用 eval，变量引用在字符串里，shellcheck 看不到
#
# training/sdl3.sh 的离线冒烟测试：不需要真的 SDL3 源码，也不联网。
# 造一棵最小的假 SDL3 树（CMakeLists + include/SDL3/SDL.h），验证参数处理、
# dry-run 输出、真编真装，以及 pgo.sh 的接线。
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SDL3=$ROOT/training/sdl3.sh
PGO=$ROOT/scripts/pgo.sh
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok    %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL  %s\n' "$*"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- 假源码树 --------------------------------------------------------------
SRC=$TMP/SDL
mkdir -p "$SRC/include/SDL3" "$SRC/src"
printf '#define SDL_MAJOR_VERSION 3\n' > "$SRC/include/SDL3/SDL.h"
printf 'int sdl_fake(void){return 0;}\n' > "$SRC/src/fake.c"

# 同级的 SDL_mixer：验证自动探测（CDDA 的 SOUND=1 走 sdl3-mixer.pc）
MIX=$TMP/SDL_mixer
mkdir -p "$MIX/src"
printf 'int mix_fake(void){return 0;}\n' > "$MIX/src/fake.c"
cat > "$MIX/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.16)
project(fakeMixer LANGUAGES C)
add_library(SDL3_mixer STATIC src/fake.c)
install(TARGETS SDL3_mixer ARCHIVE DESTINATION lib)
EOF
cat > "$SRC/CMakeLists.txt" <<'EOF'
cmake_minimum_required(VERSION 3.16)
project(fakeSDL LANGUAGES C)
add_library(SDL3 STATIC src/fake.c)
target_include_directories(SDL3 PUBLIC include)
install(TARGETS SDL3 ARCHIVE DESTINATION lib)
install(FILES include/SDL3/SDL.h DESTINATION include/SDL3)
EOF

# --- 参数处理 --------------------------------------------------------------
echo "== 参数校验"
out=$("$SDL3" 2>&1); rc=$?
check "不给 --src 时报错退出" '[ "$rc" != 0 ]'
check "错误信息提到 --src" 'echo "$out" | grep -q -- "--src"'

out=$("$SDL3" --src "$TMP/nope" 2>&1); rc=$?
check "源码目录不存在时失败" '[ "$rc" != 0 ]'

mkdir -p "$TMP/notsdl"
out=$("$SDL3" --src "$TMP/notsdl" 2>&1); rc=$?
check "目录里没有 SDL3 头文件时失败" '[ "$rc" != 0 ]'

out=$("$SDL3" --src "$SRC" --target bogus --dry-run 2>&1); rc=$?
check "未知 target 报错" '[ "$rc" != 0 ]'

out=$(ANDROID_NDK_HOME='' ANDROID_NDK_ROOT='' "$SDL3" --src "$SRC" --target android --dry-run 2>&1); rc=$?
check "android 目标没 NDK 时报错" '[ "$rc" != 0 ]'

# --- dry-run ---------------------------------------------------------------
echo "== dry-run"
out=$(SDL3_OUT="$TMP/out" "$SDL3" --src "$SRC" --prefix "$TMP/p" --dry-run 2>&1); rc=$?
check "host dry-run 退出码 0" '[ "$rc" = 0 ]'
check "关了 X11/Wayland（训练只要 dummy 后端）" \
  'echo "$out" | grep -q -- "-DSDL_X11=OFF" && echo "$out" | grep -q -- "-DSDL_WAYLAND=OFF"'
check "带 SDL_UNIX_CONSOLE_BUILD（3.4 起强制要 X11/Wayland，这是放行开关）" \
  'echo "$out" | grep -q -- "-DSDL_UNIX_CONSOLE_BUILD=ON"'
check "装了 CONSOLE_BUILD 就不再强制图形后端" 'echo "$out" | grep -q "cmake --install"'
check "dry-run 不真的建目录" '[ ! -d "$TMP/out/sdl3" ]'
check "默认会带上 SDL3_mixer（SOUND=1 要用）" 'echo "$out" | grep -q "编 sdl3_mixer"'
check "mixer 走 SDLMIXER_* 选项" 'echo "$out" | grep -q -- "-DSDLMIXER_INSTALL=ON"'

mkdir -p "$TMP/ndk/toolchains/llvm/prebuilt/linux-x86_64/sysroot"
out=$(ANDROID_NDK_HOME=$TMP/ndk SDL3_OUT="$TMP/out" \
      "$SDL3" --src "$SRC" --target android --dry-run 2>&1); rc=$?
check "android dry-run 退出码 0" '[ "$rc" = 0 ]'
check "android 用 aarch64 目标三元组" 'echo "$out" | grep -q -- "aarch64-linux-android"'
check "android 默认只编 SDL3 本体（不拉 image/ttf）" '! echo "$out" | grep -q "sdl3_image"'

# 官方骨架的 host 工具是 x86_64，在 aarch64 上执行不了。名字对不代表能跑，
# 所以脚本会真跑一次 --version；跑不了就跳过 android 那份，而不是让 CMake 炸。
echo "== NDK 里的 clang 跑不了时跳过"
BAD=$TMP/ndk-bad
mkdir -p "$BAD/toolchains/llvm/prebuilt/linux-x86_64/sysroot" \
         "$BAD/toolchains/llvm/prebuilt/linux-x86_64/bin"
printf 'not an ELF for this machine\n' > "$BAD/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
chmod +x "$BAD/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
out=$(ANDROID_NDK_HOME=$BAD SDL3_OUT="$TMP/out-bad" \
      "$SDL3" --src "$SRC" --target android --out "$TMP/out-bad" --prefix "$TMP/out-bad/p" 2>&1); rc=$?
check "跑不了就跳过，不报错" '[ "$rc" = 0 ]'
check "说清楚为什么跳过" 'echo "$out" | grep -q "跳过 android SDL3"'
check "提示要先 makedk" 'echo "$out" | grep -q "makedk"'
check "没真的建构建目录" '[ ! -d "$TMP/out-bad/sdl3" ]'

# --- 真编真装 --------------------------------------------------------------
echo "== 真编真装"
if command -v cmake >/dev/null 2>&1 && command -v ninja >/dev/null 2>&1; then
  out=$(SDL3_OUT="$TMP/real" "$SDL3" --src "$SRC" --libs sdl3,sdl3_mixer \
        --prefix "$TMP/real/pfx" --jobs 2 2>&1); rc=$?
  check "编过并安装成功" '[ "$rc" = 0 ]'
  check "静态库装到位" '[ -f "$TMP/real/pfx/lib/libSDL3.a" ]'
  check "头文件装到位" '[ -f "$TMP/real/pfx/include/SDL3/SDL.h" ]'
  check "多库模式下 mixer 也编了" '[ -f "$TMP/real/pfx/lib/libSDL3_mixer.a" ]'
else
  echo "  skip  没装 cmake/ninja，跳过真编"
fi

# --- pgo.sh 接线 -----------------------------------------------------------
echo "== pgo.sh 接线"
mkdir -p "$TMP/llvm/llvm/cmake/modules"
touch "$TMP/llvm/llvm/CMakeLists.txt"
cat > "$TMP/llvm/llvm/cmake/modules/HandleLLVMOptions.cmake" <<'EOF'
set(LLVM_BUILD_INSTRUMENTED)
"LLVM_PROFDATA_FILE can only be specified when compiling with clang"
EOF
# 假 CDDA（tiles 档才触发 SDL3）
CDDA=$TMP/CDDA
mkdir -p "$CDDA/src"
printf 'int main(){return 0;}\n' > "$CDDA/src/main.cpp"
printf 'all:\n\t@true\n' > "$CDDA/Makefile"

out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work CDDA_SRC=$CDDA CDDA_MODES=tiles \
      SDL3_SRC=$SRC "$PGO" round --rounds 1 --dry-run 2>&1); rc=$?
check "pgo round --dry-run 退出码 0" '[ "$rc" = 0 ]'
check "tiles 档会调 sdl3.sh" 'echo "$out" | grep -q "sdl3.sh --src"'
check "SDL3 用独立轮次目录" 'echo "$out" | grep -q "sdl3-r1"'
check "训练说明里标出含 SDL3" 'echo "$out" | grep -q "含 SDL3"'

out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work CDDA_SRC=$CDDA CDDA_MODES=curses \
      SDL3_SRC=$SRC "$PGO" round --rounds 1 --dry-run 2>&1)
check "只要 curses 时不编 SDL3" '! echo "$out" | grep -q "sdl3.sh --src"'

out=$(LLVM_SRC=$TMP/llvm WORK=$TMP/work CDDA_SRC=$CDDA CDDA_MODES=tiles \
      SDL3_SRC=$TMP/nope "$PGO" round --rounds 1 --dry-run 2>&1); rc=$?
check "SDL3_SRC 无效时前置检查就失败" '[ "$rc" != 0 ]'

echo
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" -eq 0 ]
