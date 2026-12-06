# 训练语料

PGO 记录的是 **clang 进程自己** 的执行轨迹。所以「训练」= 用插桩 clang 去编一堆
真实代码，编出来的东西能不能跑、对不对，跟 profile 一点关系都没有。

这就是为什么下面这些 workload 全都只编不跑：真正被采样的是几千次 `clang -c`，
不是它们的产物。

## 三档语料

| 脚本 | 内容 | 时间（12 核） | 增量磁盘 |
|---|---|---|---|
| `corpus.sh`（默认） | 合成 52 次编译，覆盖模板/STL/诊断 | 5–10 min | < 1 GB |
| `llvm-bootstrap.sh` | 用插桩 clang 再编一遍 LLVM/Clang 自身 | 60–90 min | 15–20 GB |
| `cdda.sh` | 编 Cataclysm-DDA 三个配置 | 90–160 min | 10–13 GB |
| `sdl3.sh` | 编 SDL3（host 带 image/ttf/mixer，aarch64 只编本体） | 1–2 min | < 1 GB |

三档的收益不是线性的：`corpus.sh` 就能吃掉大部分该吃的热路径，真实项目主要是
把「大文件的模板深度实例化」「超大 TU 的寄存器分配」「诊断格式化」补上。
只跑 `corpus.sh` 的包也能发，加真实项目是锦上添花。

## 为什么要有 aarch64 目标的语料

这个 NDK 的 clang 跑在 x86_64 上，产出的却是 aarch64 代码。PGO 优化的是这个
clang 可执行文件，它干活时要走的路径分两半：

- **前端**（词法、语义、模板实例化、诊断）：与目标架构无关；
- **后端**（指令选择、寄存器分配、调度、汇编输出）：按 `--target` 走，只有编
  aarch64 目标时才进入 aarch64 那一套。

默认 `corpus.sh` 编的是 x86_64 host 目标 —— 前端覆盖到了，但训的是 x86_64 后端，
而这个 NDK 根本不编 x86_64。所以**喂它 aarch64 目标的编译才是最贴真实用途的**，
比多编一份 x86_64 值钱得多。

`corpus.sh` 现在会在 `SYSROOT` 可用时，用同一批代码以
`--target=$TARGET_TRIPLE --sysroot=$SYSROOT` 再编一遍（`pgo.sh` 自动把这两个变量
传进去）。这套 sysroot 就是最终交叉构建用的 musl 那套，路径已被最终 build 验证过，
不必碰 NDK 的 libc++ 那堆额外参数；失败只 warn，不影响 host 那遍。

## CDDA 三档

`training/cdda.sh` 对应上游 `doc/c++/COMPILING.md`：

```sh
CDDA_SRC=~/Cataclysm-DDA CDDA_MODES=curses,tiles scripts/pgo.sh round
```

| 配置 | 怎么编 | 说明 |
|---|---|---|
| `curses` | `make RELEASE=1 LOCALIZE=0` | 一千多个 TU，性价比最高，**建议至少跑这档** |
| `tiles` | `make TILES=1 SOUND=1 RELEASE=1` | 需要 SDL3 ≥ 3.4.0；缺了自动跳过，不影响结果 |
| `android` | `--target=aarch64-linux-android24` + `TILES=1 SOUND=1` + NDK sysroot | 上游 android 只有 tiles 这一种编法；链接过不了，编过一批 TU 就够 |

`android` 档只读 NDK 的 `sysroot`（头文件 + 目标 `.so/.a`，纯数据），NDK 里的
`clang`/`llvm-tblgen` 一个都不会被执行 —— 所以 `scripts/fetch-ndk.sh --sysroot-only`
解出来的 1GB 目录就够，不需要先在手机上打出 aarch64 NDK 包（`makedk.sh` 的输入
恰恰是 build 的产物，它只能排在最后）。

它同时要 **SDL3 的头文件**：上游 `android/app/build.gradle` 编的是 tiles 版，源码里
`system_locale.cpp`、`uilist.cpp` 在 `__ANDROID__` 下会 include `sdl_wrappers.h`（要
SDL3 头）并调 `GetAndroidJNIEnv()`（声明藏在 `sdltiles.h → sdl_wrappers.h`，只有
`TILES=1` 才进得来）。所以 android 档必须 `TILES=1 SOUND=1`；头文件与架构无关，直接
用宿主那份 SDL3 前缀，缺了（pkg-config 找不到 `sdl3` 等）就跳过这一档。

唯一的例外是**链接**：交叉到 android 时 clang 强制 `--rtlib=compiler-rt`，要
`libclang_rt.builtins` 和 `libunwind`，自编译的 clang 资源目录里没有。`cdda.sh`
会从 NDK 的 `lib/clang/*/lib/linux/` 把这两样链成 clang 要的名字；`--sysroot-only`
的骨架没有它们，所以那一档只能编、链接会失败 —— profile 照样采到。

几个实现上的取舍：

- **每种配置一个 git worktree**。CDDA 是原地 make 构建，三档的 `obj/` 不能复用
  （你说的没错，编译缓存基本不通用），worktree 让它们互不干扰，又只多出源码文本。
- **android 档允许失败**。交叉链接要 SDL3-android 的预编译库，本来就不可能过；
  但 profile 只关心 clang 编 TU 的时候跑了哪些代码，编到哪算哪。
- **aim 是 `$(OBJS)`，不是 `all`**。`all` 附带 `style-json`（`json_formatter.cgi`）和
  `zzip`，这两个是「在本机跑」的小工具；用交叉 clang 编出来是 android 二进制，
  在 Termux 上执行会报 `cannot locate symbol _ZTTNSt6__ndk1...`，几百条干扰。
  android 档因此显式 `make cataclysm-tiles ... LINTJSON=0 ASTYLE=0 TESTS=0`。
- **android 档清空 `WARNINGS`/`CXX_WARNINGS`**。上游 android 走 CMake，不带这套
  `-Werror`；JNI 那几处 `( JNIEnv * )GetAndroidJNIEnv()` 本来就过不了
  `-Wold-style-cast`。采 profile 不该被风格警告中断，直接把这两组置空。
- **不跑产物**。`cataclysm` 跑起来记录的是 cataclysm 的 profile，对 clang 的
  profile 没有任何贡献，纯属浪费时间。

依赖：`scripts/deps-debian.sh --cdda --install`。

## SDL3

`training/sdl3.sh` 编 SDL3 本身，给 CDDA 的 `tiles` 档铺路：

```sh
# 默认 ~/SDL；同级目录有 SDL_image / SDL_ttf / SDL_mixer 就一起编
training/sdl3.sh --src ~/SDL --prefix /opt/sdl3
training/sdl3.sh --src ~/SDL --target android --ndk ~/android-ndk-r28b --prefix /opt/sdl3-arm64
```

| 目标 | 编什么 | 为什么 |
|---|---|---|
| `host` | SDL3 + SDL3_image + SDL3_ttf + SDL3_mixer | `tiles` 要 ≥ 3.4.0，bookworm 没有；装好后 `PKG_CONFIG_PATH=<prefix>/lib/pkgconfig` 就能编 tiles。image/ttf 是 `TILES=1` 要的，mixer 是 `SOUND=1` 要的 |
| `android` | 只 SDL3 本体 | 覆盖 `Target/AArch64`；image/ttf 交叉要 freetype/harfbuzz，不值 |

为什么这一份值得记进语料：`tiles` 一定要链接 SDL3，所以这遍编译**本来就跑不掉**；
PGO 采的是 clang 进程，被编的代码不加任何 flag，所以用插桩 clang 编和普通 clang
编代价完全一样 —— 不采白不采。host 实测四个库共 314 个 C TU、8 核一分钟内
（28 MB），mixer 自带 stb_vorbis/dr_flac/dr_mp3/timidity，不用额外系统解码器。

几个构建上的取舍：

- **只用 dummy 后端**。训练只编不跑，`-DSDL_UNIX_CONSOLE_BUILD=ON` 加关掉
  X11/Wayland/KMSDRM/ALSA/PipeWire，不依赖任何图形/音频头文件。
- **纯 C 项目不传 `CMAKE_CXX_*`**，否则 CMake 会打一句「variables were not used」。
- **SDL3_ttf 关掉 harfbuzz / plutosvg**。默认 `SDLTTF_HARFBUZZ=ON`，系统有
  harfbuzz 就把 `hb_*` 静态编进 `.a`；而 CDDA 的 `tests` 目标只链 `cataclysm.a`，
  补不上 `-lharfbuzz`，于是 `cata_test` 一片 undefined reference。这两个库只影响
  文字整形和彩色 emoji，对采 profile 没有意义。
- **android 版不装给 CDDA 用**。那一份只为了让 aarch64 后端跑一遍；
  `tiles` 的交叉链接本来就过不了（见上）。

## LLVM 自举

```sh
scripts/pgo.sh round                       # 自举默认就开着
LLVM_BOOTSTRAP=0 scripts/pgo.sh round      # 想省时间再关
```

这是官方发布版的训法，覆盖最全（尤其后端和 MC 层），但也是最费时间的一档。
只编 `clang` 目标，后端跟随 `TARGETS`（再补本机后端），大约 60–90 分钟。

**后端必须跟最终产物一致**。自举时 `-DLLVM_TARGETS_TO_BUILD` 决定「编译 LLVM
源码里的哪些后端」，也就决定会执行插桩 clang 的哪部分后端代码。如果最终包只带
`AArch64;ARM`，你却让自举编 X86，那采到的 X86 后端 profile 在最终二进制里
根本匹配不到，纯属白采。脚本默认继承 `TARGETS` 并补上本机后端（不补的话
LLVM 的 CMake 会把 `LLVM_DEFAULT_TARGET_TRIPLE` 置空），`BOOTSTRAP_TARGETS`
可显式覆盖。

如果时间只够跑一次，优先 `corpus.sh + cdda.sh curses`，不要一上来就自举。

## 磁盘与中断恢复

两轮 + 全语料，`pgo-work/` 峰值约 **80–100 GB**：

```
train-build-r1/  25–35 GB   插桩 LLVM 构建
cdda-r1/         10–13 GB   三档源码树 + obj
profdata/         1–2 GB
build-cross/     20–25 GB   最终 PGO 交叉构建
llvm-install-pgo/ 3–5 GB
```

每个阶段完成写 `pgo-work/stamp/<名字>.done`，中断后重跑同一条命令会跳过已完成
部分。空间紧张时 `scripts/pgo.sh prune` 只删中间构建目录，profile 和 stamp 保留。

## PGO 跑完之后还能加语料吗

能，而且不用从插桩 clang 重来。前提只有一条：**复用同一个插桩 clang**。

插桩点哈希是在编译插桩产物时确定的。只要插桩 clang 重编过（换了源码、换了
编译选项、换了 CMake 配置），哈希就变了，旧的 profraw 混进去是垃圾数据。所以
追加必须落在同一份 `train-build-r1` 上 —— `append` 就是干这个的。

```sh
# 前提：pgo-work/train-build-r1 还在（没被 prune 删掉）
scripts/pgo.sh append          # 用同一份插桩 clang 再跑一遍，profile 累加
scripts/pgo.sh build
```

`CDDA_SRC` / `CDDA_MODES` 默认已指向 `~/Cataclysm-DDA` 的三档；要临时换项目或
只跑某一档，照旧在前面加 `CDDA_SRC=... CDDA_MODES=...`。

成本只有「新增语料的编译时间 + merge + 最终构建」，省掉最贵的插桩 clang 重编
（1–1.5 小时）。profile 之所以能累加：`%m` 按模块签名分文件，runtime 打开已存在
的文件会先读入再合并，重跑不会丢掉已有覆盖。

两个注意点：

- CDDA 的 worktree 默认复用（make 增量），只编改动的文件；想强制全量重编加
  `CDDA_FRESH=1`，否则新语料带来的编译量可能少得可怜。
- 已经 `prune` 掉 `train-build-r1` 就没法 append 了，只能 `round` 重来。
- `round --rounds N` 不再重新插桩（clang 不允许插桩与应用 profile 同时进行），
  它只是把语料跑 N 遍。同一份语料跑两遍对 PGO 没有额外收益，默认 1 就够。

## 换成自己的 workload

任何可执行脚本都行，遵守两条约定：

1. 用 `$CLANG` / `$CLANGXX`（pgo.sh 指向插桩过的 clang）编译；
2. 编**真实项目**，别只跑 `--version`，否则 profile 里几乎没有有效计数。

```sh
TRAIN=./my-workload.sh scripts/pgo.sh round
```

`LLVM_PROFILE_FILE` 由 pgo.sh 统一设成 `<profiles>/%m.profraw`：同一二进制的
所有进程写同一个文件，runtime 内部加锁在线合并。别改成 `%p` —— CDDA 一轮就是
上万次 clang 调用，`%p` 会生成上万个几 MB 的 profraw，merge 能跑一小时。
