#!/usr/bin/env bash
#
# makedk.sh 的离线冒烟测试。
#
# 不需要真的 NDK，也不需要真的 LLVM：用几十字节的假 ELF 头拼出一个“官方骨架”
# 和一个“LLVM 安装目录”，跑一遍 makedk.sh，然后逐条断言产物形态对不对。
# 秒级完成，CI 里可跑。
#
# 用法: tests/makedk-smoke.sh   （KEEP=1 保留临时目录，便于看产物）
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
[ "${KEEP:-0}" = "1" ] && { trap - EXIT; echo "临时目录: $WORK"; }

NDK=$WORK/ndk
LLVM=$WORK/llvm
OUT=$WORK/out/android-ndk-r28b

PASS=0; FAIL=0
ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

say() { printf '\n== %s\n' "$*"; }

say "构造假 NDK 骨架与假 LLVM 安装目录"

python3 - "$WORK" <<'PY'
import os, struct, sys, stat

work = sys.argv[1]
ndk = os.path.join(work, "ndk")
llvm = os.path.join(work, "llvm")

def elf(path, machine):
    # 极简 ELF64 头：e_ident(16) + e_type(2) + e_machine(2) + e_version(4) + 其余清零
    hdr = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
    hdr += struct.pack("<HHI", 2, machine, 1)
    hdr += b"\x00" * (64 - len(hdr))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(hdr)
    os.chmod(path, 0o755)

def text(path, body, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(body)
    os.chmod(path, mode)

def script(path, body):
    text(path, body, 0o755)

X86, ARM = 0x3E, 0xB7
PRE = os.path.join(ndk, "toolchains/llvm/prebuilt/linux-x86_64")

text(os.path.join(ndk, "source.properties"), "Pkg.Desc = Android NDK\nPkg.Revision = 28.1.13356709\n")

# --- 官方骨架：toolchains/llvm/prebuilt/linux-x86_64 ---
for name in ("clang", "lld", "llvm-strip", "llvm-objcopy", "llvm-ar", "llvm-nm", "yasm", "clangd", "lldb"):
    elf(os.path.join(PRE, "bin", name), X86)
os.symlink("clang", os.path.join(PRE, "bin", "clang++"))
os.symlink("clang", os.path.join(PRE, "bin", "clang-19"))
os.symlink("lld",   os.path.join(PRE, "bin", "ld.lld"))
os.symlink("no-such-target", os.path.join(PRE, "bin", "dangling-link"))  # 应被 -xtype l 清掉
script(os.path.join(PRE, "bin", "aarch64-linux-android29-clang"),
       '#!/bin/sh\nexec "$(dirname "$0")/clang" --target=aarch64-linux-android29 "$@"\n')
script(os.path.join(PRE, "bin", "clang-tidy.sh"), '#!/bin/sh\nexec "$(dirname "$0")/clang-tidy" "$@"\n')

elf(os.path.join(PRE, "lib", "libLLVM.so"), X86)      # 宿主运行库，应删
elf(os.path.join(PRE, "lib", "libc++.so"), X86)       # 宿主运行库，应删
text(os.path.join(PRE, "lib/clang/19/lib/linux/libclang_rt.builtins-aarch64-android.a"), "!<arch>\n")
elf(os.path.join(PRE, "python3/bin/python3"), X86)    # 应被 shim 替掉

# 目标侧内容：x86_64-linux-android 的 libc.so 必须原样保留
elf(os.path.join(PRE, "sysroot/usr/lib/x86_64-linux-android/libc.so"), X86)

# --- 外层宿主目录 ---
for name in ("make", "yasm", "vsyasm", "ytasm"):
    elf(os.path.join(ndk, "prebuilt/linux-x86_64/bin", name), X86)
script(os.path.join(ndk, "prebuilt/linux-x86_64/bin", "ndk-stack"),
       '#!/usr/bin/env bash\nexec python3 "$(dirname "$0")/ndkstack.pyz" "$@"\n')
text(os.path.join(ndk, "prebuilt/linux-x86_64/bin", "ndkstack.pyz"), "fake zipapp\n")

for name in ("glslc", "spirv-opt", "spirv-dis"):
    elf(os.path.join(ndk, "shader-tools/linux-x86_64", name), X86)
os.symlink("glslc", os.path.join(ndk, "shader-tools/linux-x86_64", "glslc-link"))

# --- 会被打补丁的官方脚本 ---
text(os.path.join(ndk, "build/tools/ndk_bin_common.sh"), """HOST_ARCH=$(uname -m)
case $HOST_ARCH in
  arm64) HOST_ARCH=arm64;;
  i?86) HOST_ARCH=x86;;
  x86_64|amd64) HOST_ARCH=x86_64;;
esac
HOST_TAG=$HOST_OS-$HOST_ARCH
""")
text(os.path.join(ndk, "build/ndk-build"), 'PROGDIR=$(dirname "$0")\n. "$PROGDIR/../build/tools/ndk_bin_common.sh"\n')
text(os.path.join(ndk, "build/cmake/android.toolchain.cmake"),
     'if(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux)\n  set(ANDROID_HOST_TAG linux-x86_64)\nendif()\n')
text(os.path.join(ndk, "build/cmake/android-legacy.toolchain.cmake"),
     'if("${CMAKE_HOST_SYSTEM_NAME}" STREQUAL "Linux")\n  set(ANDROID_HOST_TAG linux-x86_64)\nendif()\n')

# --- 假 LLVM 安装目录（全 aarch64）---
for name in ("clang", "lld", "llvm-objcopy", "llvm-ar", "llvm-nm", "opt", "llvm-tblgen"):
    elf(os.path.join(llvm, "bin", name), ARM)
os.symlink("clang", os.path.join(llvm, "bin", "clang++"))
# 故意不给 llvm-strip / ld.lld / wasm-ld，测试 makedk 会不会补齐
text(os.path.join(llvm, "lib/clang/19/include/stddef.h"), "/* fake */\n")
PY

say "跑 makedk.sh（PACKAGE=0，不打 tar）"
# 假 strip：假 ELF 只有 64 字节头，真 strip 会拒绝。这里只验证「对谁调用、
# 跳过谁」——真 strip 的行为在真机上才有意义。
cat > "$WORK/fakestrip" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$STRIP_LOG"
exit 0
EOF
chmod +x "$WORK/fakestrip"
export STRIP="$WORK/fakestrip" STRIP_LOG="$WORK/strip.log"
: > "$STRIP_LOG"
( cd "$ROOT" && PACKAGE=0 LLVM_COMMIT=c77a450 \
    PROFILE=llvm-profdata-r28b-c77a450.profdata PGO_TRAIN_HOST=aarch64/Termux \
    scripts/makedk.sh "$NDK" "$LLVM" "$OUT" > "$WORK/log.txt" 2>&1 ) \
  && ok "makedk.sh 退出码 0" || { bad "makedk.sh 失败"; tail -40 "$WORK/log.txt"; exit 1; }

PREB=$OUT/toolchains/llvm/prebuilt/linux-x86_64
is_elf() { [ "$(head -c4 "$1" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; }
machine() { od -An -tx1 -j18 -N2 "$1" 2>/dev/null | tr -d ' \n'; }

say "替换结果"
check "bin/clang 是 aarch64 ELF"        "[ -f \"$PREB/bin/clang\" ] && [ \"\$(machine \"$PREB/bin/clang\")\" = b700 ]"
check "bin/clang++ 仍可用（链接没断）"  "[ -e \"$PREB/bin/clang++\" ]"
check "bin/clang-19 已补齐"             "[ -e \"$PREB/bin/clang-19\" ]"
check "bin/clang++-19 已补齐"           "[ -e \"$PREB/bin/clang++-19\" ]"
check "bin/llvm-strip -> llvm-objcopy"  "[ -L \"$PREB/bin/llvm-strip\" ]"
check "bin/ld.lld -> lld"               "[ -L \"$PREB/bin/ld.lld\" ]"
check "bin/wasm-ld -> lld"              "[ -L \"$PREB/bin/wasm-ld\" ]"
check "官方 bash 包装脚本保留"          "[ -x \"$PREB/bin/aarch64-linux-android29-clang\" ]"
check "clang-tidy.sh 残留已清掉"        "[ ! -e \"$PREB/bin/clang-tidy.sh\" ]"
check "clangd / lldb 已移除"            "[ ! -e \"$PREB/bin/clangd\" ] && [ ! -e \"$PREB/bin/lldb\" ]"
check "悬空链接已清掉"                  "[ ! -e \"$PREB/bin/dangling-link\" ] && [ ! -L \"$PREB/bin/dangling-link\" ]"
check "opt / llvm-tblgen 已剔除"        "[ ! -e \"$PREB/bin/opt\" ] && [ ! -e \"$PREB/bin/llvm-tblgen\" ]"

say "lib 与目标侧内容"
check "lib/libLLVM.so 已删"             "[ ! -e \"$PREB/lib/libLLVM.so\" ]"
check "lib/libc++.so 已删"              "[ ! -e \"$PREB/lib/libc++.so\" ]"

say "strip"
check "aarch64 宿主工具被 strip"        "grep -q 'bin/clang' \"$STRIP_LOG\""
check "符号链接不 strip（clang++）"     "! grep -q 'bin/clang++$' \"$STRIP_LOG\""
check "非 ELF 不 strip（目标侧 .a）"    "! grep -q 'libclang_rt' \"$STRIP_LOG\""
check "sysroot 里的目标 ELF 不 strip"   "! grep -q 'sysroot' \"$STRIP_LOG\""
check "lib/clang 资源目录保留"          "[ -d \"$PREB/lib/clang/19\" ]"
check "builtins .a 保留"                "[ -f \"$PREB/lib/clang/19/lib/linux/libclang_rt.builtins-aarch64-android.a\" ]"
check "sysroot 里的 x86_64 目标库未误删" "[ -f \"$PREB/sysroot/usr/lib/x86_64-linux-android/libc.so\" ]"

say "strip 工具选择：包内 llvm-strip 在 x86_64 上跑不起来"
# 真机上就是这样：PREB/bin/llvm-strip 是 aarch64 ELF，有执行位、exec 直接 ENOEXEC。
# 只看 [ -x ] 会选中它，然后所有 strip 静默失败 —— 包就这么带着 debug_info 出去了。
cp -a "$NDK" "$WORK/ndk2"
BADSTRIP=$WORK/ndk2/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip
printf '#!/bin/sh\nexit 126\n' > "$BADSTRIP"; chmod +x "$BADSTRIP"
( cd "$ROOT" && env -u STRIP PACKAGE=0 scripts/makedk.sh "$WORK/ndk2" "$LLVM" "$WORK/out2" \
    > "$WORK/log3.txt" 2>&1 ) || true
check "没有选中包内那个 llvm-strip"     "! grep -q 'linux-x86_64/bin/llvm-strip）' \"$WORK/log3.txt\""
check "strip 行打印了实际用的工具"      "grep -q 'strip [0-9]* 个 aarch64 ELF（' \"$WORK/log3.txt\""

say "宿主识别"
check "linux-aarch64 软链存在"          "[ -L \"$OUT/toolchains/llvm/prebuilt/linux-aarch64\" ]"
check "python3 是转发 shim"             "grep -q 'exec python3' \"$PREB/python3/bin/python3\""
check "ndk_bin_common.sh 有 aarch64 分支" "grep -q 'aarch64) HOST_ARCH=aarch64' \"$OUT/build/tools/ndk_bin_common.sh\""
check "android.toolchain.cmake 已打 Termux 补丁" "grep -q 'MATCHES \"Linux|Android\"' \"$OUT/build/cmake/android.toolchain.cmake\""
check "legacy 工具链也打了补丁"          "grep -q 'MATCHES \"Linux|Android\"' \"$OUT/build/cmake/android-legacy.toolchain.cmake\""

say "外层宿主目录"
check "prebuilt 的 make 已删（回退系统 make）" "[ ! -e \"$OUT/prebuilt/linux-x86_64/bin/make\" ]"
check "prebuilt 的 yasm 已删"            "[ ! -e \"$OUT/prebuilt/linux-x86_64/bin/yasm\" ]"
check "ndk-stack 脚本保留"               "[ -x \"$OUT/prebuilt/linux-x86_64/bin/ndk-stack\" ]"
check "ndkstack.pyz 保留"                "[ -f \"$OUT/prebuilt/linux-x86_64/bin/ndkstack.pyz\" ]"
check "glslc 已删"                       "[ ! -e \"$OUT/shader-tools/linux-x86_64/glslc\" ]"
check "shader-tools 里没有 x86_64 ELF"   "! find \"$OUT/shader-tools\" -type f -exec sh -c 'head -c4 \"\$1\" | od -An -tx1 | grep -q \"7f 45 4c 46\"' _ {} \\; | grep -q ."

say "随包元信息"
check "MISSING-TOOLS.txt 生成"           "[ -f \"$OUT/MISSING-TOOLS.txt\" ]"
check "清单里点名了 make"                "grep -q 'make' \"$OUT/MISSING-TOOLS.txt\""
check "清单里点名了 glslc"               "grep -q 'glslc' \"$OUT/MISSING-TOOLS.txt\""
check "BUILD-INFO.txt 生成"              "[ -f \"$OUT/BUILD-INFO.txt\" ]"
check "BUILD-INFO 里含 Pkg.Revision"     "grep -q '28.1.13356709' \"$OUT/BUILD-INFO.txt\""
check "BUILD-INFO 记录 LLVM commit"      "grep -q 'LLVM commit: c77a450' \"$OUT/BUILD-INFO.txt\""
check "BUILD-INFO 标记这是 PGO 构建"     "grep -q '^PGO: 是（IR PGO）' \"$OUT/BUILD-INFO.txt\""
check "BUILD-INFO 记录 profile 来源"     "grep -q 'PGO profile: llvm-profdata-r28b-c77a450.profdata' \"$OUT/BUILD-INFO.txt\""
check "BUILD-INFO 记录训练宿主"          "grep -q 'PGO 训练宿主: aarch64/Termux' \"$OUT/BUILD-INFO.txt\""

say "输出目录保护"
check "拒绝把输出目录设为 /"             "! ( cd \"$ROOT\" && PACKAGE=0 scripts/makedk.sh \"$NDK\" \"$LLVM\" / >/dev/null 2>&1 )"
check "拒绝输出目录等于输入 NDK"          "! ( cd \"$ROOT\" && PACKAGE=0 scripts/makedk.sh \"$NDK\" \"$LLVM\" \"$NDK\" >/dev/null 2>&1 )"
check "拒绝输出目录落在输入 NDK 里面"     "! ( cd \"$ROOT\" && PACKAGE=0 scripts/makedk.sh \"$NDK\" \"$LLVM\" \"$NDK/out\" >/dev/null 2>&1 )"
# 回归：曾经写成 case /\|\"\$HOME\"\|\"\$HOME\"/*)，把正常用法（输出到 ~/.../out/）也拒了
check "允许输出到 \$HOME 子目录"          "( cd \"$ROOT\" && PACKAGE=0 scripts/makedk.sh \"$NDK\" \"$LLVM\" \"$HOME/.makedk-smoke-out\" >/dev/null 2>&1 ); rc=\$?; [ \$rc = 0 ] && grep -q '^PGO: 未声明' \"\$HOME/.makedk-smoke-out/BUILD-INFO.txt\"; rm -rf \"\$HOME/.makedk-smoke-out\""
check "拒绝把输出目录设为 \$HOME"          "! ( cd \"$ROOT\" && PACKAGE=0 scripts/makedk.sh \"$NDK\" \"$LLVM\" \"\$HOME\" >/dev/null 2>&1 )"

say "可重入：同一个输出目录再跑一次"
( cd "$ROOT" && PACKAGE=0 scripts/makedk.sh "$NDK" "$LLVM" "$OUT" > "$WORK/log2.txt" 2>&1 ) \
  && ok "第二次运行也成功" || { bad "第二次运行失败"; tail -20 "$WORK/log2.txt"; }
check "重跑后补丁没有重复插入"            "[ \"\$(grep -c 'aarch64) HOST_ARCH=aarch64' \"$OUT/build/tools/ndk_bin_common.sh\")\" = 1 ]"

printf '\n通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
