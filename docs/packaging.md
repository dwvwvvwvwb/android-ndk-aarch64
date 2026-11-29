# 打包：把 LLVM 装进官方骨架

`scripts/makedk.sh` 做一件事：以 Google 官方 NDK 的**目标侧**为底，
换上自编的**宿主侧**工具。官方包负责 sysroot、libc++、compiler-rt、
CMake 脚本、ndk-build 这些不需要重编的部分。

## 已验证的成品形态（r28b）

- 版本精确为 `28.1.13356709`，`source.properties` 与官方一致，AGP 的
  `ndkVersion` 能直接匹配。
- `toolchains/llvm/prebuilt/` 下目录仍叫 `linux-x86_64`，另加
  `linux-aarch64 -> linux-x86_64`，AGP/CMake 两边 host tag 都认。
  不改成 `linux-aarch64` 是因为不少工具和构建系统硬编码了 x86_64 这个 tag。
- 宿主工具静态链接 aarch64-musl，Termux（bionic）与 proot（glibc）都能跑。
- `bin/`、`lib/` 内无 x86_64 ELF；NDK 的 bash 包装脚本保留。
- 产物 `tar.xz`，顶层目录默认与输出目录同名（`ARCHIVE_TOP` 可覆盖）；
  r28b 的已发布包约 286M。
- 验证过：clang 版本串、CMake 工具链编 arm64 PIE、`ndk-build` 产出
  `libhello.so` + `libc++_shared.so`。

## 步骤与原因

1. **复制官方骨架**，只动 `toolchains/llvm/prebuilt/<host>/`。
2. **删掉宿主 bin 里的 x86_64 ELF**，但保留文本包装脚本：官方 `bin/clang`
   在部分版本里是 bash wrapper，直接按 ELF 特征判断，只删真的二进制。
3. **覆盖自编 `bin/`、`lib/`**：用 `cp -a --remove-destination`，否则会顺着
   官方留下的符号链接把文件写进别处。
   然后删掉 `lib/` **顶层**的 ELF：`libc++.so`、`libLLVM.so` 这些是 x86_64
   宿主运行库，在 aarch64 上加载不了，而宿主工具都是静态链接，用不到它们。
   `sysroot/` 和 `lib/clang/` 里是目标侧内容（各 ABI 的 sysroot、运行时），
   不要动——里面本来就有 `x86_64-linux-android` 的库，那是给 x86_64 ABI 用的。
4. **清悬空符号链接**：`find bin -xtype l -delete`。官方包里有指向
   `clang-19`、`lld` 的链接，覆盖后可能悬空。
5. **补符号链接**：
   - `clang -> clang-19`、`clang++ -> clang-19`
   - `ld.lld`、`lld-link`、`ld64.lld`、`wasm-ld -> lld`
   - `llvm-strip -> llvm-objcopy`
   - `llvm-addr2line -> llvm-symbolizer`
6. **`python3` 用 shim**：官方 prebuilt 里带 x86_64 python，替成
   `#!/bin/sh; exec python3 "$@"`，用设备的 python。
7. **补宿主架构分支**：
   - `build/tools/ndk_bin_common.sh`：加 `aarch64) HOST_ARCH=aarch64;;`
   - `build/ndk-build`：`uname -m` 为 aarch64 时 `export HOST_ARCH=aarch64`
8. **Termux 宿主识别补丁**：Termux 里 `CMAKE_HOST_SYSTEM_NAME` 是 `Android`
   （虽然 `uname -s` 是 Linux），官方
   `build/cmake/android.toolchain.cmake` 与 `android-legacy.toolchain.cmake`
   只认 Linux/Darwin/Windows，`ANDROID_HOST_TAG` 为空，编译器路径会退化成
   `prebuilt/bin/clang`。把 `STREQUAL "Linux"` 改成 `MATCHES "Linux|Android"`。
   普通 aarch64 Linux 上这个补丁无副作用。
9. **自检**：
   - 扫 `bin/`、`lib/` **顶层**，有 x86_64 ELF 就失败（不要递归进 sysroot）；
   - `bin/` 里的 ELF 必须全部静态链接，否则在 aarch64 上缺运行库会跑不起来。
10. **打包**：`tar.xz`，保留顶层目录名；输出 MD5 / SHA256。

## 常见失败

| 症状 | 原因 |
| --- | --- |
| `clang: No such file` 或路径里少了版本目录 | 悬空符号链接，重跑第 4 步 |
| `ANDROID_HOST_TAG` 为空 | 第 8 步的 CMake 补丁没生效 |
| `ndk-build` 找不到 `prebuilt/linux-x86_64/bin/make` | 第 7 步 `HOST_ARCH` 没设上 |
| `libc++_shared.so` 不在 `libs/arm64-v8a/` | `Application.mk` 里缺 `APP_STL := c++_shared` |
| Gradle 说 NDK 目录不完整 | `source.properties` 被改坏，或 `prebuilt` 目录名被改成 `linux-aarch64` |
