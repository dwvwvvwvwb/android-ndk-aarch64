# android-ndk-aarch64

在 **aarch64 Linux** 上原生运行的 Android NDK。宿主工具（clang / lld / llvm-*）
换成静态链接的 aarch64-musl 二进制，目标侧（sysroot、libc++、compiler-rt、
CMake 脚本、ndk-build）与 Google 官方包逐字节同源。

面向 Termux、proot 容器、aarch64 服务器和 root 真机，而不是 x86_64 PC 上的
qemu 模拟。

```
Android NDK r28b (28.1.13356709)
clang 19.0.0 · lld · 静态 aarch64-musl 宿主工具
解包即用，AGP / CMake / ndk-build 三条入口都验证过
```

## 现状

| 项目 | 状态 |
| --- | --- |
| r28b 宿主工具替换 + 打包 | 已验证，产出 286M `tar.xz` |
| clang 版本串 / 目标 ABI | 已验证 |
| CMake 工具链（arm64 PIE） | 已验证 |
| `ndk-build`（`libhello.so` + `libc++_shared.so`） | 已验证 |
| 性能 | 比官方 clang 慢约 25%，**尚无 PGO/BOLT** |
| lldb / clangd / clang-tidy / bolt | 不包含（只编了 clang + lld） |

## 安装

```sh
tar -xf android-ndk-r28b-aarch64.tar.xz
# 按版本号命名放进 SDK，Gradle 的 ndkVersion 才能找到：
mv android-ndk-r28b* "$ANDROID_HOME/ndk/28.1.13356709"
```

或者放任意位置，用环境变量指过去：

```sh
export ANDROID_NDK_HOME=$PWD/android-ndk-r28b
```

## 自己构建

非特指时用 **路线 A**：在 x86_64 PC 上交叉编译，十几到二十分钟。
路线 B 是在 aarch64 本机直接编，已走通但慢（`-j5` 约 4 小时），适合没有 PC 的场合。

两条路线都产出“LLVM 安装目录”，之后都走同一个打包步骤：

```sh
scripts/fetch-ndk.sh            # 下载并校验官方 r28b（骨架）
scripts/makedk.sh <官方NDK> <LLVM安装目录> out/android-ndk-r28b
scripts/verify.sh out/android-ndk-r28b
```

### 路线 A：x86_64 PC 交叉（推荐）

需要 musl.cc 的 `aarch64-linux-musl-cross` 交叉 GCC，以及宿主的 LLVM 19
`llvm-tblgen-19` / `clang-tblgen-19`（tablegen 必须在宿主上运行）。

```sh
scripts/build-llvm-cross.sh /path/to/llvm-project
# 默认装到 ./llvm-install；环境变量 SRC / BUILD / PREFIX / JOBS 可覆盖
```

完整参数与踩坑见 [docs/cross-build.md](docs/cross-build.md)。

### 路线 B：aarch64 本机原生（已走通的旧路线）

当前已发布包就是这样编出来的：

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

## 打包与验证

```sh
scripts/makedk.sh <官方NDK目录> <LLVM安装目录> <输出目录>
```

它做的事、以及每一步为什么：

1. 以官方 r28b 为基础复制一份，保留官方目标侧文件；
2. 删掉 `toolchains/llvm/prebuilt/linux-x86_64/bin` 里的 x86_64 ELF，
   但**保留 NDK 的 bash 包装脚本**；
3. 把自编的 `bin/`、`lib/` 覆盖进去，删掉 `lib/` 顶层残留的 x86_64 宿主运行库
   （`libc++.so`、`libLLVM.so` 之类，宿主工具是静态的用不到），补
   `clang->clang-19`、`ld.lld/lld-link/wasm-ld->lld`、`llvm-strip->llvm-objcopy`
   等符号链接，清掉悬空链接；
4. 加 `prebuilt/linux-aarch64 -> linux-x86_64` 符号链接，AGP 和 CMake 两边的
   host tag 都能识别；
5. 给 `build/tools/ndk_bin_common.sh`、`build/ndk-build` 补 `aarch64` 宿主分支；
6. 修和 Termux 相关的 `CMAKE_HOST_SYSTEM_NAME == "Android"` 识别问题；
7. 自检：`bin/`、`lib/` 顶层出现 x86_64 ELF 就失败，`bin/` 里出现动态链接的
   宿主工具也失败（`sysroot/`、`lib/clang/` 里的 x86_64 目标库不算）。

细节和完整坑位表见 [docs/packaging.md](docs/packaging.md)。
产物按 `tar.xz` 发布，顶层目录由 `ARCHIVE_TOP` 决定，默认与输出目录同名。

## 仓库结构

```
scripts/
  fetch-ndk.sh          下载并校验官方 NDK 骨架
  build-llvm-cross.sh   路线 A：x86_64 交叉编译 clang/lld
  build-llvm-native.sh  路线 B：aarch64 本机原生编译
  makedk.sh             把编译结果装进官方骨架并打包
  verify.sh             成品自检（版本串 / x86_64 残留 / CMake / ndk-build）
tests/
  CMakeLists.txt        CMake 工具链冒烟测试
  ndk-build/            ndk-build 冒烟测试（Android.mk + Application.mk）
docs/
  packaging.md          打包步骤与踩过的坑
  cross-build.md        PC 交叉构建的参数与约束
  pgo-bolt.md           PGO / BOLT 计划与跨架构约束
```

## 已知限制

- 没有 PGO/BOLT，编译器热路径未优化，比官方慢约 25%；
- 不含 lldb / clangd / clang-tidy / bolt；
- 只做了 r28b（28.1.13356709），其他版本需要改版本号和重新打包；
- `prebuilt/lib` 顶层的 x86_64 宿主运行库被删（宿主工具全是静态的），
  `sysroot/` 和 `lib/clang/` 这类目标侧内容原样保留；
- 仓库**不包含** NDK 二进制（体积和许可都不合适），只提供脚本和发布页产物。

## 相关项目

- [android-sdk-tools](https://github.com/lzhiyong/android-sdk-tools)：aarch64
  SDK/NDK 的另一条打包思路；
- [termux-ndk](https://github.com/lzhiyong/termux-ndk)：Termux 场景的 NDK 重打包；
- 官方 NDK：<https://developer.android.com/ndk/downloads>。

## 许可证

脚本和文档：Apache-2.0（见 [LICENSE](LICENSE)）。
Android NDK 本身由 Google 以 Apache-2.0 发布，本仓库只做宿主工具替换。
