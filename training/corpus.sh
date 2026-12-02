#!/usr/bin/env bash
#
# 默认训练 workload：合成一批模板/STL/诊断密集的 C++，用插桩 clang 编一遍。
#
# 目标不是"编出有用的东西"，而是让 clang 的热路径（词法、模板实例化、
# 重载决议、诊断格式化、代码生成）都跑起来。想要更贴自己的场景，把
# TRAIN 换成自己的脚本即可（见 training/README.md）。
#
# 由 pgo.sh 调用，环境里已有: CLANG / CLANGXX / JOBS / LLVM_SRC
set -euo pipefail

: "${CLANGXX:?需要 CLANGXX（插桩过的 clang++）}"
JOBS=${JOBS:-4}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

say()  { printf '[train] %s\n' "$*"; }
warn() { printf '[train] 警告: %s\n' "$*" >&2; }

# --- 生成语料 -------------------------------------------------------------

cat > "$WORK/heavy.hpp" <<'EOF'
#pragma once
#include <string>
#include <unordered_map>
#include <vector>
#include <memory>
#include <functional>
#include <algorithm>

template <int N> struct Fib { static constexpr long v = Fib<N-1>::v + Fib<N-2>::v; };
template <> struct Fib<0> { static constexpr long v = 0; };
template <> struct Fib<1> { static constexpr long v = 1; };

template <class T> struct Wrap {
  T v;
  template <class F> auto map(F f) const { return Wrap<decltype(f(v))>{f(v)}; }
  template <class U> auto zip(const Wrap<U>& o) const { return Wrap<std::pair<T,U>>{{v, o.v}}; }
};

template <class... Ts> struct Overload : Ts... { using Ts::operator()...; };
template <class... Ts> Overload(Ts...) -> Overload<Ts...>;

struct Base { virtual ~Base() = default; virtual int f() const = 0; };
template <int K> struct Impl : Base { int f() const override { return K; } };

inline std::string fmt(const std::string& a, int b, double c) {
  return a + std::to_string(b) + std::to_string(static_cast<long>(c));
}
EOF

for i in $(seq 1 12); do
cat > "$WORK/t$i.cpp" <<EOF
#include "heavy.hpp"
#include <sstream>
#include <stdexcept>

static std::unordered_map<std::string, std::vector<int>> g_map;

template <int A, int B> struct Sum { static constexpr long v = Fib<A>::v + Fib<B>::v; };

int run$i(int n) {
  int acc = 0;
  for (int k = 0; k < n; ++k) {
    auto w = Wrap<int>{k}.map([](int x) { return x * 2; }).zip(Wrap<long>{k});
    acc += static_cast<int>(w.v.first) + static_cast<int>(w.v.second);
  }
  g_map["k$i"].push_back(acc);
  auto ov = Overload{[](int x) { return x + 1; }, [](const std::string& s) { return (int)s.size(); }};
  acc += ov(acc) + ov(std::string("abc$i"));
  std::ostringstream os;
  os << fmt("t$i", acc, 1.5) << Sum<$i, $((i + 3))>::v;
  if (acc < 0) throw std::runtime_error(os.str());
  std::vector<int> v(n, acc);
  std::sort(v.begin(), v.end());
  std::unique_ptr<Base> b = std::make_unique<Impl<$i>>();
  return acc + b->f() + static_cast<int>(os.str().size()) + (v.empty() ? 0 : v.back() % 7);
}

int main() { return run$i(32) % 3; }
EOF
done

# 诊断密集的语料：故意触发 warning（不是 error），让诊断路径也进 profile
cat > "$WORK/diag.cpp" <<'EOF'
#include <string>
struct S { int a; int b; };
int f(int unused_param) {
  int unused_local = 3;
  S s{1};
  double d = 1;
  if (d = 2) return 0;
  return s.a;
}
int g() { int x; return x; }
EOF

# --- 编译 -----------------------------------------------------------------

: > "$WORK/log"
fails=0
total=0
for f in "$WORK"/t*.cpp; do
  for flags in "-O0 -std=c++17" "-O2 -std=c++17" "-O2 -std=c++20" "-O1 -g -std=c++17"; do
    total=$((total + 1))
    # shellcheck disable=SC2086
    if ! $CLANGXX $flags -I "$WORK" -c "$f" -o "$WORK/$(basename "$f" .cpp).o" >>"$WORK/log" 2>&1; then
      fails=$((fails + 1))
    fi
  done
done

# shellcheck disable=SC2086
$CLANGXX -Wall -Wextra -O2 -fsyntax-only "$WORK/diag.cpp" >>"$WORK/log" 2>&1 || true
$CLANGXX --version >>"$WORK/log" 2>&1 || true

if [ "$fails" -ge "$total" ]; then
  echo "[train] $total 次编译全部失败，clang 环境有问题（缺 STL 头文件？交叉配置？）" >&2
  tail -20 "$WORK/log" >&2
  exit 1
elif [ "$fails" -gt 0 ]; then
  echo "[train] 有 $fails/$total 个编译失败，最后 20 行日志：" >&2
  tail -20 "$WORK/log" >&2
  echo "[train] profile 仍会保留（失败路径也是训练样本），但建议先看日志" >&2
fi

say "完成：$total 次编译 + 1 次语法检查（失败 $fails 次）"

# --- 附加：以 aarch64 为目标再编一遍 ---------------------------------------
# 这个 NDK 的 clang 跑在 x86_64 上、产出的却是 aarch64 代码。前端（词法、
# 语义、模板实例化、诊断）与目标架构无关，上面 x86_64 的编译已经覆盖；但
# 后端（指令选择、寄存器分配、调度、汇编输出）是按目标走的，只有加上
# --target=aarch64 才会进入。而 NDK 用户在 Android 上干的正是这件事 ——
# 所以这一段才最贴合这个编译器的真实用途，比 x86_64 native 更值钱。
#
# 有可用的 SYSROOT 才跑（pgo.sh 会把它传进来；单独跑时自己 export）。
# 不用 NDK sysroot 是有意的：musl 这套是最终交叉构建本来就要用的，路径和
# 头文件已经被最终 build 验证过；NDK 的 libc++ 需要一堆额外参数，失败点更多。
TGT=${TARGET_TRIPLE:-}
SROOT=${SYSROOT:-}
if [ -n "$TGT" ] && [ -n "$SROOT" ] && [ -d "$SROOT" ]; then
  say "附加：以 $TGT 编一遍（覆盖 aarch64 后端）"
  ccx=( "$CLANGXX" "--target=$TGT" "--sysroot=$SROOT" )
  [ -n "${GCC_TOOLCHAIN:-}" ] && ccx+=( "--gcc-toolchain=$GCC_TOOLCHAIN" )
  afails=0
  atotal=0
  for f in "$WORK"/t*.cpp; do
    atotal=$((atotal + 1))
    if ! "${ccx[@]}" -O2 -std=c++17 -I "$WORK" -c "$f" \
         -o "$WORK/$(basename "$f" .cpp).a64.o" >>"$WORK/a64.log" 2>&1; then
      afails=$((afails + 1))
    fi
  done
  if [ "$afails" -ge "$atotal" ]; then
    warn "aarch64 目标编译全部失败，跳过（sysroot 可能缺 C++ 头/库）。前 15 行："
    head -15 "$WORK/a64.log" >&2 || true
  elif [ "$afails" -gt 0 ]; then
    warn "aarch64 目标有 $afails/$atotal 失败（部分覆盖，其余照常）"
  else
    say "aarch64 目标完成：$atotal 次编译"
  fi
else
  [ -n "$TGT" ] && say "没有可用的 SYSROOT（$SROOT），跳过 aarch64 目标训练"
fi
