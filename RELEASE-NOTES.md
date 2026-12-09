# Android NDK r28b · aarch64 宿主 · PGO

本页对应 **`r28b-aarch64.2`**（替换 `.1`）。

在 aarch64 Linux 上原生运行的 Android NDK。宿主工具（clang / lld / llvm-\*）是
静态链接的 aarch64-musl 二进制，目标侧（sysroot、libc++、compiler-rt、CMake 脚本、
ndk-build）原样取自 Google 官方包。面向 Termux、proot 容器、aarch64 服务器和
root 真机，不需要 x86_64 PC，也不需要 qemu。

| | |
|---|---|
| 基线 | Android NDK r28b（`Pkg.Revision = 28.1.13356709`） |
| 宿主 | aarch64 Linux，静态链接 musl |
| clang | 19.1.7（upstream `llvmorg-19.1.7`，非官方 Android fork） |
| LLVM commit | `cd708029e0b2`（`llvmorg-19.1.7` 在该 tag 上的 commit） |
| 构建配置 | Release（`-O3 -DNDEBUG`）+ ThinLTO + IR PGO，`-g0`，打包时 strip |
| 构建方式 | IR PGO（语料：合成 C++ + LLVM 自举 + SDL3 + CDDA curses/tiles/android） |
| 解包体积 | 约 1.6 GB（上一版 2.0 GB） |
| 包体积 | 见 Release 附件；strip 后比上一版小约两成 |

## 相对 r28b-aarch64.1 的变化

- **`Target: unknown` 修掉**：最终构建在 x86_64 上交叉到 aarch64 时，宿主后端不在
  `TARGETS` 里，LLVM 会把 `LLVM_DEFAULT_TARGET_TRIPLE` 置空。现在显式传
  `LLVM_HOST_TRIPLE` / `LLVM_DEFAULT_TARGET_TRIPLE`，`clang --version` 的目标三元组
  恢复正常，`verify.sh` 也会拦下这个问题。
- **去掉 `-g`**：CMake 会把宿主 shell 的 `CFLAGS`/`CXXFLAGS` 抄进
  `CMAKE_C_FLAGS`/`CMAKE_CXX_FLAGS`，里面常带 `-g`，而 `-g` 没有对应的关闭项，
  二进制因此大两三倍。训练、自举、最终三处现在都显式传 `-g0`。
- **真的 strip 了**：`makedk.sh` 以前从不 strip；补上以后第 2 步会 strip 掉三十多个
  aarch64 宿主 ELF，解包体积从 2.0 GB 降到 1.6 GB。`strip` 工具本身的选择也修了：
  包内的 `llvm-strip` 是 aarch64 ELF，在 x86_64 上会 `ENOEXEC` 静默失败，现在候选
  必须 `--version` 真跑通，且优先用宿主工具。
- **发布说明不再单独出 PGO-INFO**：PGO 相关信息并入本页，`BUILD-INFO.txt` 仍照旧
  记录 commit / profile 来源。

## 安装

解包到任意目录即可，不需要安装步骤：

```sh
tar -xf android-ndk-r28b-aarch64.tar.xz
export ANDROID_NDK_HOME=$PWD/android-ndk-r28b-aarch64
$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/clang --version
```

`prebuilt/` 下目录名仍是 `linux-x86_64`（很多构建系统硬编码了这个 tag），旁边加了
`linux-aarch64 -> linux-x86_64` 软链；`ndk_bin_common.sh` 打完补丁后 `HOST_TAG`
会是 `linux-aarch64`，两条路径都能用。Gradle 的 `ndkVersion "28.1.13356709"` 直接匹配。

用 [cdda-termux-builder](https://github.com/dwvwvvwvwb/cdda-termux-builder) 的话，
`./cdda.sh setup`（默认就是 `--ndk r28b`）会自动下载并校验这一版。

## 关于 PGO

这份 clang 是用 IR PGO 构建的：在 aarch64/Termux 上用插桩 clang 跑四路语料，采到的
profile 拿到 x86_64 PC 上做最终构建。

| 语料 | 覆盖到的东西 |
|---|---|
| 合成 C++ 语料 | 模板实例化、重载决议、诊断格式化；宿主编译 + 一遍 aarch64 交叉 |
| **LLVM 自举** | 用插桩 clang 再编一遍 LLVM/Clang 自身（几千个又大又深的 TU），前端、中端、后端、MC、TableGen 全链路；后端集与最终产物一致 |
| SDL3 | 宿主 + aarch64 目标各一遍，三百多个 C TU |
| CDDA | `curses` / `tiles` / `android` 三档，一千多个真实 TU：原生 aarch64 编译、SDL tiles 前端、交叉到 android 目标 |

少了自举这一路，`AArch64ISelLowering`、寄存器分配、指令调度这些**只在自己编自己时
才会跑到**的代码几乎没有计数——而它们正是最终产出机器码质量的关键。所以自举虽慢
（+60–90 min），不算可选项。

- profile：`llvm-profdata-r28b-cd708029e0b2.tar.xz`（同页附件，54 MB → 约 15 MB）
- 复现最终构建：

  ```sh
  WORK=<干净目录> LLVM_SRC=<你的 llvm-project 根> \
    PROFILE_FROM=<解包出来的 profdata> scripts/pgo.sh build
  ```

  `LLVM_SRC` 指向 **llvm-project 根**（里面有 `llvm/`、`clang/`），不是 `llvm/` 子目录。
  profile 里记着训练机的源码路径，脚本会检测并自动改写成你的路径；多个源码根
  （`compiler-rt` 单独克隆）用 `PROFILE_ROOT_MAP="旧=新 ..."` 逐个指定。

**profile 只能配合同一个 LLVM commit。** 换 commit 后 CFG 哈希对不上，绝大多数
计数会被静默丢弃。校验方法是 `clang --version` 里那串 commit 必须等于
`git -C $LLVM_SRC rev-parse HEAD`。

跨宿主有损耗，这是预期内的：本次最终构建在 x86_64/musl 上做，而 profile 采自
aarch64/bionic，`config.h` 的 `HAVE_*`、`__GLIBC__` 分支不同，部分函数 CFG 变了。
本版沿用上一轮采集的 profile，没有重新训练；因为最终构建参数（target triple、
`-g0`）变化，对不上的函数比上一版略多。

| 范围 | 结果 |
|---|---|
| 全部函数 | 7673 条 hash mismatch，其中 74% 计数为 0（从未执行的冷路径） |
| 真正有损失 | 约 1.1%（前端为主：Lexer、SemaTemplate） |
| AArch64 后端 | 203 / 3925（5.2%），其中 83 条有计数（2.1%），合计丢弃 51 亿 |
| 后端热函数 | 全部保留（21 亿、4.3 亿级的一条没丢） |

前端 profile 丢只影响编译速度；后端保住了，生成的机器码质量不受影响。

## 性能

同一台 aarch64 设备、同一个编译单元、都禁掉 ccache、串行编译，对比
[lzhiyong 的 r29](https://github.com/lzhiyong/termux-ndk)（clang 21）——两者都是
静态 aarch64-musl，唯一变量是 clang 版本：

| CDDA 的 TU | 本包（clang 19） | r29（clang 21） | 时间差 | 峰值 RSS |
|---|---|---|---|---|
| `mapgen.cpp` | 108.9 s / 1455 MB | 106.2 s / 1407 MB | +2.5% | +3% |
| `item_factory.cpp` | 91.5 s / 1012 MB | 90.4 s / 951 MB | +1.3% | +6% |
| `npctalk.cpp` | 126.0 s / 1904 MB | 105.5 s / 1366 MB | **+19.5%** | **+39%** |

`npctalk` 这类「模板密集 + 巨型函数」的 TU 上差距最大，`-ftime-report` 拆开看是
前端 +11%、LLVM IR 生成 +33%、Inliner +25%，而机器码生成反而快 19%。也就是**慢在
编译期，不在代码质量**。全量构建（CDDA android）约慢 10 分钟（59:11 vs 49:09），
由几十个这类 TU 累积而成，调构建参数救不回来。

与 Google 官方 r28b（x86_64 宿主 clang）没有可比的数字：那份在 aarch64 上跑不起来，
也就不可能同机同 TU 对比。

## 已知限制

- **不含** `lldb`、`clangd`、`clang-tidy`、`bolt`（只编了 clang + lld）；
- **没有 BOLT**：upstream BOLT 在 AArch64 上不支持 instrumentation，也没有 LBR，
  采不到 profile。实测 MPKI 不低（imgui 23.4、newcharacter 37.5、item/map 40~43），
  空间是有的，但缺少可用的采样路径，所以这项放弃；
- **不含** `yasm`、`glslc` / `spirv-*`（官方包里的这些是 x86_64 二进制，已删除）；
  需要的话自行准备 aarch64 版本；
- 宿主二进制**已 strip，不含 DWARF**，不能用它调试 clang 自身；
- 包内二进制只能在 aarch64 上执行，x86_64 上跑 `verify.sh` 请加 `--quick`；
- 与官方 r28b 的差异明细见包内 `MISSING-TOOLS.txt`（按 `bin/`、`prebuilt/`、
  `shader-tools/` 分段）。

## 校验

```sh
sha256sum -c android-ndk-r28b-aarch64.tar.xz.sha256
sha256sum -c llvm-profdata-r28b-cd708029e0b2.tar.xz.sha256
```

包内 `BUILD-INFO.txt` 记录 clang 版本串、LLVM commit、PGO 状态、profile 来源与
构建时间，可用于核对。

## 许可

NDK 目标侧内容与官方一致，见包内 `NOTICE` 与 `LICENSE`。宿主工具由 upstream
LLVM 源码构建，遵循 Apache-2.0 WITH LLVM-exception。
