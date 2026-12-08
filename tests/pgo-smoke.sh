#!/usr/bin/env bash
#
# pgo.sh 的离线冒烟测试。
#
# 不需要真 clang、不需要真 LLVM 源码、不需要交叉工具链：用假的 cmake / clang /
# llvm-profdata 跑完整个阶段机，然后断言命令里带了哪些 flag、stamp 有没有按序落盘、
# 续跑会不会重复干活。
#
# 用法: tests/pgo-smoke.sh      （KEEP=1 保留临时目录）
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
[ "${KEEP:-0}" = "1" ] && { trap - EXIT; echo "临时目录: $T"; }

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }
say()  { printf '\n== %s\n' "$*"; }

say "构造假工具链"

BIN=$T/bin; mkdir -p "$BIN"
export FAKE_LOG=$T/cmake.log; : > "$FAKE_LOG"

# 假 clang / clang++：报自己是 clang 19；被要求 -o 时顺手 touch 一下；
# 跑编译时往「构建目录/profiles」写一个假 .profraw（模拟插桩运行时）。
cat > "$BIN/clang" <<'EOF'
#!/usr/bin/env bash
self=$(basename "$0")
if [ "${1:-}" = "--version" ]; then echo "clang version 19.0.0 (fake)"; exit 0; fi
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
profdir=$(cd "$(dirname "$0")/../profiles" 2>/dev/null && pwd || true)
if [ -n "$profdir" ]; then : > "$profdir/$$-$RANDOM.profraw"; fi
[ -n "$out" ] && : > "$out"
exit 0
EOF
cp "$BIN/clang" "$BIN/clang++"

# 假 gcc：测试「训练阶段必须是 clang」这条前置检查
cat > "$BIN/gcc" <<'EOF'
#!/bin/sh
echo "gcc (Ubuntu 13.2.0) 13.2.0"; exit 0
EOF

printf '#!/bin/sh\nexit 0\n' > "$BIN/llvm-tblgen-19"
printf '#!/bin/sh\nexit 0\n' > "$BIN/clang-tblgen-19"

# 假 llvm-profdata：只在 build 前的「profile 源码路径」检查里被用到。
# 本地符号（static / 匿名命名空间）的 profile 名带源码绝对路径，格式是
# 「  /abs/path.cpp;_ZN...」。默认什么都不输出，免得影响别的用例。
cat > "$BIN/llvm-profdata-19" <<'EOF'
#!/usr/bin/env bash
# 够用就行的假 profdata：
#   show --all-functions FILE  打印两条带绝对路径的本地符号（格式照真货）
#   merge --remapping-file=M -o OUT IN  复制 IN，打上 RELOCATED 标记并附上映射表
cmd=${1:-}; shift || true
case $cmd in
  show)
    f=${!#}
    root=${FAKE_PROF_ROOT:-}; root2=${FAKE_PROF_ROOT2:-}
    if grep -q RELOCATED "$f" 2>/dev/null; then
      root=${FAKE_PROF_NEW:-}; root2=${FAKE_PROF_NEW2:-}
    fi
    if [ -n "$root" ]; then
      printf '  %s/llvm/lib/Target/AArch64/Foo.cpp;_ZN12_GLOBAL__N_13fooEv:\n' "$root"
      printf '  %s/llvm/lib/Target/AArch64/Foo.cpp;_ZN12_GLOBAL__N_13barEv:\n' "$root"
    fi
    if [ -n "$root2" ]; then
      printf '  %s/builtins/cpu_model.c;_ZL9cpu_modelv:\n' "$root2"
    fi
    printf '  main:\n'
    ;;
  merge)
    out=""; map=""; skip=0; inputs=()
    for a in "$@"; do
      if [ "$skip" = 1 ]; then skip=0; out=$a; continue; fi
      case $a in
        -o) skip=1 ;;
        --remapping-file=*) map=${a#*=} ;;
        -*) ;;
        *) inputs+=("$a") ;;
      esac
    done
    [ -n "$out" ] || exit 0
    if [ ${#inputs[@]} -gt 0 ]; then cp "${inputs[0]}" "$out" 2>/dev/null || : > "$out"; fi
    echo RELOCATED >> "$out"
    [ -n "$map" ] && cat "$map" >> "$out"
    ;;
esac
exit 0
EOF

# 假 cmake：configure 时建出 bin/{clang,llvm-profdata}，--build 时按需 install
cat > "$BIN/cmake" <<'EOF'
#!/usr/bin/env bash
echo "cmake $*" >> "$FAKE_LOG"
args=("$@"); build=""; prefix=""; buildcmd=0
for i in "${!args[@]}"; do
  a=${args[$i]}
  case $a in
    -B)      build=${args[$((i + 1))]} ;;
    --build) buildcmd=1; build=${args[$((i + 1))]} ;;
    -DCMAKE_INSTALL_PREFIX=*) prefix=${a#*=} ;;
  esac
done
if [ "$buildcmd" = 1 ]; then
  [ -z "$prefix" ] && [ -f "$build/.fake-prefix" ] && prefix=$(cat "$build/.fake-prefix")
  if printf '%s' "$*" | grep -q -- '--target install'; then
    # 安全阀：prefix 为空或指向系统目录时绝不能写
    case $prefix in
      ""|/|/usr|/usr/*|/bin*|/lib*) echo "fake cmake: 拒绝写入 prefix='$prefix'" >&2; exit 1 ;;
    esac
    mkdir -p "$prefix/bin"
    printf '#!/bin/sh\necho "clang version 19.0.0 (pgo)"\n' > "$prefix/bin/clang"
    chmod +x "$prefix/bin/clang"
  fi
  exit 0
fi
[ -n "$build" ] || exit 0
mkdir -p "$build/bin" "$build/profiles"
echo -n "$prefix" > "$build/.fake-prefix"
cat > "$build/bin/llvm-profdata" <<'INNER'
#!/usr/bin/env bash
# merge -o OUT IN...
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out=$a; prev=$a; done
[ -n "$out" ] && printf 'FAKE-PROFDATA\n' > "$out"
exit 0
INNER
chmod +x "$build/bin/llvm-profdata"
cp "$(dirname "$0")/clang" "$build/bin/clang"
cp "$(dirname "$0")/clang++" "$build/bin/clang++"
chmod +x "$build/bin/"*
EOF
chmod +x "$BIN"/*

# 假 LLVM 源码：只要 pgo.sh 用来自检的那几行字符串
mkdir -p "$T/src/llvm/cmake/modules"
echo 'project(LLVM C CXX)' > "$T/src/llvm/CMakeLists.txt"
{
  echo 'set(LLVM_BUILD_INSTRUMENTED OFF CACHE STRING "Build LLVM and tools with PGO instrumentation")'
  echo 'message(FATAL_ERROR "LLVM_PROFDATA_FILE can only be specified when compiling with clang")'
} > "$T/src/llvm/cmake/modules/HandleLLVMOptions.cmake"
mkdir -p "$T/sysroot" "$T/lib/gcc/aarch64-linux-musl/11"

export PATH="$BIN:$PATH"
export LLVM_SRC=$T/src
export WORK=$T/pgo
export SYSROOT=$T/sysroot
export HOST_CC=clang HOST_CXX=clang++
export JOBS=2
# 关掉默认开启的语料探测：测试只验编排逻辑，不能因为开发机上有
# ~/Cataclysm-DDA 或 ~/toolchains 就多跑一段
export LLVM_BOOTSTRAP=0 CDDA_SRC='' ANDROID_NDK_HOME=''

say "PATH 被 Termux 抢走时的防护"
# chroot-distro 会把 $PREFIX/bin 追加进容器的 PATH，/data 又同在文件系统上，
# 于是 clang / ld.lld 可能解析到 Termux 那份。这里造一个同路径的可执行文件。
TMU=/data/data/com.termux/files/usr/bin
if mkdir -p "$TMU" 2>/dev/null && cp "$BIN/clang" "$TMU/clang" 2>/dev/null; then
  cp "$BIN/clang" "$TMU/clang++"
  if HOST_CC="$TMU/clang" HOST_CXX="$TMU/clang++" WORK=$T/pgo-tm \
       scripts/pgo.sh round > "$T/tm.log" 2>&1; then
    bad "应该拒绝 Termux 路径下的 clang"
  else
    grep -q 'Termux 自己的' "$T/tm.log" && ok "拒绝 Termux 路径下的 clang" \
      || bad "拒绝了但没说清原因: $(tail -1 "$T/tm.log")"
    grep -q '/usr/local/bin/clang' "$T/tm.log" && ok "给出建链接的修法" \
      || bad "没给出 /usr/local/bin 的修法"
  fi
  rm -rf "$TMU/clang" "$TMU/clang++"
else
  ok "跳过 Termux 路径用例（没权限造 /data/data/com.termux）"
fi

say "前置检查"
if HOST_CC=gcc HOST_CXX=gcc WORK=$T/pgo-bad scripts/pgo.sh round > "$T/bad1.log" 2>&1; then
  bad "训练阶段应该拒绝非 clang 编译器"
else
  grep -q '必须用 clang' "$T/bad1.log" && ok "训练阶段拒绝非 clang 编译器" \
    || bad "拒绝了但没说清原因: $(tail -1 "$T/bad1.log")"
fi
if WORK=$T/pgo-bad2 SYSROOT='' scripts/pgo.sh build > "$T/bad2.log" 2>&1; then
  bad "缺 SYSROOT 时应该拒绝"
else
  grep -q 'SYSROOT' "$T/bad2.log" && ok "缺 SYSROOT 时拒绝跑最终阶段" || bad "报错信息里没有 SYSROOT"
fi

say "config"
( cd "$ROOT" && scripts/pgo.sh config > "$T/config.log" 2>&1 ) || bad "config 失败"
check "config 打印生效的 SYSROOT"      "grep -qF \"$T/sysroot\" \"$T/config.log\""
check "config 打印生效的 LLVM 源码"    "grep -qF \"$T/src\" \"$T/config.log\""
check "config 标出 CDDA 被显式关掉"    "grep -q '只跑合成语料' \"$T/config.log\""

# 手机和 PC 要对 commit，config 得把它打出来（非 git 目录时安静跳过）
( cd "$T/src" && git init -q . && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m t ) 2>/dev/null
( cd "$ROOT" && scripts/pgo.sh config > "$T/config-git.log" 2>&1 ) || bad "git 仓库下 config 失败"
check "config 打印源码 commit"         "grep -qE 'commit [0-9a-f]{12}' \"$T/config-git.log\""

# 在 tag 之后又走了一个提交 = 跟着分支在漂，config 要提醒
check "在 tag 上时不提醒"              "! grep -q '不在任何 tag 上' \"$T/config-git.log\""
( cd "$T/src" && git tag vtest && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m t2 ) 2>/dev/null
( cd "$ROOT" && scripts/pgo.sh config > "$T/config-drift.log" 2>&1 ) || bad "漂移场景下 config 失败"
check "离开 tag 后提醒对账"            "grep -q '不在任何 tag 上' \"$T/config-drift.log\""

say "第 1 轮"
( cd "$ROOT" && scripts/pgo.sh round > "$T/r1.log" 2>&1 ) || { bad "round 失败"; tail -20 "$T/r1.log"; }
N1=$(wc -l < "$FAKE_LOG")
check "train-build-r1 stamp"     "[ -f \"$WORK/stamp/train-build-r1.done\" ]"
check "train-run-r1 stamp"       "[ -f \"$WORK/stamp/train-run-r1.done\" ]"
check "profdata-r1 stamp"        "[ -f \"$WORK/stamp/profdata-r1.done\" ]"
check "round-1.profdata 非空"    "[ -s \"$WORK/profdata/round-1.profdata\" ]"
check "插桩构建带了 LLVM_BUILD_INSTRUMENTED=IR" "grep -q 'LLVM_BUILD_INSTRUMENTED=IR' \"$FAKE_LOG\""
check "第 1 轮没用 LLVM_PROFDATA_FILE"          "[ \"\$(head -n \"$N1\" \"$FAKE_LOG\" | grep -c LLVM_PROFDATA_FILE)\" = 0 ]"
check "训练确实调用了插桩 clang（有 profraw）"   "ls \"$WORK\"/train-build-r1/profiles/*.profraw >/dev/null 2>&1"
# value profile 计数器：默认 8，走 -Xclang -mllvm -Xclang 三段式，且不能靠
# -DLLVM_VP_COUNTERS_PER_SITE（静态构建上游不会拼进去，设了也不生效）。
check "vp-counters 默认 8"                        "grep -q 'vp-counters-per-site=8' \"$FAKE_LOG\""
check "vp-counters 用 -Xclang 三段式传给前端"     "grep -q 'Xclang -mllvm -Xclang -vp-counters-per-site=8' \"$FAKE_LOG\""

# 训练用的插桩 clang 跑在本机，必须编进本机后端。少了它 CMake 会把
# LLVM_DEFAULT_TARGET_TRIPLE 置空，clang --version 报 Target: unknown，
# 连 host 语料都编不了。
_ht=$(case $(uname -m) in x86_64|amd64) echo X86 ;; aarch64|arm64) echo AArch64 ;; *) echo X86 ;; esac)
check "训练插桩构建含本机后端（否则 Target: unknown）" \
  "grep -q 'LLVM_TARGETS_TO_BUILD=.*$_ht' \"$FAKE_LOG\""
check "vp-counters 只在 C 和 CXX 各一处（不重复）" \
  "[ \"\$(grep -o 'vp-counters-per-site=8' \"$FAKE_LOG\" | wc -l)\" = 2 ]"
check "没有误用 LLVM_VP_COUNTERS_PER_SITE"        "[ \"\$(grep -c 'LLVM_VP_COUNTERS_PER_SITE' \"$FAKE_LOG\")\" = 0 ]"

say "第 2 轮：复用插桩 clang 再跑一遍语料"
( cd "$ROOT" && scripts/pgo.sh round --rounds 2 > "$T/r2.log" 2>&1 ) || { bad "第二轮失败"; tail -20 "$T/r2.log"; }
check "第 1 轮配置只跑了一次"                    "[ \"\$(grep -c 'cmake -G Ninja.*train-build-r1' \"$FAKE_LOG\")\" = 1 ]"
# 关键回归：clang 禁止 -fprofile-generate 与 -fprofile-instr-use 同时出现，
# 所以插桩阶段任何一轮都不能带 LLVM_PROFDATA_FILE。
check "第 2 轮没有再插桩（没有第二次 LLVM_BUILD_INSTRUMENTED）" \
  "[ \"\$(grep -c 'LLVM_BUILD_INSTRUMENTED=IR' \"$FAKE_LOG\")\" = 1 ]"
check "第 2 轮没带 LLVM_PROFDATA_FILE"           "[ \"\$(grep -c 'LLVM_PROFDATA_FILE' \"$FAKE_LOG\")\" = 0 ]"
check "第 2 轮确实重跑了训练"                    "grep -q '第 2 轮：跑训练' \"$T/r2.log\""
check "round-2.profdata 非空"                    "[ -s \"$WORK/profdata/round-2.profdata\" ]"

say "最终构建"
( cd "$ROOT" && scripts/pgo.sh build --rounds 2 > "$T/final.log" 2>&1 ) || { bad "build 失败"; tail -20 "$T/final.log"; }
grep -q 'CMAKE_SYSTEM_PROCESSOR=aarch64' "$FAKE_LOG" && ok "交叉到 aarch64" || bad "交叉到 aarch64"
# preflight 会把 HOST_CC 钉成绝对路径（容器里可能被 Termux 的 bin 抢走），
# 这里只要求最终落到 clang/clang++，不要求是裸名字。
check "编译器改为 clang（LLVM_PROFDATA_FILE 的硬要求）" "grep -qE 'CMAKE_CXX_COMPILER=([^ ]*/)?clang' \"$FAKE_LOG\""
check "指定了 target triple"                     "grep -q 'CMAKE_CXX_COMPILER_TARGET=aarch64-linux-musl' \"$FAKE_LOG\""
check "最终构建吃 round-2.profdata"              "grep -q 'LLVM_PROFDATA_FILE=.*round-2.profdata' \"$FAKE_LOG\""
check "只装 toolchain（不装 libLLVM*.a）"          "grep -q 'LLVM_INSTALL_TOOLCHAIN_ONLY=ON' \"$FAKE_LOG\""
check "有 install 产物"                          "[ -x \"$WORK/llvm-install-pgo/bin/clang\" ]"
# --gcc-toolchain 必须同时给 C 和 CXX：CMake 的 CMakeTestCCompiler 用 C 编译器
# 做第一次链接探测，只给 CXX 会报 crtbeginT.o / -lgcc 找不到，project() 直接失败。
check "C 编译器带 --gcc-toolchain"                "grep -q 'CMAKE_C_FLAGS=-g0 --gcc-toolchain=' \"$FAKE_LOG\""
check "CXX 编译器带 --gcc-toolchain"              "grep -q 'CMAKE_CXX_FLAGS=-g0 --gcc-toolchain=' \"$FAKE_LOG\""
# 宿主 shell 里的 -g 会被 CMake 吸收进 CFLAGS，最终 clang 带整套 debug_info，
# 包大一倍、运行无收益。显式 -g0 兜住；训练构建同样不能漏。
check "最终构建 C/CXX 显式 -g0（不继承环境 -g）" \
  "[ \"\$(grep -c 'CMAKE_CXX_FLAGS=-g0' \"$FAKE_LOG\")\" -ge 1 ] && \
   [ \"\$(grep -c 'CMAKE_C_FLAGS=-g0' \"$FAKE_LOG\")\" -ge 1 ]"
check "训练构建 C/CXX 也带 -g0" \
  "[ \"\$(grep -c 'CMAKE_CXX_FLAGS=-g0 -Xclang' \"$FAKE_LOG\")\" = 1 ]"
# 交叉构建时 host(x86_64) 后端不在 TARGETS 里，LLVM 会把默认 target 置空，
# 产物 clang 报 Target: unknown。两个 triple 必须显式钉住。
check "最终构建钉住 LLVM_HOST_TRIPLE"            "grep -q 'LLVM_HOST_TRIPLE=aarch64-unknown-linux-musl' \"$FAKE_LOG\""
check "最终构建钉住 LLVM_DEFAULT_TARGET_TRIPLE"  "grep -q 'LLVM_DEFAULT_TARGET_TRIPLE=aarch64-unknown-linux-musl' \"$FAKE_LOG\""
# IR PGO 的 CFG 哈希由边结构/select/间接调用/边数决定，训练与最终优化级别不一致
# 会让整个函数的计数被丢弃（hash mismatch）。训练与最终必须都是 -O3 -DNDEBUG。
check "训练与最终用同一套优化级别（-O3 -DNDEBUG 各一次）" \
  "[ \"\$(grep -c 'CMAKE_CXX_FLAGS_RELEASE=-O3 -DNDEBUG' \"$FAKE_LOG\")\" = 2 ]"
# CMake 会对「指定了但项目没用」的变量打黄字；这两个在 19.x 的 toolchain-only
# 配置里确实没人读，传了只会让人以为配置有问题。
check "不再传 CLANG_BUILD_TESTS / LLVM_ENABLE_TERMINFO" \
  "! grep -qE 'CLANG_BUILD_TESTS|LLVM_ENABLE_TERMINFO' \"$FAKE_LOG\""
check "默认不关 hash mismatch 警告"                "! grep -q 'Wno-backend-plugin' \"$T/final.log\""
check "训练与最终构建都留了日志文件"              "[ -f \"$WORK/logs/train-build.log\" ] && [ -f \"$WORK/logs/final-build.log\" ]"
# LTO 默认 Thin（对齐官方 +lto）；Full 没有 --thinlto-jobs，不能混传
check "最终构建默认 LLVM_ENABLE_LTO=Thin"          "grep -q 'LLVM_ENABLE_LTO=Thin' \"$FAKE_LOG\""
check "ThinLTO 限制链接并行（防 OOM）"             "grep -q -- '--thinlto-jobs=' \"$FAKE_LOG\""
check "训练构建不开 LTO（只有训练那次是 OFF）"    "[ \"\$(grep -c 'LLVM_ENABLE_LTO=OFF' \"$FAKE_LOG\")\" = 1 ]"

say "续跑与 dry-run"
before=$(wc -l < "$FAKE_LOG")
( cd "$ROOT" && scripts/pgo.sh build --rounds 2 >/dev/null 2>&1 ) || true
check "重跑 build 不重复干活"                    "[ \"\$(wc -l < \"$FAKE_LOG\")\" = \"$before\" ]"
( cd "$ROOT" && WORK=$T/pgo-dry scripts/pgo.sh round --dry-run >/dev/null 2>&1 )
check "--dry-run 不落 stamp"                     "[ ! -d \"$T/pgo-dry/stamp\" ]"

# VP_COUNTERS 覆盖与关闭：置空 = 不传；给数字 = 用该值
( cd "$ROOT" && WORK=$T/pgo-dry2 VP_COUNTERS='' scripts/pgo.sh round --dry-run > "$T/dry0.log" 2>&1 ) || true
check "VP_COUNTERS= 关闭 vp-counters"            "! grep -q 'vp-counters-per-site' \"$T/dry0.log\""
( cd "$ROOT" && WORK=$T/pgo-dry3 VP_COUNTERS=12 scripts/pgo.sh round --dry-run > "$T/dry12.log" 2>&1 ) || true
check "VP_COUNTERS=N 覆盖默认 8"                 "grep -q 'vp-counters-per-site=12' \"$T/dry12.log\""
( cd "$ROOT" && WORK=$T/pgo-quiet PGO_WARN_MISMATCH=0 scripts/pgo.sh build --rounds 2 --dry-run > "$T/dryq.log" 2>&1 ) || true
check "PGO_WARN_MISMATCH=0 传 -Wno-backend-plugin" "grep -q 'Wno-backend-plugin' \"$T/dryq.log\""
# 跨机训练：aarch64 上采的 profile 拷过来，build 直接吃它，不找本地 round-N
printf 'FAKE-PROFDATA\n' > "$T/ext.profdata"
( cd "$ROOT" && WORK=$T/pgo-ext PROFILE_FROM=$T/ext.profdata \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/dryext.log" 2>&1 ) || true
check "PROFILE_FROM 顶替本地 round-2.profdata"   "grep -q 'LLVM_PROFDATA_FILE=$T/ext.profdata' \"$T/dryext.log\""
check "PROFILE_FROM 时不引用 round-2.profdata"   "! grep -q 'round-2.profdata' \"$T/dryext.log\""
( cd "$ROOT" && WORK=$T/pgo-ext2 PROFILE_FROM=$T/nope.profdata \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/dryext2.log" 2>&1 ) \
  && bad "PROFILE_FROM 指向不存在的文件却成功了"
check "PROFILE_FROM 不存在时报错退出"            "grep -q 'PROFILE_FROM 指向的文件不存在' \"$T/dryext2.log\""

# 跨机器：profile 里的本地符号记着训练机的绝对路径（这台机器上没有），
# 那些计数会被 llvm-profdata 静默丢掉。默认做法是把前缀改写成 LLVM_SRC ——
# 不用 sudo、不用搬源码、不用 chmod /root。
( cd "$ROOT" && WORK=$T/pgo-reloc PROFILE_FROM=$T/ext.profdata \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project FAKE_PROF_NEW=$T/src \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/reloc.log" 2>&1 ) || true
check "源码根不存在时自动改写 profile"            "grep -q '条本地符号的前缀' \"$T/reloc.log\""
check "改写后改用 relocated 那份构建"             "grep -q \"LLVM_PROFDATA_FILE=$T/pgo-reloc/profdata/ext.relocated.profdata\" \"$T/reloc.log\""
check "映射表是「旧名 新名」两列"                 "[ \"\$(awk '{print NF}' \"$T/pgo-reloc/profdata/.remap.txt\" | sort -u)\" = 2 ]"
check "映射表里的新名指向 LLVM_SRC"               "grep -q \"$T/src/llvm/lib/\" \"$T/pgo-reloc/profdata/.remap.txt\""

# 多个缺失根：llvm-project 与 compiler-rt 分开克隆时，两个绝对路径都在 profile 里。
# 旧版一见 nbad>1 就整体放弃 —— 这是最容易「看起来跑过了、其实全丢」的地方。
( cd "$ROOT" && WORK=$T/pgo-multi PROFILE_FROM=$T/ext.profdata \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project \
    FAKE_PROF_ROOT2=/opt/trainer-rt/compiler-rt \
    FAKE_PROF_NEW=$T/src FAKE_PROF_NEW2=$T/src \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/multi.log" 2>&1 ) || true
check "多个缺失根都改写（不再整体放弃）"          "grep -q '条本地符号的前缀改写' \"$T/multi.log\""
check "两个根各自打印落点"                        "[ \"\$(grep -c '^    /' \"$T/multi.log\")\" = 2 ]"
check "多根都落一个 LLVM_SRC 时给提醒"            "grep -q '个源码根都落到' \"$T/multi.log\""
check "多根映射表仍是两列"                        "[ \"\$(awk '{print NF}' \"$T/pgo-multi/profdata/.remap.txt\" | sort -u)\" = 2 ]"
check "第二个根也进了映射表"                      "grep -q '/opt/trainer-rt/compiler-rt/builtins/cpu_model.c' \"$T/pgo-multi/profdata/.remap.txt\""
check "第二个根落到 LLVM_SRC"                     "grep -q \"$T/src/compiler-rt/builtins/cpu_model.c\" \"$T/pgo-multi/profdata/.remap.txt\""
check "多根改写后构建用 relocated"                "grep -q \"LLVM_PROFDATA_FILE=$T/pgo-multi/profdata/ext.relocated.profdata\" \"$T/multi.log\""

# 嵌套前缀：短根正好是长根的父目录时，按最长前缀匹配，别让 llvm/ 的行走短根多套一层
( cd "$ROOT" && WORK=$T/pgo-nest PROFILE_FROM=$T/ext.profdata \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project \
    FAKE_PROF_ROOT2=/nonexistent/trainer \
    FAKE_PROF_NEW=$T/src FAKE_PROF_NEW2=$T/nest \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/nest.log" 2>&1 ) || true
check "嵌套根按最长前缀匹配"                      "grep -q \"$T/src/llvm/lib/Target/AArch64/Foo.cpp\" \"$T/pgo-nest/profdata/.remap.txt\""
check "嵌套根没有多套一层 llvm-project"           "! grep -q \"$T/src/llvm-project/llvm/\" \"$T/pgo-nest/profdata/.remap.txt\""

# 每个根落点不同：PROFILE_ROOT_MAP 逐个指定，没写的仍落 LLVM_SRC
mkdir -p "$T/rt"
( cd "$ROOT" && WORK=$T/pgo-rmap PROFILE_FROM=$T/ext.profdata \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project \
    FAKE_PROF_ROOT2=/opt/trainer-rt/compiler-rt \
    FAKE_PROF_NEW=$T/src FAKE_PROF_NEW2=$T/rt \
    PROFILE_ROOT_MAP="/opt/trainer-rt=$T/rt" \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/rmap.log" 2>&1 ) || true
check "PROFILE_ROOT_MAP 单独指定某个根"           "grep -q \"$T/rt/compiler-rt/builtins/cpu_model.c\" \"$T/pgo-rmap/profdata/.remap.txt\""
check "没指定的根仍落 LLVM_SRC"                   "grep -q \"$T/src/llvm/lib/\" \"$T/pgo-rmap/profdata/.remap.txt\""
check "PROFILE_ROOT_MAP 生效时不提醒同落点"       "! grep -q '个源码根都落到' \"$T/rmap.log\""

# 换 LLVM_SRC 后不能拿旧的 relocated 顶上：文件名一样，映射却过期了
mkdir -p "$T/src2/llvm/cmake/modules"
echo 'project(LLVM C CXX)' > "$T/src2/llvm/CMakeLists.txt"
cp "$T/src/llvm/cmake/modules/HandleLLVMOptions.cmake" "$T/src2/llvm/cmake/modules/"
( cd "$ROOT" && WORK=$T/pgo-reloc PROFILE_FROM=$T/ext.profdata \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project FAKE_PROF_NEW=$T/src2 \
    LLVM_SRC=$T/src2 scripts/pgo.sh build --rounds 2 --dry-run > "$T/src2.log" 2>&1 ) || true
check "换了 LLVM_SRC 不复用旧 relocated"           "grep -q '条本地符号的前缀改写' \"$T/src2.log\""
check "映射表已指向新 LLVM_SRC"                   "grep -q \"$T/src2/llvm/lib/\" \"$T/pgo-reloc/profdata/.remap.txt\""
( cd "$ROOT" && WORK=$T/pgo-reloc PROFILE_FROM=$T/ext.profdata \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project FAKE_PROF_NEW=$T/src2 \
    LLVM_SRC=$T/src2 scripts/pgo.sh build --rounds 2 --dry-run > "$T/src2b.log" 2>&1 ) || true
check "同一套映射第二次直接复用"                   "grep -q '已改写过的 profile' \"$T/src2b.log\""
( cd "$ROOT" && WORK=$T/pgo-reloc2 PROFILE_FROM=$T/ext.profdata PGO_RELOCATE=0 \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project FAKE_PROF_NEW=$T/src \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/reloc2.log" 2>&1 ) || true
check "PGO_RELOCATE=0 只警告不改写"               "grep -q '会被静默丢弃' \"$T/reloc2.log\""
check "不改写时仍用原 profile"                    "grep -q \"LLVM_PROFDATA_FILE=$T/ext.profdata\" \"$T/reloc2.log\""
( cd "$ROOT" && WORK=$T/pgo-reloc3 PROFILE_FROM=$T/ext.profdata PGO_CHECK_PATHS=0 \
    FAKE_PROF_ROOT=/nonexistent/trainer/llvm-project FAKE_PROF_NEW=$T/src \
    scripts/pgo.sh build --rounds 2 --dry-run > "$T/reloc3.log" 2>&1 ) || true
check "PGO_CHECK_PATHS=0 完全不检查"              "! grep -q '检查 profile 里记录的源码路径' \"$T/reloc3.log\""

# 复用以前编过的 WORK 时 final-pgo 的 stamp 会让这一步直接跳过，外部 profile
# 白拷 —— 必须说出来，不然「build 一秒结束」会让人以为成功了。
( cd "$ROOT" && PROFILE_FROM=$T/ext.profdata scripts/pgo.sh build --rounds 2 \
    > "$T/skip.log" 2>&1 ) || true
check "旧 WORK 复用外部 profile 时给出提醒"        "grep -q '外部 profile 不会生效' \"$T/skip.log\""

# LTO 三档：off 要明确传 OFF（空值会被 LLVM 当成 Full）；full 没有 --thinlto-jobs
( cd "$ROOT" && WORK=$T/pgo-ltooff LTO=off scripts/pgo.sh build --rounds 2 --dry-run > "$T/dryoff.log" 2>&1 ) || true
check "LTO=off 传 OFF"                            "grep -q 'LLVM_ENABLE_LTO=OFF' \"$T/dryoff.log\""
check "LTO=off 不传 --thinlto-jobs"               "! grep -q -- '--thinlto-jobs=' \"$T/dryoff.log\""
( cd "$ROOT" && WORK=$T/pgo-ltofull LTO=full scripts/pgo.sh build --rounds 2 --dry-run > "$T/dryfull.log" 2>&1 ) || true
check "LTO=full 传 Full"                          "grep -q 'LLVM_ENABLE_LTO=Full' \"$T/dryfull.log\""
check "LTO=full 不传 --thinlto-jobs"              "! grep -q -- '--thinlto-jobs=' \"$T/dryfull.log\""
( cd "$ROOT" && WORK=$T/pgo-ltox LTO=bogus scripts/pgo.sh build --rounds 2 --dry-run > "$T/drybad.log" 2>&1 ) \
  && bad "LTO=bogus 没报错"
check "LTO 取值非法时报错"                        "grep -q 'LTO=bogus 不认识' \"$T/drybad.log\""

say "status"
( cd "$ROOT" && scripts/pgo.sh status > "$T/status.log" 2>&1 ) || true
check "status 列出了已完成阶段"                  "grep -q 'train-build-r1' \"$T/status.log\""
check "status 报出目录占用"                      "grep -q '合计占用' \"$T/status.log\""

say "prune"
check "prune 前 train-build-r1 在"               "[ -d \"$WORK/train-build-r1\" ]"
( cd "$ROOT" && scripts/pgo.sh prune > "$T/prune.log" 2>&1 ) || bad "prune 执行失败"
check "prune 删掉了 train-build-r1"              "[ ! -d \"$WORK/train-build-r1\" ]"
check "prune 保留 round-1.profdata"              "[ -s \"$WORK/profdata/round-1.profdata\" ]"
check "prune 保留最终安装目录"                   "[ -x \"$WORK/llvm-install-pgo/bin/clang\" ]"

# 自编译的 clang 不带 compiler-rt：资源目录里没有 libclang_rt.profile.a，
# 而系统装的那份在 /usr/lib/llvm-*/ 下。ensure_profile_rt 负责把两边接起来。
say "自编译 clang 的 profile runtime"
eval "$(sed -n '/^profile_rt_path() {/,/^}/p;/^ensure_profile_rt() {/,/^}/p' "$ROOT/scripts/pgo.sh")"
RES=$T/fakeres; mkdir -p "$RES/lib/clang/19/lib"
RT=$T/rt; mkdir -p "$RT"; : > "$RT/libclang_rt.profile-weird.a"
cat > "$T/fakecc" <<EOF
#!/usr/bin/env bash
res=\${FAKE_RES:-$RES}
case \${1:-} in
  -print-runtime-dir) echo "\$res" ;;
  -dumpmachine)       echo weird-unknown-linux-gnu ;;
  -print-file-name=*)
    f="\$res/lib/weird-unknown-linux-gnu/libclang_rt.profile.a"
    [ -f "\$f" ] && echo "\$f" || echo libclang_rt.profile.a ;;
esac
EOF
chmod +x "$T/fakecc"
check "开始前 -print-file-name 回裸名" '! "$T/fakecc" -print-file-name=libclang_rt.profile.a | grep -q "^/"'
check "系统里找不到时返回失败"          '! ensure_profile_rt "$T/fakecc"'
check "PROFILE_RT_DIRS 能找到并接上"     'PROFILE_RT_DIRS="$RT" ensure_profile_rt "$T/fakecc"'
check "接上后 -print-file-name 回绝对路径" '"$T/fakecc" -print-file-name=libclang_rt.profile.a | grep -q "^/"'
check "链到资源目录的 triple 子目录"     '[ -e "$RES/lib/weird-unknown-linux-gnu/libclang_rt.profile.a" ]'

printf '\n通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
