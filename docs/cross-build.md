# 路线 A：x86_64 PC 交叉编译

手机原生编要 1.5–4 小时，PC 交叉 `-j$(nproc)` 通常十几到二十分钟，
是更合适的日常路线。不在这条路线上的机器也可以只用来打包。

## 工具链

- 交叉 GCC 用 musl.cc 的 `aarch64-linux-musl-cross`：它在 x86_64 上运行，
  产出**静态 aarch64-musl** 二进制。不要再用 zig cc/zig c++：zig 的链接器
  在 `-Bsymbolic-functions`、`libclang-cpp.so` 这类场景有毛病，历史上要靠
  跳过整个 clang 共享库来绕。
- tablegen 必须跑在宿主上，且版本与源码对齐（r28b 对应 LLVM 19）：

  ```sh
  -DLLVM_TABLEGEN=$(command -v llvm-tblgen-19) \
  -DCLANG_TABLEGEN=$(command -v clang-tblgen-19)
  ```

  不指定时 CMake 会试图运行目标架构的 `llvm-tblgen`（在 x86 上直接失败），
  版本不对则生成的 `.inc` 不兼容，报错点会离真正原因很远。

## 关键 CMake 参数

```sh
-DCMAKE_SYSTEM_NAME=Linux
-DCMAKE_SYSTEM_PROCESSOR=aarch64
-DCMAKE_C_COMPILER=<prefix>/aarch64-linux-musl-gcc
-DCMAKE_CXX_COMPILER=<prefix>/aarch64-linux-musl-g++
-DLLVM_TARGETS_TO_BUILD=AArch64
-DLLVM_TARGET_ARCH=AArch64
-DLLVM_ENABLE_PROJECTS="clang;lld"
-DLLVM_INCLUDE_TESTS=OFF
-DLLVM_BUILD_STATIC=ON
-DLLVM_ENABLE_PIC=OFF
-DCMAKE_EXE_LINKER_FLAGS=-static
-DLLVM_ENABLE_LTO=OFF
```

`scripts/build-llvm-cross.sh` 已包含以上全部参数和完整性检查。

## 源码版本

上游 llvm-project 提交 `3b5e7c83a6e226d5bd7ed2e9b67449b64812074c`
（r28b 对应的 LLVM 19 基线）。`android.googlesource.com` 在国内常常不可达，
所以没有 Android 的 cherry-pick；版本串里的
`Android (13324770, +pgo, +bolt, +lto, +mlgo, based on r530567d)` 是
`-DCLANG_VENDOR` 写进去的，保证和官方 NDK 的 `__clang_version__` 一致。

## 交叉编译时容易踩的点

| 现象 | 处理 |
| --- | --- |
| CMake 报不能运行 `llvm-tblgen` | 显式传 `-DLLVM_TABLEGEN` / `-DCLANG_TABLEGEN` |
| tablegen 段错误或 `.inc` 语法错 | 宿主 tablegen 版本与源码不一致 |
| 链接出动态依赖 glibc | `-DCMAKE_EXE_LINKER_FLAGS=-static` 漏了 |
| `libclang-cpp.so` 链接失败 | 用了 zig 链接器；换真交叉 GCC，或 `-DBUILD_SHARED_LIBS=OFF` 只出静态 |
| 产物里带 x86 指令 | 忘了 `CMAKE_SYSTEM_PROCESSOR`，CMake 当成本机编 |
