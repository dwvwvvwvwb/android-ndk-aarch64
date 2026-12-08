# PGO / BOLT：把慢掉的 25% 找回来

现状是没有 PGO/LTO 的自编 clang，比官方 NDK 里的 clang 慢约 25%（体感数字，
测法见文末）。官方那 25% 主要来自 PGO + ThinLTO + BOLT + `-mcpu` 调优，不是代码差异。

结论先说：**PGO 值得做，纯 x86_64 PC 上就能跑完整条链**（跨架构会有部分函数拿不到
profile，量级见下）；**ThinLTO 直接开**（一个 CMake 参数，已设默认）；BOLT 暂时别做。
要 100% 匹配得在 aarch64 设备上训练一次。

## 一条硬约束：只能由 clang 编译

- 插桩阶段：LLVM 的 `LLVM_BUILD_INSTRUMENTED=IR` 展开成 `-fprofile-generate=<dir>`，
  这是 **clang 专属**（GCC 没有这个 flag）。
- 带 profile 阶段：`LLVM_PROFDATA_FILE` 在 `HandleLLVMOptions.cmake` 里会检查
  `CMAKE_CXX_COMPILER_ID MATCHES "Clang"`，否则 **configure 阶段直接 FATAL_ERROR**。

也就是说 **`build-llvm-cross.sh` 用的 musl GCC 走不了 PGO**。要做 PGO，最终阶段得用
宿主 clang 交叉到 `aarch64-linux-musl`（`scripts/pgo.sh` 就是这么做的），需要：

- 宿主 clang（19 最好，与源码对齐）；
- aarch64-linux-musl 的 sysroot（musl.cc 的 `aarch64-linux-musl-cross` 里有）；
- 宿主 `llvm-tblgen` / `clang-tblgen`（tablegen 必须在宿主跑）；
- `lld`（`-fuse-ld=lld`，比 GNU ld 省事）。

## 关于手机：能用，但有代价

profile 是在 **IR 层**按「函数名 + CFG 哈希」记的，与机器码地址无关，所以
**x86_64 上采的 clang profile 可以直接用于 aarch64 的构建**，匹配不上的函数回退到
静态启发式，不影响可用性。日常在 PC 上跑完整条链是成立的。

**但「能匹配」不等于「全都匹配」。** 实测（LLVM 19.x，`-O3`，1600/4003 个 TU 时）：

| | |
| --- | --- |
| `hash mismatch` 警告 | 1917 条 / 415 个文件 |
| 丢掉的总执行计数 | 1.04e12 |
| 丢得最多的文件 | `SemaDeclCXX` 71、`SemaExpr` 61、`SLPVectorizer` 57、`ScalarEvolution` 55、`SemaOverload` 50 |

也就是说，丢的恰好是 clang 最热的前端和中端。原因是前端 IR 天生不同：aarch64 的
`char` 无符号、`long double` 是 128 位、`__aarch64__` 分支、libstdc++ 版本也不同。
这类函数拿不到 profile，等于「最该被优化的那部分退化成无 PGO」。

想要归零，只有让**插桩 clang 本身也按 aarch64 编**——它就必须在 aarch64 上跑。
见下面「跨机训练」。

于是整条链都在 PC 上，而且只有**两阶段**：

```
x86_64 插桩 clang ──跑训练──▶ .profraw ──merge──▶ profdata
     （只编一次）                                    │
                                    最终：clang 交叉到 aarch64，带 profdata
```

「用上一轮的 profile 重新插桩、再采一轮」是**做不到**的：clang 硬性禁止同一次
编译里既 `-fprofile-generate`（IR 插桩）又 `-fprofile-instr-use`（应用 profile），
会报 `invalid argument '-fprofile-instr-use=' not allowed with
'-fprofile-generate='`。LLVM 官方发布版也只做两阶段。

所以 `--rounds` 现在的含义是「把语料跑 N 遍让 profile 累加」，不是重新插桩；
同一份语料跑两遍对 PGO 没有任何额外收益，**默认 1 就够**，想加语料用 `append`。

脚本：`scripts/pgo.sh`

```sh
scripts/pgo.sh config               # 打印本次生效的参数（新终端先跑这个）
scripts/pgo.sh round                # 插桩 + 采集（可中断，重跑会跳过已完成步骤）
scripts/pgo.sh build --rounds 1     # 出 llvm-install-pgo
scripts/pgo.sh status               # 看进度 + 各目录占用
scripts/pgo.sh prune                # 删中间构建目录，腾磁盘
scripts/pgo.sh all --dry-run        # 只打印命令，先对一遍参数
```

`LLVM_SRC`、`SYSROOT`、`GCC_TOOLCHAIN`、CDDA 源码、NDK 都有默认值和自动探测，
新开终端不用 export。每个阶段落一个 `$WORK/stamp/*.done`，所以 4 小时的任务可以
随时中断、第二天接着跑。第一次跑仍建议 `config` + `--dry-run` 把路径确认一遍。

### 时间预算（x86_64，`-j$(nproc)` 量级）

| 阶段 | 大致耗时 | 备注 |
| --- | --- | --- |
| 插桩编译 clang（只一次） | 40–80 min | 插桩后 codegen 明显变慢，10 核上大约这个量级 |
| 跑训练（仅合成语料） | 10–20 min | `training/corpus.sh` |
| 跑训练（加 LLVM 自举） | +60–90 min | `--with-llvm-bootstrap` |
| 跑训练（加 CDDA 三档） | +90–160 min | `CDDA_MODES=curses,tiles,android` |
| merge | 秒级到几分钟 | 取决于 profraw 总量 |
| 最终交叉构建（`LTO=thin`） | 60–120 min | 比无 LTO 多 20–40 min 的链接；纯编译部分不变 |
| 最终交叉构建（`LTO=off`） | 35–90 min | 带 profile 的优化比普通 Release 慢 |
| **合计** | **2.5–4 h（仅合成）/ 5–7 h（全语料）** | 全自动，可挂着睡觉 |

一轮几小时听着吓人，但它是「挂机时长」而不是「占用时长」—— 睡前起，醒来收。

### 磁盘预算（这个更容易踩）

| 内容 | 占用 |
| --- | --- |
| `llvm-project` 源码（浅克隆） | 1.5–2 GB |
| 插桩构建目录（只一个） | 10–20 GB |
| LLVM 自举训练目录 | 15–20 GB |
| CDDA 源码树 + obj（三档） | 10–13 GB |
| profraw / profdata | 1–3 GB |
| 交叉构建目录（`LTO=thin`） | 25–40 GB |
| 交叉构建目录（`LTO=off`） | 15–25 GB |
| 最终安装目录（TOOLCHAIN_ONLY） | 3–5 GB |
| **峰值（仅合成语料）** | **40–60 GB** |
| **峰值（全语料）** | **90–115 GB** |

空间不够时用 `scripts/pgo.sh prune` 删掉已完成的中间构建目录（profile、stamp、
最终产物都保留；`build-cross/lto.cache` 会一起删掉，下次链接要重跑一遍 backend）。`status` 会列出每个目录的占用，先看清再决定删哪个：

```sh
scripts/pgo.sh status
scripts/pgo.sh prune
```

已经落 stamp 的步骤不会因为你删了目录就重跑，所以 prune 是安全的；真想重跑某步，
删掉 `$WORK/stamp/<步骤名>.done` 即可。构建目录别放 tmpfs（`/tmp` 常常是内存盘），
用 `WORK=/data/pgo-work` 指到大分区。

对比路线 B 在手机上 4 小时/轮，且中途不能干别的。

## 训练语料

决定收益的是 workload 的语言特性分布，不是项目名。默认 `training/corpus.sh`
编译一批模板/STL/诊断密集的 C++；再往上按性价比排：

| 语料 | 开关 | 适合 |
| --- | --- | --- |
| 合成 C++（host） | 默认 | 必跑，吃掉大部分前端热路径 |
| 合成 C++（aarch64 目标） | 设了 `SYSROOT` 就自动跑 | 覆盖 aarch64 后端 —— NDK 真正干活的地方 |
| CDDA `curses` | `CDDA_SRC=... CDDA_MODES=curses` | 一千多个真实 TU，性价比最高 |
| CDDA `tiles` / `android` | `CDDA_MODES=curses,tiles,android` | 有 SDL3 才编 tiles；android 允许只编过一部分 |
| SDL3（host） | `SDL3_SRC=...`（默认探测 `~/SDL`） | tiles 本来就得有它（含 image/ttf/mixer）；三百多个 C TU 顺便采进 profile |
| SDL3（aarch64 目标） | 同上，且有 NDK | 覆盖 `Target/AArch64`，顺带产出可用的 SDL3-android |
| LLVM 自举 | `--with-llvm-bootstrap` | 覆盖后端/MC 最全，但最慢 |

**对「NDK 的编译器」来说，最值钱的其实是 aarch64 目标的语料**：前端与 target
无关，x86_64 host 那遍已经覆盖；但后端按目标走，只有编 aarch64 才进 aarch64 的
指令选择/寄存器分配。而这个 clang 在 Android 上编的就是 aarch64 代码，训 x86_64
后端等于白训。所以 `corpus.sh` 在 `SYSROOT` 可用时会额外以 aarch64 目标编一遍。

要点是**只编不跑**：profile 记录的是 clang 进程，编出来的 `cataclysm` 跑起来
记的是它自己的 profile，对 clang 没有任何帮助。

`TARGETS` 只作用于最终产物。训练用的插桩 clang 跑在本机，必须带本机后端，否则
CMake 会把 `LLVM_DEFAULT_TARGET_TRIPLE` 置空、`clang --version` 报
`Target: unknown`，连 host 语料都编不了。`pgo.sh` 会自动补，`TRAIN_TARGETS` 可覆盖。

**最终构建也会踩同一个坑**：它在 x86_64 上交叉到 aarch64，host 后端（X86）不在
`TARGETS` 里，LLVM 同样判定「本机后端没编」而置空。`pgo.sh` 现在显式传
`-DLLVM_HOST_TRIPLE` / `-DLLVM_DEFAULT_TARGET_TRIPLE`（默认取 `$TARGET_TRIPLE`，
即 `aarch64-unknown-linux-musl`），产物的 `clang --version` 才不会报
`Target: unknown`；`verify.sh` 在 aarch64 上也会拦这一条。

自举（`--with-llvm-bootstrap`）也跟随 `TARGETS`：它编的是 LLVM 源码里的哪些后端，
也就决定会跑插桩 clang 的哪部分后端代码。采一堆最终产物里没有的后端，profile
只会白占体积。`BOOTSTRAP_TARGETS` 可单独覆盖。

### 跑完之后补语料

`scripts/pgo.sh append` 复用现有的插桩 clang 再跑一遍训练，profile 按模块签名
在线累加，然后 `build` 重出包。省掉插桩 clang 重编那一小时。

插桩点哈希是在编译插桩产物时定下来的，插桩 clang 一旦重编（换源码、换选项、
换 CMake 配置）哈希就变，旧 profraw 混进去是垃圾数据。所以 append 只能用同一份
`train-build-r1`，`prune` 之后就老实重跑 `round`。

采样时注意 `-fprofile-update=atomic` 之类的问题：clang 自身是多线程的，单线程计数器
会丢数据。LLVM 的 `LLVM_BUILD_INSTRUMENTED=IR` 已经按官方发布流程配好，一般不用改。

### value profile 计数器（`-vp-counters-per-site`）

IR PGO 除了记录执行次数，还给每个「值剖面站点」（间接调用、`switch`、`memcpy`
大小等）分配若干计数器记录取值分布。计数器不够时，多出来的取值被**静默丢弃**，
只打一条 `Running out of static counters` 警告 —— 构建不会失败，但间接调用的
profile 变糊，PGO 收益打折。

它不是「够用就好、越小越好」：

- 小 → profraw 小、插桩 clang 快，但站点取值一多就溢出，静默丢信息；
- 大 → 覆盖更全，但每站点计数数组更大，profraw 膨胀、插桩 clang 变慢；
- 溢出是静默的，没有「刚好够用」的可靠判据，实践上直接给足。

上游 CMake 变量 `LLVM_VP_COUNTERS_PER_SITE` 默认 `1.5`，但**只在
`LLVM_LINK_LLVM_DYLIB=ON`（动态链接 LLVM）时才拼进编译标志**，静态构建设了也
不生效。所以我们自己通过 `CMAKE_C_FLAGS` / `CMAKE_CXX_FLAGS` 传三段式
`-Xclang -mllvm -Xclang -vp-counters-per-site=8`。

社区对 LLVM 这种大项目取 6~8（Homebrew 6，ClickHouse/AlmaLinux 8），这里默认
`8`；`VP_COUNTERS=N` 可调，`VP_COUNTERS=` 关闭。该选项只能出现一次，重复会报
`may only occur zero or one times!`。

### CFG 哈希不匹配（`hash mismatch ... count discarded`）

应用 profile 时可能刷出一堆：

```
warning: .../IR/Module.cpp: function control flow change detected (hash mismatch)
  _ZN4llvm6Module17getOrInsertGlobalE... Hash = 742261418966908927
  up to 104337 count discarded [-Wbackend-plugin]
```

profile 按「函数名 + CFG 哈希」匹配，哈希是**优化后的 IR**算出来的：

- 低 32 位：每条边的目标基本块索引做 CRC；
- 高 32 位：`select` 数、间接调用点数、`memop` 数、边数依次做 CRC。

所以只要编译完的基本块/边结构不一样，哈希就变，该函数的计数整份丢弃 —— 构建
不会失败，只是这些函数退化成「没有 profile」编译。

最常见的两个原因：

1. **训练与最终的优化级别不同**。CMake 的 Release 默认是 `-O3 -DNDEBUG`，
   训练构建吃默认值；最终构建以前显式写 `-O2`，内联阈值不同 → 大面积不匹配。
   现在两边统一由 `OPT_FLAGS` 控制（默认 `-O3 -DNDEBUG`），`build` 开始时会读
   `train-build-r1/CMakeCache.txt` 对账，不一致直接警告。
2. **源码或编译宏变了**（改 commit、`LLVM_ENABLE_ASSERTIONS` 切换）。插桩产物
   和 final 构建必须来自同一份源码、同一套宏。现在三种构建（stage-1 插桩、
   自举、最终）都显式写死 `CMAKE_BUILD_TYPE=Release` + `LLVM_ENABLE_ASSERTIONS=OFF`
   —— 断言一开，profile 会大量落在 assert 分支上，最终构建里那些分支根本不存在。

即便两边完全一致，**跨架构**（x86_64 训练 → aarch64 构建）的不匹配也消不掉，
而且不是「一小部分」。哈希是在 `buildModuleSimplificationPipeline` 里、主内联**之前**
算的（`PGOInstrumentationGen` 紧跟 EarlyFPM），比的是前端 lowering + 早期简化后的
CFG，所以 `-O2`/`-O3` 的差别在这里几乎为零——统一 `OPT_FLAGS` 减少的只是
「确实因优化级别而变」的那部分，架构差异一分不少。

2026-12 实测（LLVM 19.x，`OPT_FLAGS=-O3 -DNDEBUG`，1600/4003 TU）：

- 1917 条警告，涉及 415 个文件；
- 丢掉的总计数 1.04e12；
- top 名单全是热代码：`SemaDeclCXX`(71)、`SemaExpr`(61)、`SLPVectorizer`(57)、
  `ScalarEvolution`(55)、`SemaOverload`(50)、`SemaDecl`(45)、`ASTReader`(38)。

能降的只有一类：`up to 0 count discarded`（训练里根本没执行过），纯噪音。判断
「有没有真丢东西」看这两条：

```sh
grep -c "hash mismatch" pgo-work/logs/final-build.log
grep "hash mismatch" pgo-work/logs/final-build.log | grep -vc "up to 0 count"
```

## 跨机训练：让哈希真正对上

要归零，唯一的办法是**插桩 clang 自己也是 aarch64 二进制**，在 aarch64 上编、在
aarch64 上跑。这时 stage-1、训练、最终构建三者同架构同工具链，哈希自然一致，
顺带还能去掉「为了能在 x86 上编东西而多训的 X86 后端」那份废数据。

代价是一台 aarch64 设备（手机 / 开发板 / 服务器都行）跑一次 `round`：stage-1 编
4000 个 TU 在手机上约 6–8 小时，加上自举和 CDDA 大概一天。profile 只依赖源码和
flag，做完一次可以一直复用。

流程：

```sh
# 0) Termux + root：建容器（优先 chroot-distro，没有才用 proot-distro）
#    没有容器后端时，脚本会先以 Termux 用户身份 pip 装 chroot-distro，再 su 提权 ——
#    顺序是必须的：pkg / pip 在 su 里跑不了。不想让它自动装就 NO_AUTO_BACKEND=1。
scripts/deps-termux-chroot.sh --install
scripts/deps-termux-chroot.sh --enter

# 1) 容器里（Debian）：装依赖 + 拿仓库 + 训练（别用 Termux 原生 clang，triple 是 bionic）
apt update && apt install -y git && git clone <仓库> /root/repo
cd /root/repo && scripts/deps-termux-chroot.sh --install

# CDDA 语料（目标就是在这台设备上编 CDDA，这一档最对口）
git clone --depth 1 -b 0.J https://github.com/CleverRaven/Cataclysm-DDA.git /root/Cataclysm-DDA
# tiles 档要 SDL3 >= 3.4，bookworm 只有 3.2 —— 放源码，让 sdl3.sh 用插桩 clang 现编。
# image/ttf 是 TILES=1 要的，mixer 是 SOUND=1 要的，四个都得有。
git clone --depth 1 -b release-3.4.22 https://github.com/libsdl-org/SDL.git        /root/SDL
git clone --depth 1 -b release-3.4.10 https://github.com/libsdl-org/SDL_image.git  /root/SDL_image
git clone --depth 1 -b release-3.2.2  https://github.com/libsdl-org/SDL_ttf.git    /root/SDL_ttf
git clone --depth 1 -b release-3.2.6  https://github.com/libsdl-org/SDL_mixer.git  /root/SDL_mixer
# android 档要 NDK 的 sysroot（纯 target 库；NDK 里的 host 工具是 x86_64，用不上）
scripts/fetch-ndk.sh --sysroot-only   # 约 1GB；完整包 4.5GB，手机上没必要

JOBS=4 scripts/pgo.sh config           # CDDA_SRC / ANDROID_NDK_HOME 应自动认出来
JOBS=4 scripts/pgo.sh round            # 产 pgo-work/profdata/round-1.profdata

# 2) 拷回 PC，直接拿来构建
PROFILE_FROM=/path/to/round-1.profdata scripts/pgo.sh build
```

拷 profile 之前，PC 上要满足四件「一致」的事，否则计数会被**静默**丢掉（不报错，
只是优化等级退化成没有 profile）：

| 要一致的东西 | 怎么确认 | 为什么 |
|---|---|---|
| LLVM 源码 commit | 两边 `git -C <llvm-project> rev-parse HEAD` | PGO 按函数 CFG 的哈希对齐，源码变了哈希就变 |
| 源码**绝对路径** | 见下 | 内部链接（`static`/匿名命名空间）函数的 profile 名带源码路径，如 `/root/llvm-project/llvm/lib/Target/AArch64/MCTargetDesc/AArch64ELFStreamer.cpp;_ZN12_GLOBAL__N_...`。路径不同这些条目对不上 |
| `LLVM_ENABLE_ASSERTIONS` | 两边都 `OFF`（`pgo.sh` 已在训练/自举/最终三处显式写死） | assert 会改 CFG |
| 优化级别与调试信息 | 两边 `-O3 -DNDEBUG -g0` | `-O2`/`-O3` 的内联与循环变换不同，CFG 就不同；`-g` 本身不改 CFG，但会让二进制作大两三倍，且是「构建被环境污染」的信号 |

最后一项有个坑：CMake 会用宿主 shell 的 `CFLAGS`/`CXXFLAGS` 初始化
`CMAKE_C_FLAGS`/`CMAKE_CXX_FLAGS`，`-g` 就这么进来的。`pgo.sh` 现在在训练、
自举、最终三处都显式传 `-g0`，不再依赖环境干净。

第二条最容易被忽略：在手机上确认一下 profile 里记的路径

```bash
pgo-work/train-build-r1/bin/llvm-profdata show --all-functions \
  pgo-work/profdata/round-1.profdata | grep '^  /' | cut -d';' -f1 | sort -u | head -3
```

输出的前缀（通常是 `/root/llvm-project`）就是 profile 里记着的路径。**不用搬源码、
不用 sudo、也不用 chmod `/root`** —— `build` 会自己把它改写成你的路径：

```bash
LLVM_SRC=~/llvm-project PROFILE_FROM=/path/round-1.profdata scripts/pgo.sh build
```

做的事：拿 `llvm-profdata show --all-functions` 找到带路径的本地符号，生成
`旧名 新名` 的映射表，`llvm-profdata merge --remapping-file` 出一份
`<WORK>/profdata/round-1.relocated.profdata`（原文件不动），再回头确认旧前缀已经
清零，清零不了就退回原文件并让你改成软链接。`PGO_RELOCATE=0` 只检查不改写，
`PGO_CHECK_PATHS=0` 连检查也跳过。

改名的只是「内部链接函数」这一类条目，外部链接的函数名里本来就没有路径，不受影响。

缺失的根可能不止一个：`llvm-project` 和 `compiler-rt`（或 `libcxx`）分开克隆时，
两边的绝对路径都会出现在本地符号名里。每个根各自映射，默认都落到 `LLVM_SRC`；
它们不是同一棵树时用 `PROFILE_ROOT_MAP` 逐个指定，没写到的仍落 `LLVM_SRC`：

```bash
LLVM_SRC=~/llvm-project \
PROFILE_ROOT_MAP="/opt/rt=~/compiler-rt" \
PROFILE_FROM=/path/round-1.profdata scripts/pgo.sh build
```

根之间有嵌套（短根正好是长根的父目录）时按最长前缀匹配，不会多套一层。改写过
一次之后，同样的映射再跑会直接复用；换了 `LLVM_SRC` 则重新生成 —— 副本旁边存了
映射表的指纹，不会拿过期的那份去编。

「本机有没有」看的是 `<根>/<锚点>`，不是根目录本身：`compiler-rt` 独立克隆时根
是它的父目录，父目录几乎总在，只看根会把「根本没有 compiler-rt」当成「路径都对
得上」。relocated 里旧名有没有清干净，也比的是名字集合，不是前缀 —— 新路径可能
正好落在某个旧根下面。

**把 profile 发给别人时发原始那份，别发 `relocated`。** relocated 里写死的是你这台
机器的路径，对别人既不可预测也不可用，还抹掉了「训练环境在 `/root/llvm-project`」
这个事实；原始那份配合 `LLVM_SRC` / `PROFILE_ROOT_MAP` 就能改写成对方自己的路径，
想零配置也可以把源码放到同一路径。

手机上三档的可用性不一样：`curses` 直接能跑（`libncurses-dev` 在依赖里）；
`tiles` 要 SDL3 ≥ 3.4（还有 SDL3_image / SDL3_ttf / SDL3_mixer），bookworm 一个都不带 ——
有 `~/SDL` 源码时 `training/sdl3.sh` 会先用插桩 clang 把 host 版编出来装上，
顺便把这几百个 C TU 记进语料；没有源码就自动跳过，不影响其他档。`android` 跟上游一样
是 `TILES=1 SOUND=1`（`__ANDROID__` 分支要 SDL3 头 + JNI 声明），所以它复用同一份 SDL3
头；目标换成 bionic + NDK sysroot 后链接必然失败，但编过的 TU 已经把计数写进 profile 了。

`makedk.sh` 不在这条链上：它的输入是 build 的产物，做的是「塞进官方骨架 + strip + tar」，
不是编译。想在手机上「先打 NDK 包再跑 android 档」是行不通的 —— 打之前得先在手机上
跑完 final build。android 档要的 sysroot 是纯数据，跟有没有那个包无关。

这里有个容易搞混的点：**编 SDL3 的收益不在「多编了几个 TU」，而在那条编译链本来
就跑不掉**。tiles 要链接 SDL3，bookworm 又不给，只能自己编；既然一定要编，用插桩
clang 编和用普通 clang 编的代价完全一样（PGO 记录的是 clang 进程，被编的代码不加
任何 flag），不采白不采。aarch64 那份只编本体，因为 image/ttf 要交叉
freetype/harfbuzz，代价不成比例；它的价值主要是把 `Target/AArch64` 也走一遍。

`PROFILE_FROM` 会顶替 `WORK/profdata/round-N.profdata`，`--dry-run` 可先确认命令。

### 容器里为什么能看见 Termux 的命令

`command -v clang` 在 Debian 容器里返回 `/data/data/com.termux/files/usr/bin/clang`
不是幻觉：chroot-distro 默认把 `$PREFIX/bin` 追加进容器的 PATH（写进
`/etc/profile.d/chroot-profile.sh`，`/etc/profile` 重置 PATH 之后还会加回来），
而 `/data` 和容器同在一个文件系统上 —— chroot 只换 root，不隔离 mount，那个目录
是真实可达的。架构虽然都是 aarch64，但动态库、`libclang_rt`、sysroot 全不是容器里的，
编得出来、跑起来不可信。

所以 `--install` 会**无条件**建这几个链接，不靠 `command -v` 判断「有没有」——
那个判断正好会被 Termux 那几份骗过去：

````text
/usr/local/bin/clang        -> /usr/bin/clang-19
/usr/local/bin/clang++      -> /usr/bin/clang++-19
/usr/local/bin/llvm-tblgen  -> /usr/bin/llvm-tblgen-19
/usr/local/bin/clang-tblgen -> /usr/bin/clang-tblgen-19
/usr/local/bin/ld.lld       -> /usr/bin/ld.lld-19
````

`/usr/local/bin` 在 Debian 的 PATH 里排在 `/usr/bin` 之前，也远在追加的 Termux 目录
之前，建好之后 `clang` 就是容器那份。`pgo.sh` 启动时还会把 `HOST_CC` / `HOST_CXX`
解析成绝对路径，落在 `/data/data/com.termux/` 下直接拒绝 —— 省得跑两小时才发现
编译器用错了。`config` 里「训练编译器」下面那行就是实际解析到的路径，扫一眼即可。

前置条件三条，缺一条就白跑：**同一份 llvm-project commit**、**同版本 clang**、
**同一套 sysroot 与 `OPT_FLAGS`/`TARGETS`**。出发前把
`pgo-work/train-build-r1/CMakeCache.txt` 一起带回 PC，`build` 会拿它对账优化级别。

源码统一用 tag `llvmorg-19.1.7`（19.x 的收官版本，就是 `release/19.x` 的末点
`cd708029e0b2`）。写 tag 而不是分支，是因为分支理论上还能前进，而 PGO 要求两边
字节级同一份源码；`scripts/pgo.sh config` 会打 `commit xxxxxxxx（tag）`，如果当前
不在任何 tag 上（describe 出 `xxx-N-gHASH`）还会额外提醒一句。


## 再叠一层：ThinLTO

官方 `clang --version` 里的 `+lto` 不是「支持 LTO」，是**这个 clang 自身用 LTO 编的**。
上游对应 `LLVM_ENABLE_LTO`，取值只有四种：

| 值 | 效果（19.x `HandleLLVMOptions.cmake`） |
| --- | --- |
| `OFF` | 不加任何 flag（默认） |
| `ON` | 等价 `Full` |
| `Thin` | `-flto=thin` + 链接期 `--thinlto-cache-dir=<build>/lto.cache` |
| `Full` | `-flto=full`，单线程全局优化 |

脚本默认传 `Thin`，理由三条：

1. **clang 是一个巨大的静态二进制**（`BUILD_SHARED_LIBS=OFF`，全部 LLVM 库链进去）。
   Full LTO 要在链接期把 4000 多个 TU 的 bitcode 一次性加载做全局优化，峰值内存
   十几 GB、链接一两个小时；Thin 是分模块并行的，通常 20–40 分钟、几 GB。
2. Full 相对 Thin 的收益通常只有 1–2%，而失败方式（OOM 被杀）很不友好。
3. 官方 NDK 用的也是 Thin，不是 Full。

**与 PGO 的先后是天然的**：profile 哈希在编译期按模块算，LTO 在链接期合并模块，
所以 `-fprofile-instr-use` 和 `-flto=thin` 同时在命令行上是标准组合（编译器 release
流程一直这么干）。ThinLTO 的 import 还会参考 profile 里的 hotness，比无 profile 时
更准 —— 这是 PGO+LTO 比单独任一项都强的原因。

代价与坑：

- `build-cross` 目录会胖 50%–100%（bitcode 比 `.o` 大），时间主要花在最后的链接；
- ThinLTO 的 backend 并行会吃内存，脚本把并行度压到 `min(JOBS/2, 4)`（`LTO_LINK_JOBS`
  可覆盖），8 GB 机器也能过；`LTO=off` 可退回原样；
- 交叉场景下 `libc.a` / `crtbeginT.o` 是普通 ELF，不参与 LTO，混链没问题；
- lld 是必须的（`-fuse-ld=lld` 已在链接 flags 里），它会走内置的 LTO，不需要
  `LLVMgold.so`；
- `build-cross/lto.cache` 删掉会重跑一遍 backend，`prune` 会一起删 —— 想保留增量
  链接就别 prune。

**MLGO 没做**：官方那个 `+mlgo` 要在编译时内嵌/加载内联决策模型，19.x 支持
`-mllvm -enable-ml-inliner`，但模型文件和训练流程都是另一套工程，收益在
1–2% 量级，不划算。


## BOLT：先探，别指望

BOLT 和 PGO 不一样，它的 profile 与**具体二进制**绑定（build-id / 地址），所以
必须在 aarch64 上采、在 aarch64 上做（或至少处理 aarch64 的 ELF）。真动手前先回答
两个问题，脚本已经包好了：

```sh
scripts/deps-termux-chroot.sh --bolt    # llvm-bolt 有没有、perf_event 给不给用
scripts/bolt.sh probe                   # llvm-bolt 能不能处理我们这个静态 musl 二进制
```

`probe` 做的事：把 `pgo-work/llvm-install-pgo/bin/clang` 复制到临时目录，用
`llvm-bolt` 改写一遍，再执行 `--version`。**能跑才算可行**，因为静态 PIE 的失败
方式常常是「改完了、不报错、跑不起来」。

- `llvm-bolt` 有、`perf` 能用 → `perf record -e cycles:u -j any,u -o perf.data -- clang ...`，
  然后 `scripts/bolt.sh apply --data=perf.data`。
- `llvm-bolt` 有、`perf_event` 被内核/SELinux 拒 → 走 `llvm-bolt clang -instrument -o clang.inst`，
  拿 `clang.inst` 跑一轮真实编译（约 2–3 倍慢），产出 `default.fdata` 再 `apply`。
- `probe` 失败 → 放弃。静态链接 musl 的 ET_DYN（无 `PT_INTERP`）是 BOLT 的老难点，
  不值得为此把产物改成动态链接（Termux 上没有 musl loader）。

顺序不能错：**BOLT 在 `makedk.sh` 之前**。`makedk` 会 strip，符号没了 BOLT 就分析不了。
`apply` 会把原件备份成 `clang.prebold`，产物跑不起来就自动保留原件。

真要试，顺序是：`pgo.sh build` → 设备上采 profile → `bolt.sh apply` → `makedk` 打包 →
`verify.sh` 自检。最后这一步别省，BOLT 改坏的东西 `--version` 不一定暴露。

## 怎么量「慢 25%」

这个数字是体感，写进 README 前最好换成可复现的测法：

```sh
for i in 1 2 3; do
  /usr/bin/time -f '%e s' <ndk>/toolchains/llvm/prebuilt/linux-x86_64/bin/clang \
    -c big.cpp -o /dev/null -O2 -std=c++20
done
```

比「编译器自己多快」更贴近实际的是**整包构建耗时**：拿 CDDA 或任一中等规模 C++
工程，`ninja -j5` 跑三遍取中位数，官方 NDK 与自编包各一次。测的时候把
`CLANG_VENDOR`、CMake 参数、`-mcpu` 都记下来，写进 `BUILD-INFO.txt` 旁边。

官方还有 `-mcpu` 调优这一层：`-mcpu=native` 只能给目标机用，交叉构建里别加，
否则产物在别的设备上会 SIGILL。
