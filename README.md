# android-ndk-aarch64

在 **aarch64 Linux** 上原生运行的 Android NDK。宿主工具（clang / lld / llvm-*）
换成静态链接的 aarch64-musl 二进制，目标侧（sysroot、libc++、compiler-rt、
CMake 脚本、ndk-build）取自 Google 官方包，不重编。

面向 Termux、proot 容器、aarch64 服务器和 root 真机，而不是 x86_64 PC 上的
qemu 模拟。

```
Android NDK r28b (28.1.13356709)
clang 19.1.7 · lld · 静态 aarch64-musl 宿主工具
```

## 现状

| 项目 | 状态 |
| --- | --- |
| 宿主工具替换 + 打包脚本 | 可用；`tests/makedk-smoke.sh` 51 项、`tests/pgo-smoke.sh` 93 项断言离线全过 |
| 实际出包 | `r28b-aarch64.2` 已发布：Release（`-O3`）+ ThinLTO + IR PGO，`-g0`，打包时 strip |
| clang 版本串 / 目标 ABI | 已验证（真机 `verify.sh` 不加 `--quick` 全过） |
| CMake 工具链（arm64 PIE） | 已验证（CDDA 安卓包就是用它编的） |
| `ndk-build`（`libhello.so` + `libc++_shared.so`） | 已验证 |
| 性能 | 同机对比 lzhiyong 的 clang 21：普通 TU 慢 1~3%，模板密集的巨型 TU 慢约 20%，全量构建约慢 10 分钟，详见 [RELEASE-NOTES](RELEASE-NOTES.md#性能) |
| LLVM 版本 | 用 upstream `llvmorg-19.1.7`；官方 r28b 是 Android fork `clang-r530567d`（版本串仍写 19.0.0）。功能兼容，版本串不同 |
| PGO | 已用于发布包：四路语料（合成 C++ / LLVM 自举 / SDL3 / CDDA），profile 随包发布，可按 [docs/pgo-bolt.md](docs/pgo-bolt.md) 复现 |
| BOLT | 未采用：upstream BOLT 在 AArch64 上不支持 instrumentation、也无 LBR，采不到 profile |
| lldb / clangd / clang-tidy / bolt | 不包含（只编了 clang + lld） |
| **发布产物** | **`r28b-aarch64.2`**：`android-ndk-r28b-aarch64.tar.xz` + `.sha256` + `llvm-profdata-r28b-cd708029e0b2.tar.xz` |

> 二进制只挂在 GitHub Release 上，仓库不存。下载地址见
> [Releases](https://github.com/dwvwvvwvwb/android-ndk-aarch64/releases)。
> 想自己出包的话走下面的「自己构建」。

每个包在打包时会自动生成两个文件，别删：

- `MISSING-TOOLS.txt` — 与官方包逐项对照，列出**到底少了哪些宿主工具**；
- `BUILD-INFO.txt` — clang 版本串、LLVM commit、PGO 状态与 profile 来源、构建时间。

对外发布走 [docs/release.md](docs/release.md)，发布说明模板是
[RELEASE-NOTES.md](RELEASE-NOTES.md)。

## 自己构建

非特指时用**路线 A**：在 x86_64 PC 上交叉编译，十几到二十分钟。
路线 B 是在 aarch64 本机直接编，已走通但慢（`-j5` 约 4 小时），适合没有 PC 的场合。

两条路线都产出「LLVM 安装目录」，之后走同一个打包步骤：

```sh
scripts/fetch-ndk.sh                                   # 下载并校验官方 r28b（骨架）→ ./ndk-r28b
scripts/build-llvm-cross.sh /path/to/llvm-project      # 路线 A；路线 B 用 build-llvm-native.sh
scripts/makedk.sh ./ndk-r28b ./llvm-install out/android-ndk-r28b
scripts/verify.sh out/android-ndk-r28b --quick   # 任意架构可跑；不加 --quick 需 aarch64

# PGO 构建打包时把指纹带进 BUILD-INFO.txt（不传就写「未记录」）：
#   LLVM_COMMIT=<短hash> PROFILE=<profdata 名或 URL> PGO_TRAIN_HOST=aarch64/Termux \
#     scripts/makedk.sh ./ndk-r28b ./llvm-install-pgo out/android-ndk-r28b-aarch64
```

`fetch-ndk.sh` 会把 zip 里的 `android-ndk-r28b/` 这一层去掉，**`./ndk-r28b`
本身就是 NDK 根**（里面有 `source.properties`），可以直接交给 `makedk.sh`。
重复执行会检测到已解包并跳过，不会重下 688MB。

`makedk.sh` 跑完会打印 `MAKENDK_OK`，并在产物里写好 `MISSING-TOOLS.txt` /
`BUILD-INFO.txt`；打了 tar 的话还会输出同名 `.sha256`。

`verify.sh --quick` 只做静态检查（版本串、ELF 机器类型、静态链接、x86_64 残留、
清单核对），**在 x86_64 上也能跑**：宿主不是 aarch64 时，版本串改为从 ELF 的
`.rodata` 里读，不会去执行跑不了的二进制。不加 `--quick` 才会真的用包里的
clang 编 `tests/` 里的样例，那一步必须在 aarch64 上做。

### 构建依赖

**脚本不会自己装依赖**——它们只做前置检查，缺什么直接报错退出。理由很实在：
构建脚本可能以 root 跑、可能在离线机器上、也可能在别人机器上跑，悄悄
`apt-get install` 不礼貌。装依赖是显式的一步：

```sh
scripts/deps-debian.sh                # 只检查：列出缺什么，缺了退出码 1
scripts/deps-debian.sh --install      # apt 装系统包 + apt.llvm.org 的 llvm/clang/lld 19
scripts/deps-debian.sh --fetch-musl   # 下载 musl.cc 的 aarch64 交叉工具链（仅 x86_64 宿主）
```

`--fetch-musl` 只在 x86_64 上有意义：musl.cc 的包全是 x86_64 宿主，在 aarch64
机器（手机、开发板）上解出来是一堆跑不了的 x86_64 ELF。aarch64 上要打 NDK 包
用 native musl 就够（`apt install musl-dev musl-tools`，`SYSROOT=/usr`）；只是跑
`round` 训练的话，musl 工具链和 sysroot 都不需要。

脚本对 **Debian 12/13 与 Ubuntu 22.04/24.04 通用**（都用 apt，包名一致），
差别只在 apt.llvm.org 的仓库路径用发行版代号，脚本会自己认（`lsb_release` 缺失时
回退读 `/etc/os-release`）。两个边界：

- **Debian 11** 自带 cmake 3.18，低于 LLVM 19 要求的 3.20，脚本会拦下来，需要用
  bookworm-backports 或 cmake.org 的二进制；
- 认不出的代号（比如新发行版刚发布）不会瞎猜仓库地址，而是明确告诉你手动加源。

| 依赖 | 用途 | 备注 |
|---|---|---|
| `clang` / `clang++` | PGO 插桩构建 + 最终交叉 | 必须 clang，GCC 不行（`-fprofile-generate` 与 `LLVM_PROFDATA_FILE` 都是 clang 专属） |
| `llvm-19` / `clang-tools-19` 的 `llvm-tblgen` / `clang-tblgen` | 交叉构建时在宿主上生成 `.inc` | **必须与源码同为 19.x**，版本错会生成不兼容的 `.inc`；Debian/Ubuntu 官方源都没有 19，脚本会加 apt.llvm.org |
| `lld-19` | 最终链接（`-fuse-ld=lld`） | |
| `aarch64-linux-musl-cross` | 交叉 GCC + musl sysroot | musl.cc 约 103MB；国内直连很慢，脚本支持 `-C -` 续传，也可以自己下好放到 `$MUSL_DIR` |
| `cmake` ≥ 3.20、`ninja`、`python3` | 构建 | Debian 12 / Ubuntu 22.04 起的自带版本够用 |
| 内存 ≥ 8GB（建议 16GB）、磁盘 ≥ 60GB | | 两轮 PGO 的构建目录通常占 30~50GB |

#### 为什么不在 MSYS2 里构建

本仓库的产物是 **aarch64 的 Linux ELF**，构建脚本依赖 POSIX 语义（符号链接、
权限位、`tar` 保留属主、`file` 判 ELF 机器类型）。MSYS2 是"在 Windows 上提供
POSIX 工具来构建 Windows 程序"，它产不出 Linux ELF，而且：

- `ln -s` 默认退化成复制（要 `MSYS=winsymlinks:nativestrict`，还常需管理员），
  NDK 里 `clang -> clang-19` 这一整套链接会变成实体文件；
- `chmod +x` 在 noacl 挂载上是空操作，`tar` 解出来的可执行位容易丢；
- 打出来的包里符号链接类型丢失，装到 Termux 上布局直接不对。

所以三个环境都不适用，只是原因不同：

| 环境 | 目标 | 为什么不行 |
|---|---|---|
| **UCRT64** | x86_64 **Windows**，GCC + UCRT + libstdc++ | 产出 PE/COFF，不是 Linux ELF；GCC 也走不了 PGO |
| **CLANG64** | x86_64 **Windows**，llvm-mingw + UCRT + libc++ | 编译器能交叉（clang 天生是 cross compiler），但落盘的是 Windows 目标；且 MSYS2 的 POSIX 层不支持本仓库依赖的符号链接/权限语义 |
| **CLANGARM64** | **Windows on ARM64**，aarch64-w64-mingw32 | 它**不是模拟**，是给 ARM64 Windows 用的原生目标环境。x86_64 Windows 上装不了，Windows 的模拟层只有 ARM64→x64 单向，没有 x64→ARM64 |

要 Windows，就用 **WSL2 + Ubuntu 22.04/24.04**：真 Linux 内核、真 ELF、脚本零改动。
注意两点——仓库放在 WSL 自己的文件系统（`~/`）而不是 `/mnt/c/...`（9p 慢一个数量级，
权限也怪）；`~/.wslconfig` 里给足内存：

```ini
[wsl2]
memory=16GB
processors=8
swap=8GB
```


### 路线 A：x86_64 PC 交叉（推荐）

需要 musl.cc 的 `aarch64-linux-musl-cross` 交叉 GCC，以及宿主的 LLVM 19
`llvm-tblgen-19` / `clang-tblgen-19`（tablegen 必须在宿主上运行）。

源码是 LLVM 的**官方 monorepo**——不是某个叫 `llvm` 的独立仓库，脚本要的是
`llvm-project` 的根目录（里面才有 `llvm/CMakeLists.txt`）：

```sh
# 19.x 最后一个发行版，浅克隆约 400MB（.git）+ 1.3GB 工作区
git clone --depth 1 -b llvmorg-19.1.7 https://github.com/llvm/llvm-project
```

用 tag 不用 `release/19.x`：两者目前指向同一个 commit（`cd708029e0b2`），但分支
将来还可能收提交，tag 永远不动。PGO 要求训练机和构建机是**同一份源码**，用 tag
就不必每次回头对 commit。`scripts/pgo.sh config` 会打印当前 commit 和 tag。

19.1.7 是 19.x 的收官版本（其后 19.1.x 不再发），比 19.0.0 多修一轮 codegen
崩溃和误编译；反正都拿不到 Android 的私有补丁，没有理由退回 `.0`。

国内拉 GitHub 慢的话可以换镜像（注意镜像可能滞后于上游）：
`https://gitee.com/mirrors/llvm-project.git` 或 `https://gitclone.com/github.com/llvm/llvm-project`。

想更贴近 NDK r28b，需要 checkout 到 `3b5e7c83a6e226d5bd7ed2e9b67449b64812074c`
（r28b 对应的 19.x 基线，位于 19.1.0 之前），但那要完整历史，`.git` 约 1.5GB，
浅克隆做不到。而且它是 19.x 早段的点，不含 19.1.1~19.1.7 的修复，**不建议为了
“贴近官方”退回去**——官方版本串写的是 19.0.0，退到那个 commit 也不会变成同一个。
另外 Android 的 LLVM fork 在 `android.googlesource.com`，国内基本不可达，也没做 cherry-pick。

```sh
export CROSS_PREFIX=$HOME/toolchains/aarch64-linux-musl-cross/bin/aarch64-linux-musl-
scripts/build-llvm-cross.sh "$PWD/llvm-project"
```

第一个参数也可以不给，改用 `SRC=` 环境变量；不传就会去找仓库下的 `llvm-project/`。

完整参数与踩坑见 [docs/cross-build.md](docs/cross-build.md)。

### 路线 B：aarch64 本机原生（旧路线）

之前打出来的包（未公开）就是这么编的：

```sh
CA=$PWD/zig-cc/bin
mkdir -p "$CA"
printf '#!/bin/sh\nexec zig cc -target aarch64-linux-musl -mcpu=generic "$@"\n' > "$CA/cc"
printf '#!/bin/sh\nexec zig c++ -target aarch64-linux-musl -mcpu=generic "$@"\n' > "$CA/cxx"
chmod +x "$CA/cc" "$CA/cxx"

CC=$CA/cc CXX=$CA/cxx JOBS=5 scripts/build-llvm-native.sh /path/to/llvm-project
```

zig 链接器在 `-Bsymbolic-functions` 上会挡住 `libclang-cpp.so`，旧脚本靠跳过该
共享库绕过去；换成路线 A 的真交叉 GCC 后这个问题消失。

## 打包脚本做了什么

1. 以官方 r28b 为基础复制一份，保留官方目标侧文件；
2. 删掉 `toolchains/llvm/prebuilt/linux-x86_64/bin` 里的 x86_64 ELF，
   但**保留 NDK 的 bash 包装脚本**（`aarch64-linux-android21-clang` 之类）；
3. 覆盖自编的 `bin/`、`lib/`，补齐 `clang-19`、`ld.lld`、`wasm-ld`、
   `llvm-strip` 等符号链接，删掉 `lib/` 顶层的 x86_64 宿主运行库；
4. 加 `prebuilt/linux-aarch64 -> linux-x86_64` 符号链接，AGP 和 CMake 两边的
   host tag 都能识别；`python3` 换成转发 shim；
5. 给 `build/tools/ndk_bin_common.sh` 补 `aarch64` 宿主分支，给
   `build/cmake/android*.toolchain.cmake` 打 Termux 补丁；
6. 清掉**外层** `prebuilt/linux-x86_64/bin` 里的 x86_64 `make` / `yasm`、
   `shader-tools` 里的 `glslc`（这些在 aarch64 上跑不了）；
7. 自检 + 生成 `MISSING-TOOLS.txt` / `BUILD-INFO.txt` + 打 `tar.xz` 和 `.sha256`。

细节和完整坑位表见 [docs/packaging.md](docs/packaging.md)。

## 离线冒烟测试

不需要 NDK、也不需要 aarch64 机器：用几十字节的假 ELF 头拼出「官方骨架」和
「LLVM 安装目录」，跑一遍 `makedk.sh`，逐条断言产物形态。

```sh
bash tests/makedk-smoke.sh        # 秒级完成，CI 里也跑这个
KEEP=1 bash tests/makedk-smoke.sh # 保留临时目录，方便看生成的文件
```

PGO 有一份同类的：`bash tests/pgo-smoke.sh`（假 cmake/clang，验证阶段机与 flag）。

## PGO（可选）

默认包没有 PGO。想要那 25% 的话，用 `scripts/pgo.sh`：插桩编译 x86_64 clang →
跑训练 → merge profile → 用宿主 clang 交叉到 aarch64 编最终版。

**跨架构会丢一部分 profile。** profile 按「函数名 + CFG 哈希」匹配，而 x86_64 与
aarch64 编同一份源码的前端 IR 本来就不同（`char` 符号性、`long double`、
`__aarch64__` 分支、libstdc++ 版本）。实测 1600/4003 个 TU 时：1917 条 hash
mismatch、415 个文件、丢掉 1.04e12 次计数，top 全是 `SemaDeclCXX`、`SemaExpr`、
`SLPVectorizer` 这类热代码。想完全匹配就得在 aarch64 上训练一次，见下面「在手机上训练」。

```sh
scripts/pgo.sh config                     # 新开终端先看它认出来的路径
scripts/pgo.sh all --dry-run              # 再对一遍命令
scripts/pgo.sh all                        # 每步落 stamp，中断可续跑
scripts/pgo.sh status                     # 看进度；顺带列出各目录占用
scripts/pgo.sh prune                      # 磁盘紧张时删中间构建目录
```

**最终构建默认带 ThinLTO**（`LLVM_ENABLE_LTO=Thin`，就是官方版本串里那个 `+lto`）。
PGO 与 LTO 不冲突：profile 哈希在编译期按模块算，LTO 在链接期，顺序天然正确，
官方也是 PGO + ThinLTO 一起用。代价是链接时间从几分钟涨到 20–40 分钟，`build-cross`
目录也会胖一圈；内存紧就 `LTO_LINK_JOBS=2`，不要用 `LTO=full`（clang 这种单一大
二进制峰值十几 GB，收益比 Thin 高不了多少）。插桩训练那一侧**不开** LTO，它只要
跑得动、能采到 profile。

每个长步骤的输出都会另存一份到 `pgo-work/logs/`（`train-build.log`、
`final-build.log` 等），构建刷了几千行警告也能事后 `grep`。

路径不用 export：`LLVM_SRC` 会在仓库同级和 `~` 下找，`SYSROOT` /
`GCC_TOOLCHAIN` 从 `~/toolchains/aarch64-linux-musl-cross` 或
`/opt/aarch64-linux-musl-cross` 推，CDDA 和 NDK 也是探测到才加。默认参数就是
「本机开箱即用」那套：`TARGETS=AArch64;ARM`、`CDDA_MODES=curses,tiles,android`、
LLVM 自举打开、`VP_COUNTERS=8`。要改就设同名环境变量，显式设成空字符串表示
「明确不要」（例如 `CDDA_SRC=` 只跑合成语料）。

训练语料默认能跑多少跑多少：合成 C++（**`SYSROOT` 就绪时会额外以 aarch64 目标
再编一遍，覆盖后端 —— 这才是 NDK 真正干活的地方**）、LLVM 自举（
`LLVM_BOOTSTRAP=0` 可关）、`~/Cataclysm-DDA` 存在时的 CDDA 三档、`~/SDL` 存在时
的 SDL3（tiles 的前置，host + aarch64 各编一遍，缺源码或 NDK 的档自动跳过，
不失败）。想临时试小一点：

```sh
CDDA_SRC= CDDA_MODES=curses LLVM_BOOTSTRAP=0 scripts/pgo.sh round
```

`TARGETS` 只决定最终包编哪些后端。训练用的插桩 clang 跑在本机，会自动补上
本机后端——少了它 CMake 会把默认 triple 置空，`clang --version` 报
`Target: unknown`，连 host 语料都编不了。所以 `TARGETS='AArch64;ARM'` 既能让
最终包只带 aarch64/arm，又不影响训练。

只编不跑：profile 记录的是 clang 进程，编出来的 `cataclysm` 跑起来记的是它
自己的 profile。CDDA 三档各用独立 `git worktree`，obj 不互相污染。

PGO 峰值：只编 LLVM 约 30~45GB，加全语料 80~100GB。构建目录默认在仓库
下的 `pgo-work/`；空间不够就用 `WORK=/data/pgo-work` 指到大分区。别放 `/tmp`
（很多机器上它是内存盘，几 GB 就直接 ENOSPC）。

注意：`LLVM_PROFDATA_FILE` 硬性要求编译器是 clang，所以 PGO 这条线**不能用**
`build-llvm-cross.sh` 里的 musl GCC。

### 在手机上训练（可选，profile 完全匹配）

手上有一台能借几天的 aarch64 设备（root 手机、开发板、服务器都行）时，可以让
插桩 clang 本身就是 aarch64 二进制，哈希全部对上：

```sh
# ---- Termux 里（普通用户，别先 su）----
# 1) 换源（可选，国内）
sed -i 's@^\(deb.*stable main\)$@#\1\ndeb https://mirrors.cernet.edu.cn/termux/apt/termux-main stable main@' \
  $PREFIX/etc/apt/sources.list
pkg update -y && pkg upgrade -y
pkg install -y git mount-utils

git clone <本仓库地址> ~/repo && cd ~/repo

# 2) 一条命令：没有容器后端时先 pip 装 chroot-distro，再 su 提权建容器、装依赖。
#    顺序不能反 —— pkg / pip 是 Termux 应用的东西，su 之后跑不了。
PIP_INDEX=https://mirrors.cernet.edu.cn/pypi/web/simple \
  scripts/deps-termux-chroot.sh --install

# 容器 install 卡在拉 Docker Hub 时，换镜像源：
#   CD_IMAGE=docker.m.daocloud.io/library/debian:12 scripts/deps-termux-chroot.sh --install

# ---- 进容器，之后都在 Debian 里 ----
scripts/deps-termux-chroot.sh --enter
apt update && apt install -y git
git clone <本仓库地址> /root/repo

# llvm-project 源码：cernet 有全量镜像（会 302 到 SJTU），比 GitHub 快得多。
# 用 tag 不用分支——PC 和手机必须同一个 commit，tag 不会动。
git clone --depth 1 -b llvmorg-19.1.7 \
  https://mirrors.cernet.edu.cn/llvm-project.git /root/llvm-project

# CDDA 语料：目标就是在 aarch64 上编 CDDA，这一档最对口。
# pgo.sh 自动认 ~/Cataclysm-DDA（容器里就是 /root/Cataclysm-DDA）。
git clone --depth 1 -b 0.J \
  https://github.com/CleverRaven/Cataclysm-DDA.git /root/Cataclysm-DDA

# tiles 档要 SDL3 >= 3.4（bookworm 只有 3.2），放源码在这里让 pgo.sh 现编。
# SDL_image / SDL_ttf / SDL_mixer 放在同级，sdl3.sh 会自动认：
# tiles 要 image+ttf，SOUND=1 那半走 sdl3-mixer.pc，少一个都编不过。
git clone --depth 1 -b release-3.4.22 https://github.com/libsdl-org/SDL.git       /root/SDL
git clone --depth 1 -b release-3.4.10 https://github.com/libsdl-org/SDL_image.git /root/SDL_image
git clone --depth 1 -b release-3.2.2  https://github.com/libsdl-org/SDL_ttf.git   /root/SDL_ttf
git clone --depth 1 -b release-3.2.6  https://github.com/libsdl-org/SDL_mixer.git /root/SDL_mixer

# android 档用官方 NDK 的 **sysroot**（纯 target 库，与宿主架构无关）。
# NDK 里的 clang/make 是 x86_64 的，手机上跑不了也用不上——我们全程用自己的 clang。
# 所以手机上只要 --sysroot-only（约 1GB，完整包 4.5GB）：
cd /root/repo && scripts/fetch-ndk.sh --sysroot-only   # 722MB 下载，落到 /root/repo/ndk-r28b

cd /root/repo

# 装依赖；国内用 DEBIAN_MIRROR / LLVM_APT 换源（clang-19 走 apt.llvm.org，
# 国内很慢，cernet 有 llvm-apt 镜像）
DEBIAN_MIRROR=https://mirrors.cernet.edu.cn \
LLVM_APT=https://mirrors.cernet.edu.cn/llvm-apt \
  scripts/deps-termux-chroot.sh --install

JOBS=4 scripts/pgo.sh config              # 确认 CDDA_SRC / ANDROID_NDK_HOME 都认出来了
# 「训练编译器」下面那行是绝对路径。如果它指向 /data/data/com.termux/...，
# 说明容器 PATH 里混进了 Termux 的 bin —— chroot-distro 默认会把 $PREFIX/bin
# 追加进去，/data 又和容器同在一个文件系统，那个目录真实可达。架构一样但库和
# sysroot 都不对。--install 会无条件建 /usr/local/bin/{clang,clang++,ld.lld}，
# 正常不会出现；出现了就再跑一次 --install，pgo.sh 也会直接拦住不让编。
# 手敲 command -v 看到旧路径是 bash 的 hash 表，hash -r 一下就好。
# musl 根 / SYSROOT / GCC_TOOLCHAIN 显示「没找到」是正常的：那三项只给 build
# 用，round 全程用自己的 clang，不碰 musl。手机上不用装，也别装。
JOBS=4 scripts/pgo.sh round               # 一晚到一天，中断可续

# ---- 回 PC ----
# 用一个干净的 WORK：复用以前 pgo-work 里的 final-pgo stamp 会让这一步直接「已完成」跳过。
# 手机上采的 profile 里，本地符号记的是训练机的绝对路径；build 会把它改写成这里的
# LLVM_SRC 前缀（llvm-profdata --remapping-file 出一份 relocated 副本），不用 sudo。
WORK=~/pgo-work-arm LLVM_SRC=~/llvm-project PROFILE_FROM=/path/round-1.profdata \
  scripts/pgo.sh build
# 多个源码根（llvm-project 与 compiler-rt 分开克隆）时逐个指定：
#   PROFILE_ROOT_MAP="/opt/rt=~/compiler-rt" LLVM_SRC=~/llvm-project ...
# 发给别人时发原始 profile，relocated 那份写死的是本机路径。
```

修某一档重跑时别整套空转：`scripts/pgo.sh append --only cdda`（可选
`corpus`/`bootstrap`/`sdl3`/`cdda`，逗号分隔）。

手机上三档的真实情况：

| 档 | 手机 chroot 里 | 说明 |
| --- | --- | --- |
| `curses` | **能跑** | `libncurses-dev` 已在依赖里；一千多个 TU，aarch64 原生 |
| `tiles` | 有 SDL3 源码就跑 | 要 ≥3.4.0 + SDL3_image + SDL3_ttf + SDL3_mixer，bookworm 都没有。仓库里放一份 `~/SDL`（同级带另外三个）就会先用插桩 clang 编出来，顺带进语料；没有就自动跳过 |
| `android` | **能跑** | 上游 android 只有 `TILES=1 SOUND=1` 一种编法（`__ANDROID__` 分支要 SDL3 头 + JNI 声明），所以它和 `tiles` 共用同一份 SDL3 头，缺 SDL3 就跳过；链接必然失败，编过的 TU 已经采到 profile |

`tiles` 的这笔账要说清楚：**不是「为了多几十个 TU 去编 SDL3」**，而是 tiles 本来
就要链接 SDL3、bookworm 又不给，只能自己编。既然一定要编，用插桩 clang 编和普通
clang 编代价一样（PGO 记的是 clang 进程，被编的代码不加任何 flag），不采白不采。
host 版实测四个库共 314 个 C TU、8 核一分钟内装完（28 MB），aarch64 那份只编本体。
`training/sdl3.sh` 可以单独跑，`--dry-run` 看它要执行什么。

**`makedk.sh` 不在训练链上，它也不是一遍 build。** 它是「把最终的 `llvm-install`
塞进官方 NDK 骨架 + strip + 打 tar」，输入是 build 的产物，几分钟的事。所以在手机上
「先打 NDK 包再跑 android 档」是做不到的——要打就得先在手机上跑完 final build，那才是
真的多一遍。android 训练档要的只是 sysroot，`--sysroot-only` 下现拿现用。

顺序记成一句话：**训练在哪台机器上采 profile，就在那台机器上把该采的档全采完**；
PC 只负责 `PROFILE_FROM=... pgo.sh build`（一遍）→ `makedk.sh`（打包）。PC 上再跑
`round` 才是「跑两遍 build」。

手机上 `scripts/pgo.sh config` 会打印 `commit xxxxxxxx`，和 PC 上那份对一眼就知道
源码是否一致。cernet 镜像我实测过 `llvmorg-19.1.7` 解析到 `cd708029e0b2`，与 GitHub
完全一致，可以放心用。

还有一项容易被忽略：**`llvm-project` 的绝对路径也要一致**。内部链接（`static`、
匿名命名空间）函数的 profile 名里带源码路径，形如
`/root/llvm-project/llvm/lib/Target/AArch64/MCTargetDesc/AArch64ELFStreamer.cpp;_ZN12_GLOBAL__N_...`。
PC 上把源码放在别的目录，这些条目就对不上，计数被静默丢掉（不报错，只是少优化）。
所以 PC 上也用 `/root/llvm-project`；不确定原文是什么就先查：

```bash
pgo-work/train-build-r1/bin/llvm-profdata show --all-functions \
  pgo-work/profdata/round-1.profdata | grep '^  /' | cut -d';' -f1 | sort -u | head -3
```

`llvmorg-19.1.7` 就是 `release/19.x` 分支的末点（19.x 不再出 19.1.8），所以写 tag
不多花任何代价，却省掉「分支后来又动了」的风险。

`mirrors.cernet.edu.cn/llvm-apt/llvm.sh` 也能装 clang-19（`bash llvm.sh 19 -m=<镜像>`），
但它就是把同一行 `deb` 拼出来、key 仍写死官方、默认包里也没有 `libclang-rt-19-dev`
（要加 `--all`，会顺带拉 libc++/libomp/polly 几百 MB），所以脚本没改用它。

`chroot-distro install` 的镜像可以换：`docker.1ms.run`、`dockerproxy.net` 等
（`-n debian` 保证容器名还是 `debian`，后面 `login debian` 不用改）。容器内
Debian 12 的源是 **deb822 格式**（`/etc/apt/sources.list.d/debian.sources`），
改 `/etc/apt/sources.list` 不起作用——`DEBIAN_MIRROR` 两处都处理了。

脚本靠「有没有 `$PREFIX`」判断自己在 Termux 还是已经在 Debian 里：前者只管建容器
和进去，后者只管装依赖。优先用 `chroot-distro`（走内核 chroot，原生速度）；没有才
退到 `proot-distro` 下 rootfs，再用 `chroot` 进（不是 `proot login`，那个慢好几倍）。

`chroot-distro` 有几个同名项目，脚本三种都认：Magisk 模块版（刷 zip，落到
`/system/bin/chroot-distro`，另需 osm0sis 的 BusyBox-NDK）和 pip 版
（`pkg install python && pip install chroot-distro --break-system-packages`，
不是模块）。容器名不是 `debian` 时用 `CD_NAME=` 指定，pip 版要 docker 语法时用
`CD_IMAGE=debian:12`。

注意 `pkg install chroot-distro` **不存在**——官方 main 仓库和 `root-repo` 里都没有
（会报 `Unable to locate package`）。`pkg` 能装的是 `proot-distro`，以及 `proot` 包
自带的 `termux-chroot` 命令：后者是假 chroot，只把 `/usr`、`/etc` 重定向到 `$PREFIX`，
装不了发行版，也换不了 glibc/musl，跟 chroot-distro 不是一回事。

前置三条缺一不可：同一份 llvm-project commit、同版本 clang、同一套 sysroot 与
`OPT_FLAGS`/`TARGETS`。手机侧注意散热、`JOBS` 压到 4、留 **35 GB** 空间
（stage-1 构建目录 10–20 GB + NDK 解包 2.5 GB + CDDA + profile）。

### BOLT（可选，先探再做）

BOLT 的 profile 与具体二进制绑定，必须在 aarch64 上采。本包的宿主工具是静态链接
musl（ET_DYN 无 `PT_INTERP`），是 BOLT 的老难点，所以先花五分钟探：

```sh
scripts/deps-termux-chroot.sh --bolt    # llvm-bolt 有没有、perf_event 给不给用
scripts/bolt.sh probe                   # 改写一份副本并执行 --version，能跑才算数
scripts/bolt.sh apply --data=perf.data  # 正式做；原件备份成 clang.prebold
```

`probe` 不过就放弃，别为此把产物改成动态链接（Termux 没有 musl loader）。

细节、时间预算和失败案例见 [docs/pgo-bolt.md](docs/pgo-bolt.md)。

### 插桩构建第一个链接就失败

症状是 CMake 阶段出现一堆不可能的结果（`Looking for sys/resource.h - not found`、
`dlfcn.h - not found`），然后 `Linking CXX executable bin/llvm-min-tblgen` 报
`cannot find .../libclang_rt.profile.a`。

原因是 `-fprofile-generate` 要链接 profile runtime，而 Debian/Ubuntu 把它拆在单独
的包里，只装 `clang-19` 是不带的。缺了不会直接报错，而是让所有 `try_compile`
静默失败，配出一个特性残缺的 LLVM。

```sh
sudo apt-get install libclang-rt-19-dev     # Fedora: dnf install compiler-rt
```

装完直接重跑 `scripts/pgo.sh round`，脚本会重新 configure（不会复用旧的缓存）。
`scripts/deps-debian.sh` 现在会检查这一项，`pgo.sh` 在训练前也会编一个最小插桩
程序探一次，几十秒就能暴露，不用等五十分钟。

## 仓库结构

```
scripts/
  deps-debian.sh        依赖检查/安装（Debian/Ubuntu，--install / --fetch-musl；非 Linux 直接拒绝）
  fetch-ndk.sh          下载并校验官方 NDK 骨架
  build-llvm-cross.sh   路线 A：x86_64 交叉编译 clang/lld（musl GCC）
  build-llvm-native.sh  路线 B：aarch64 本机原生编译
  pgo.sh                PGO 编排（x86_64 采集 + clang 交叉出包，可续跑；PROFILE_FROM 吃外部 profile）
  deps-termux-chroot.sh Termux + root：建 Debian arm64 chroot 并装齐依赖（--install/--enter/--bolt）
  bolt.sh               BOLT：probe 探可行性、apply 应用 profile（先改写副本并试跑）
  makedk.sh             把编译结果装进官方骨架并打包
  verify.sh             成品自检（静态检查 + CMake/ndk-build 实编，支持 --quick）
training/
  corpus.sh             默认训练语料（模板/STL/诊断密集的 C++）
  cdda.sh               CDDA 三档语料（curses / tiles / android 交叉）
  sdl3.sh               SDL3 语料（tiles 的前置；host 带 image/ttf/mixer，aarch64 只编本体）
  llvm-bootstrap.sh     用插桩 clang 编一遍 LLVM 自身
  README.md             语料选择、时间与磁盘预算
tests/
  fetch-ndk-smoke.sh    fetch-ndk.sh 的离线冒烟测试（假 zip）
  makedk-smoke.sh       makedk.sh 的离线冒烟测试（假 ELF，不需要真 NDK）
  verify-smoke.sh       verify.sh 的离线冒烟测试（假成品包，x86_64 上跑 --quick）
  pgo-smoke.sh          pgo.sh 的离线冒烟测试（假 cmake/clang/llvm-profdata）
  bolt-smoke.sh         bolt.sh 的离线冒烟测试（假 llvm-bolt）
  termux-chroot-smoke.sh 环境判定的离线冒烟测试（非 Termux / 非 aarch64 / 无 rootfs）
  cdda-smoke.sh         cdda.sh 的离线冒烟测试（假 CDDA 树 + worktree）
  sdl3-smoke.sh         sdl3.sh 的离线冒烟测试（假 SDL3 树，真编一个最小库）
  CMakeLists.txt        CMake 工具链冒烟测试
  ndk-build/            ndk-build 冒烟测试（Android.mk + Application.mk）
docs/
  packaging.md          打包步骤与踩过的坑
  cross-build.md        PC 交叉构建的参数与约束
  pgo-bolt.md           PGO / BOLT 计划与跨架构约束
  release.md            发布流程：检查、重打、profile 包、tag、gh release
```

## 已知限制

- **LLVM 版本与官方不是同一个 commit**：r28b 的 clang 是 Android 自己的 fork
  （`clang-r530567d`，`clang --version` 里仍写 19.0.0，带 `+pgo +bolt +lto +mlgo`），
  除了 upstream 的 bugfix 还有 Android 私有补丁（driver 的 16KB page 默认值、libc++ 改动等）。
  本仓库用 upstream `llvmorg-19.1.7`：同一 major、ABI 兼容，NDK 的 sysroot / libc++ /
  `libclang_rt.*` 与编译器版本解耦，日常编译、sanitizer、profile 运行时都能对上
  （`INSTR_PROF_RAW_VERSION` 在 19.1.x 内稳定为 10）。四件套里 **LTO 能做**
  （`LLVM_ENABLE_LTO=Thin`，默认已开），**PGO 要自己跑一遍**（`scripts/pgo.sh round`），
  真正拿不到的是 **BOLT 与 MLGO**，以及 Android 那些私有补丁，属于重打包的固有差距。
- **包偏瘦**：只编了 `clang;lld`，官方包里的这些宿主工具没有对应实现——
  `lldb`、`clangd`、`clang-tidy`、`llvm-bolt`、`merge-fdata`。Gradle/CMake
  常规构建不需要它们，原生调试和 IDE 会受影响。清单以包内
  `MISSING-TOOLS.txt` 为准（它是自动对账出来的，比文档更可靠）。
- **`yasm` 与 `glslc` 不含**：前者用于编译 x86 汇编（ffmpeg 之类），后者用于
  Vulkan/GLSL。两者都是 x86_64 二进制，已从包里删掉；需要它们的项目改用系统
  版本或另想办法。
- **`ndk-build` 依赖系统 `make`**：官方自带的 `prebuilt/<host>/bin/make` 是
  x86_64 的，已删。Termux/Linux 一般都有 `make`；没有的话先装。
- 默认包没有 PGO/LTO，编译器热路径未优化，比官方慢约 25%；`scripts/pgo.sh`
  现在默认带 ThinLTO（对齐官方 `+lto`），PGO 需自己跑一遍 `round`；BOLT 暂缓
  （静态 musl 二进制 + 设备无 perf）。详见 [docs/pgo-bolt.md](docs/pgo-bolt.md)；
- 只做了 r28b（`28.1.13356709`），其他版本需要改版本号并重新打包；
- `source.properties` 保持官方原样，所以 AGP 的 `ndkVersion` 能直接匹配；
  但 clang 的版本串厂商字段是 `Android NDK r28b aarch64 repack`，**不照抄**官方的
  `+pgo +bolt +lto +mlgo` 标记——这几个是官方构建的参数说明，我们的 PGO 要自己跑
  才有，照抄会误导解析版本串的构建系统；
- 仓库**不包含** NDK 二进制（体积和许可都不合适），只提供脚本和发布页产物。

## 相关项目

- [android-sdk-tools](https://github.com/lzhiyong/android-sdk-tools)：aarch64 SDK/NDK 的另一条打包思路；
- [termux-ndk](https://github.com/lzhiyong/termux-ndk)：Termux 场景的 NDK 重打包；
- 官方 NDK：[https://developer.android.com/ndk/downloads](https://developer.android.com/ndk/downloads)。

## 许可证

脚本和文档：Apache-2.0（见 [LICENSE](LICENSE)、[NOTICE](NOTICE)）。
Android NDK 本身由 Google 以 Apache-2.0 发布，本仓库只做宿主工具替换；
产物里的目标侧内容版权归 The Android Open Source Project，原始 NOTICE 保留在包内。
