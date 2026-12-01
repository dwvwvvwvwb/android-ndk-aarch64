#!/usr/bin/env bash
# verify.sh 的离线冒烟测试：造一个"成品包"（假 aarch64 ELF），在 x86_64 上跑 --quick。
#   用法: tests/verify-smoke.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  [ok]   %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  [FAIL] %s\n' "$1"; }
check() { local name=$1; shift; if eval "$*"; then ok "$name"; else bad "$name"; fi; }
say() { printf '\n== %s\n' "$*"; }

NDK=$T/android-ndk-r28b
BIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin

say "构造成品包"
python3 - "$BIN" <<'PY'
import os, struct, sys

bin_dir = sys.argv[1]
os.makedirs(bin_dir, exist_ok=True)


def write_elf(path, machine=0xB7, extra=b"", interp=False):
    e = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
    e += struct.pack("<HHIQQQIHHHHHH", 2, machine, 1, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0)
    with open(path, "wb") as f:
        f.write(e + extra)


write_elf(os.path.join(bin_dir, "clang-19"), extra=b"clang version 19.1.7 (repack)\x00")
for t in ("clang++-19", "lld", "llvm-ar", "llvm-strip", "llvm-objcopy", "llvm-nm", "llvm-symbolizer"):
    write_elf(os.path.join(bin_dir, t))
for name, target in (("clang", "clang-19"), ("clang++", "clang++-19"),
                     ("ld.lld", "lld"), ("llvm-addr2line", "llvm-symbolizer")):
    p = os.path.join(bin_dir, name)
    if not os.path.lexists(p):
        os.symlink(target, p)
PY

printf 'Pkg.Revision = 28.1.13356709\n' >"$NDK/source.properties"
printf 'BUILD-INFO\n' >"$NDK/BUILD-INFO.txt"
mkdir -p "$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/cmake/llvm"
printf 'set(PACKAGE_VERSION "19.1.7")\n' \
  >"$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/cmake/llvm/LLVMConfigVersion.cmake"
printf '## 未包含\n  lldb\n  clangd\n' >"$NDK/MISSING-TOOLS.txt"
mkdir -p "$NDK/toolchains/llvm/prebuilt/linux-x86_64/python3/bin"
printf '#!/bin/sh\nexec python3 "$@"\n' >"$NDK/toolchains/llvm/prebuilt/linux-x86_64/python3/bin/python3"
chmod +x "$NDK/toolchains/llvm/prebuilt/linux-x86_64/python3/bin/python3"

say "x86_64 宿主上跑 --quick"
bash "$ROOT/scripts/verify.sh" "$NDK" --quick >"$T/v.log" 2>&1
RC=$?
cat "$T/v.log" | sed 's/^/    /'

check "退出码 0" test "$RC" = 0
check "识别到宿主不是 aarch64" grep -q 无法执行 "$T/v.log"
check "版本从安装元数据读出 19.1.7" grep -q 19\.1\.7 "$T/v.log"
check "静态链接检查通过" grep -q '^ok$' "$T/v.log"
check "列出了缺失工具" grep -q MISSING-TOOLS "$T/v.log"
check "提示实编要去 aarch64" grep -q 实编只能 "$T/v.log"

say "反例：动态链接的宿主工具"
python3 - "$BIN" <<'PY'
import struct, sys, os
p = os.path.join(sys.argv[1], "llvm-nm")
eh = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
# e_phoff=64, e_phentsize=56, e_phnum=1
eh += struct.pack("<HHIQQQIHHHHHH", 2, 0xB7, 1, 0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
interp = b"/lib/ld-musl-aarch64.so.1\x00"
ph = struct.pack("<IIQQQQQQ", 3, 4, 64 + 56, 64 + 56, len(interp), len(interp), 4, 0)
with open(p, "wb") as f:
    f.write(eh + ph + interp)
PY
bash "$ROOT/scripts/verify.sh" "$NDK" --quick >"$T/v2.log" 2>&1 && bad "动态链接应报错" || ok "动态链接被拦下"
check "报错指向 llvm-nm" grep -q 'llvm-nm' "$T/v2.log"

say "反例：x86_64 残留"
printf 'Pkg.Revision = 28.1.13356709\n' >"$NDK/source.properties"
python3 - "$BIN" <<'PY'
import struct, sys, os
p = os.path.join(sys.argv[1], "clang-19")
e = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
e += struct.pack("<HHIQQQIHHHHHH", 2, 0x3E, 1, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0)
with open(p, "wb") as f:
    f.write(e)
PY
bash "$ROOT/scripts/verify.sh" "$NDK" --quick >"$T/v3.log" 2>&1 && bad "x86_64 clang 应报错" || ok "x86_64 clang 被拦下"

say "无 cmake 版本文件时用 lib/clang/<major>（toolchain-only 安装）"
python3 - "$BIN" <<'PY'
import struct, sys, os

bin_dir = sys.argv[1]
for name in ("clang-19", "llvm-nm"):   # llvm-nm 在上一个反例里被改成带 INTERP
    p = os.path.join(bin_dir, name)
    e = b"\x7fELF" + bytes([2, 1, 1, 0]) + b"\x00" * 8
    e += struct.pack("<HHIQQQIHHHHHH", 2, 0xB7, 1, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0)
    with open(p, "wb") as f:
        f.write(e)
PY
rm -f "$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/cmake/llvm/LLVMConfigVersion.cmake"
mkdir -p "$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/clang/19/include"
RC=0
bash "$ROOT/scripts/verify.sh" "$NDK" --quick >"$T/v4.log" 2>&1 || RC=$?
check "退出码 0" test "$RC" = 0
check "从资源目录推出 19.x" grep -q '19\.x' "$T/v4.log"

say "完全拿不到版本时只提示、不判失败"
rm -rf "$NDK/toolchains/llvm/prebuilt/linux-x86_64/lib/clang"
RC=0
bash "$ROOT/scripts/verify.sh" "$NDK" --quick >"$T/v5.log" 2>&1 || RC=$?
check "退出码 0" test "$RC" = 0
check "明说拿不到版本" grep -q 拿不到版本串 "$T/v5.log"

printf '\n通过 %d 项，失败 %d 项\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ] || exit 1
