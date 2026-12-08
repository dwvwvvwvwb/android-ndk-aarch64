# 打包：把 LLVM 装进官方骨架

`scripts/makedk.sh` 做一件事：以 Google 官方 NDK 的**目标侧**为底，换上自编的
**宿主侧**工具。官方包负责 sysroot、libc++、compiler-rt、CMake 脚本、ndk-build
这些不需要重编的部分。

```
makedk.sh <官方NDK目录> <LLVM安装目录> <输出NDK目录>
```

环境变量：

| 变量 | 作用 |
|---|---|
| `PACKAGE=0` | 只出目录不打 tar |
| `PREBUILT=linux-x86_64` | 宿主目录名（故意不改名，原因见下文） |
| `ARCHIVE_TOP=<名字>` | tar 顶层目录 |
| `STRIP_EXTRA=0` | 保留 `opt`/`llc`/`llvm-tblgen` 等 NDK 用不到的工具 |
| `LLVM_COMMIT=<短hash>` | 写进 `BUILD-INFO.txt`；profile 必须和它是同一份源码 |
| `PROFILE=<文件名或URL>` | 写进 `BUILD-INFO.txt`，告诉下载者这是 PGO 包、profile 在哪 |
| `PGO_TRAIN_HOST=<描述>` | 可选，训练宿主（如 `aarch64/Termux`） |

PGO 构建请显式传后三项；不传时 `BUILD-INFO.txt` 会写「未记录 / 未声明」，
别让下载者把 PGO 包当成普通构建。

## 已验证的成品形态（r28b）

- 版本精确为 `28.1.13356709`，`source.properties` 与官方一致，AGP 的
  `ndkVersion` 能直接匹配。
- `toolchains/llvm/prebuilt/` 下目录仍叫 `linux-x86_64`，另加
  `linux-aarch64 -> linux-x86_64`。**不改名**是因为不少工具和构建系统硬编码了
  x86_64 这个 tag；而 `ndk_bin_common.sh` 打完补丁后 `HOST_TAG` 会是
  `linux-aarch64`，于是两边都指得到。
- 宿主工具静态链接 aarch64-musl，Termux（bionic）与 proot（glibc）都能跑。
- `bin/`、`lib/` 顶层无 x86_64 ELF；NDK 的 bash 包装脚本保留。
- 产物含 `MISSING-TOOLS.txt`（与官方逐项对账）和 `BUILD-INFO.txt`。

## 步骤与原因

1. **复制官方骨架**（`cp -a`）。输出目录会先被删掉，所以脚本对 `/`、`$HOME`、
   输入目录本身及其祖先都做了拒绝。
2. **记录官方 `bin/` 清单**，替换之后用来算「少了什么」。
3. **删掉宿主 bin 里的 x86_64 ELF**。判定看 ELF 头和 `e_machine`（偏移 18）：
   只有确实是 x86_64 的才删，bash 包装脚本、符号链接、`*.a` 都留着。官方
   `bin/clang` 在 r28b 里就是真二进制。
4. **覆盖自编 `bin/`**：用 `cp -a --remove-destination`，否则会顺着官方留下的
   符号链接把文件写进别处。然后补齐 `clang-19`、`clang++-19`、`ld.lld`、
   `ld64.lld`、`lld-link`、`wasm-ld`、`llvm-strip`、`llvm-addr2line`——
   LLVM 的 install 规则大部分会给，但漏一个就够呛，所以做成幂等的 `ensure_link`。
   顺手删掉没编进来的组件残留包装（`clang-tidy.sh`、`lldb.sh` 等），免得报
   「找不到 clang-tidy」这种莫名其妙的错。**然后统一 `strip --strip-unneeded`**：
   `ninja install` 不会 strip，带 debug_info 的 clang 有三四百 MB，tar.xz 跟着
   大近一倍，运行时完全用不上。第 6 步自检会拒绝带 `debug_info` 的宿主工具，
   strip 失败（工具不支持 aarch64）时直接报错而不是闷头出个胖包。
5. **覆盖 `lib/`**，删掉**顶层**的 ELF：`libc++.so`、`libLLVM.so` 这些是 x86_64
   宿主运行库，在 aarch64 上加载不了，而宿主工具是静态链接，用不到它们。
   `sysroot/` 和 `lib/clang/` 里是目标侧内容（各 ABI 的 sysroot、运行时、builtins），
   不要动——里面本来就有 `x86_64-linux-android` 的库。
6. **补 `linux-aarch64` 软链 + `python3` shim**：官方 prebuilt 里带的 python 是
   x86_64，替成 `#!/bin/sh; exec python3 "$@"`，用设备的 python。
7. **补宿主架构分支**：`build/tools/ndk_bin_common.sh` 里加
   `aarch64) HOST_ARCH=aarch64;;`。官方只有 `arm64`，而 Linux 内核报的是
   `aarch64`，不加就是 `HOST_TAG=linux-arm64` 找不到目录。锚点不存在时脚本
   **直接报错退出**，不静默跳过。
   另外：`build/ndk-build` 里不需要再单独设一次 `HOST_ARCH`——它紧接着就
   `. ndk_bin_common.sh`，会无条件覆盖，写了也是死代码（早期版本有这一段，已删）。
8. **Termux 宿主识别补丁**：Termux 里 `CMAKE_HOST_SYSTEM_NAME` 是 `Android`
   （虽然 `uname -s` 是 Linux），官方 `android.toolchain.cmake` 只认
   Linux/Darwin/Windows，`ANDROID_HOST_TAG` 为空，编译器路径会退化成
   `prebuilt/bin/clang`。把 `STREQUAL Linux`（以及带引号的写法）改成
   `MATCHES "Linux|Android"`。普通 aarch64 Linux 上这个补丁无副作用。
9. **清外层宿主目录**（早期版本漏掉的部分）：
   - `prebuilt/<host>/bin/{make,yasm,vsyasm,ytasm}` 是真 x86_64 ELF。
     **`make` 要删**：留着它，`ndk-build` 的 `[ -f .../bin/make ]` 会命中，
     然后 exec 一个 x86_64 二进制直接失败；删掉后 `ndk-build` 才会回退到系统
     `make`（脚本逻辑就是：没有 prebuilt make 就 `which make`）。
   - `shader-tools/<host>/{glslc,spirv-*}` 同理删除。Vulkan/GLSL 项目需要的话
     自行准备。
   - `prebuilt/<host>/bin/*.pyz` 是**架构无关**的 python zipapp（`ndk-stack`、
     `ndk-gdb` 靠它），必须保留。也就是说这两个脚本能跑，别把它们一起删了。
   - **不要给外层 `prebuilt/` 加 `linux-aarch64` 软链**。加了之后
     `prebuilt/linux-aarch64/bin/make` 这个路径就「存在」了，而它指向的仍是
     x86_64 的 make，`ndk-build` 反而坏掉。只给 `toolchains/llvm/prebuilt/`
     加软链就行。
10. **自检**：`bin/` 里每个 ELF 必须是 aarch64 且静态链接；四个宿主目录
    顶层不能残留 x86_64 ELF。任一条不满足就非 0 退出，不要发布。
11. **对账 + 元信息**：生成 `MISSING-TOOLS.txt`（官方清单 − 本包清单，
    分 `bin/`、外层 `prebuilt/`、`shader-tools/` 三段）与 `BUILD-INFO.txt`。
12. **打包**：`tar.xz`，保留顶层目录名；输出同名 `.sha256`。

## 体积

`ninja install` 默认会把 `libLLVM*.a` 和头文件一起装到 `lib/`、`include/`。
NDK 用不到这些，两个构建脚本默认带 `-DLLVM_INSTALL_TOOLCHAIN_ONLY=ON` 把它们
挡在安装之外（`lib/clang/19/include` 属于 toolchain，会照常安装）。
万一之后发现缺某个 `.a` 或头文件，`TOOLCHAIN_ONLY=0` 重来即可。

另外 `STRIP_EXTRA=1`（默认）会删掉 `opt`、`llc`、`llvm-tblgen`、`clang-tblgen`
这类 NDK 构建流程用不到的工具。

## 常见失败

| 症状 | 原因 |
| --- | --- |
| `clang: No such file` 或路径里少了版本目录 | 悬空符号链接，重跑 makedk（第 3 步会清 `-xtype l`） |
| `ANDROID_HOST_TAG` 为空 | 第 8 步的 CMake 补丁没生效，看脚本有没有报「补丁未生效」 |
| `.../prebuilt/linux-x86_64/bin/make: cannot execute binary file` | 有人给外层 `prebuilt/` 加了 `linux-aarch64` 软链，见第 9 步 |
| `ndk-build` 提示找不到 make | 系统里没有 make（本包已删官方那份 x86_64 的） |
| `libc++_shared.so` 不在 `libs/arm64-v8a/` | `Application.mk` 里缺 `APP_STL := c++_shared` |
| Gradle 说 NDK 目录不完整 | `source.properties` 被改坏，或 `prebuilt` 目录名被改成 `linux-aarch64` |
| 项目报找不到 `yasm` / `glslc` | 本包不含（x86_64 二进制），见 `MISSING-TOOLS.txt` |
