# PGO / BOLT：把慢掉的 25% 找回来

现状是没有 PGO/BOLT 的自编 clang，比官方 NDK 里的 clang 慢约 25%。
官方那 25% 主要是 PGO + BOLT + `-mcpu` 调优，不是代码差异。

## 先分清优化对象

- **PGO 优化的是编译器自己**（clang 内部热路径），不是被编译的项目。
  profile 质量由**输入代码的语言特性分布**决定，与项目名关系不大。
- 训练集应该是代表性 workload 的组合：LLVM、CDDA、模板/JSON 重的 C++ 项目
  各编一遍，再 `llvm-profdata merge`。只训练一个仓库会略偏。
- **BOLT 是布局优化器**（热函数/热块聚合、冷代码切分、跳转表重排），
  与指令集无关，但与**具体二进制**绑定。

## iterative PGO

1. 用 `-fprofile-generate` 编 instrumented clang；
2. 跑训练 workload，产出 `.profraw`；
3. `llvm-profdata merge` 合成 `.profdata`；
4. 用 `-fprofile-instr-use=...` 重编；
5. 再采样，2–3 轮收敛，之后收益很小。

采样 clang 自身时用 `-fprofile-update=atomic`：clang 是多线程的，默认的单线程
计数器会丢数据，得到的 profile 会偏。

**可跨机器、也可跨架构**：计数器在 IR 层按函数名 + 哈希对齐，x86_64 上采的
clang profile 可以直接用于 aarch64 交叉编译；匹配不上的函数回退静态启发式，
整体仍然赚。因此主力迭代可以在 PC 上跑，手机只做最后几个点的原生采样校准。
决定 profile 质量的是 workload 和编译 flags（`-O2/-O3`、`-mcpu`）是否一致，
不是采样机器的架构。

## BOLT

- 硬约束：profile 与**具体二进制**绑定（build-id / 地址），x86 采的不能用
  在 aarch64 二进制上；跨机器可以，但必须是同一个二进制。
- 流程：PC 交叉编 → 在带 perf 的 aarch64 机器上
  `perf record -e cycles:u -j any,u` → `perf2bolt` 出 `.fdata` →
  回 PC 用 `llvm-bolt`（宿主工具需 `-DLLVM_TARGETS_TO_BUILD` 含 AArch64）。
- Android 非 root 设备 `perf_event` 被禁。没有 perf 权限时用
  `llvm-bolt -instrument`：生成打桩二进制，跑一次直接出 `.fdata`，
  但只能在 aarch64 上执行。
- 单次运行噪声大：多输入、多轮 `merge-fdata`；BOLT 后布局变了可以再采一轮，
  通常第一轮收益最大。

## 推荐组合

PC 交叉出静态 aarch64-musl clang/lld → PC 上做 x86_64 迭代 PGO → 手机侧采样
做最后校准 → BOLT 等有了带 perf 的 aarch64 机器再做（可选末段）→ 用
`-mcpu=native` 给目标机再挤一点。

先别急着上 BOLT：PGO 那一步就能吃掉大部分差距。
