# 变更记录

## 2026-12-10（发布说明改写为 r28b-aarch64.2）

- `RELEASE-NOTES.md` 按实际发布的包重写：新增「相对 .1 的变化」（triple、`-g0`、
  真正 strip、PGO 信息并入），新增「性能」一节，写入同机对比 lzhiyong clang 21 的
  TU 级数据；BOLT 那条从「未定」改成「AArch64 无 instrumentation/LBR，采不到 profile」
- `README.md`「现状」表同步：发布产物、性能、PGO、BOLT 四行不再是旧状态，
  「不提供下载」的警告块改为指向 Release
- `docs/release.md` 的 tag 例子改成 `TAG=r28b-aarch64.<序号>`，发布前要核对的数据
  清单补全（mismatch 计数、性能表、解包体积）

## 2026-12-09（修 makedk 的 strip 一个都没生效）

- `pick_strip` 原来只看「有执行位」：包内 `PREB/bin/llvm-strip` 是 aarch64 ELF，
  在 x86_64 上 exec 直接 `ENOEXEC`，于是所有 `strip` 静默失败、包照样带 debug_info。
  现在候选必须 `--version` 真跑通；顺序改为宿主 `llvm-strip`（跨架构）优先，
  并补 `/usr/lib/llvm-*/bin/llvm-strip`；包内那份排到最后（aarch64 本机打包才用得上）
- strip 失败时打印第一条错误，不再只说「可能不支持 aarch64」
- `makedk-smoke` 49 → 51

## 2026-12-08（钉住 target triple、清掉 -g，makedk 补 strip）

发出去的包里 `clang-19` 是 `with debug_info, not stripped`，`clang --version`
显示 `Target: unknown`。三件事分开修：

1. **`-g` 从哪来**：CMake 用宿主 shell 的 `CFLAGS`/`CXXFLAGS` 初始化
   `CMAKE_C_FLAGS`/`CMAKE_CXX_FLAGS`，环境里带 `-g` 就会一路进最终构建。
   `-O2` 会被后面的 `-O3` 顶掉，`-g` 没有对应关闭项，于是二进制作大两三倍。
   训练、自举、最终三处现在都显式传 `-g0`。
2. **`Target: unknown`**：最终构建在 x86_64 上交叉到 aarch64，host 后端（X86）
   不在 `TARGETS` 里，LLVM 判定「本机后端没编」就把 `LLVM_DEFAULT_TARGET_TRIPLE`
   置空。显式传 `LLVM_HOST_TRIPLE` / `LLVM_DEFAULT_TARGET_TRIPLE`（默认
   `$TARGET_TRIPLE`，两段式自动补成 `aarch64-unknown-linux-musl`）。
3. **makedk 从来不 strip**：install 产物原样进包。新增 `strip_host_elfs`
   （优先包内 `llvm-strip`，其次系统 `strip`），第 6 步自检拒绝带 `debug_info`
   的宿主工具，`verify.sh` 拒绝 `Target: unknown`。

- `pgo-smoke` 89 → 93（`-g0` 三处、两个 triple）
- `makedk-smoke` 45 → 49（只 strip aarch64 ELF，跳过链接与目标侧内容）

## 2026-12-07（发布说明的 CDDA 语料补上 curses 档）

上一条补了自举，CDDA 还是写成「tiles + android 两档」。实际跑的是三档，`curses`
那档 TU 最多（原生 aarch64、ncursesw），前端计数主要来自它；只写 tiles/android
等于把最厚的一份语料省了。

- `RELEASE-NOTES.md`：表格 + 语料表都改成 `curses` / `tiles` / `android`
- `docs/release.md`：档位说明，并点出各档贡献的是哪部分

## 2026-12-07（发布说明补全训练语料：漏了 LLVM 自举）

RELEASE-NOTES 原先把语料写成「CDDA tiles/android + SDL3」，漏掉合成 C++ 语料和
LLVM 自举。后者不是补充项：后端指令选择、寄存器分配、MC 这些代码只有「自己编自己」
时才会跑到，删掉它 profile 就只剩前端覆盖。改成四路清单并说明为什么自举不能省。

- `RELEASE-NOTES.md`：表格一行 + 「关于 PGO」展开成语料表
- `docs/release.md`：打 profile 包时提醒四路都要写进说明

## 2026-12-07（发布流程收拢成文档，PGO 信息并入发布说明）

发布这件事原来散在 README、`docs/packaging.md` 和对话里，真到打 tag 时还得回头找。
收成两份：

- `docs/release.md`：检查（含真机 `verify.sh` 不加 `--quick`）→ 重打主包（带
  `ARCHIVE_TOP` 和三个 PGO 变量）→ 打 profile 包（发**原始** profdata）→ 填说明 →
  tag → `gh release` → 换机器回验，附常见坑表；
- `RELEASE-NOTES.md`：发布说明成品，PGO 训练方式、跨宿主损耗、profile 复用方法
  直接写进去，不再单独出 `PGO-INFO.txt`；
- README：打包产物段和仓库结构指向这两份，`BUILD-INFO.txt` 的描述补上 commit/PGO。

## 2026-12-07（打包时把 PGO 指纹写进 BUILD-INFO）

`makedk.sh` 只拿到 LLVM 安装目录，看不到 `pgo.sh` 的 WORK，所以 PGO 信息只能显式
传。新增 `LLVM_COMMIT` / `PROFILE` / `PGO_TRAIN_HOST`，`BUILD-INFO.txt` 里写清是不是
PGO 包、profile 在哪、配套哪个 LLVM commit；没传就写「未记录 / 未声明」，别让下载者
把 PGO 包当成普通构建。顺手修了无参数时帮助信息越过注释、打印到 `die()` 函数体的
老问题（`sed 2,17` → 截到 `set -euo`）。

- `makedk-smoke` 41 → 45（三个新字段、不传时的「未声明」）
- README / `docs/packaging.md`：打包命令示例带上 PGO 变量

## 2026-12-07（profile 里多个源码根：逐个映射，别再整体放弃）

54 号只处理「一个缺失根」。`llvm-project` 与 `compiler-rt` / `libcxx` 分开克隆时，
两份绝对路径都在本地符号名里，旧逻辑 `nbad>1` 就整体不改写，只打一条警告 ——
结果和「PGO 没生效」一模一样，还不报错。

- 每个缺失根各自映射，默认都落 `LLVM_SRC`；不是同一棵树时用
  `PROFILE_ROOT_MAP="旧=新 旧2=新2"` 逐个指定，没写到的仍落 `LLVM_SRC`；
- 根之间嵌套（短根是长根的父目录）按**最长前缀**匹配，不会把 `llvm/` 的行算到
  短根头上、多套一层；
- 多个根都落同一个 `LLVM_SRC` 且没给 `PROFILE_ROOT_MAP` 时明确提示，因为这种
  情况多数是配错了；
- relocated 副本旁边存映射表指纹：换过 `LLVM_SRC` 后不再复用旧副本（文件名相同、
  内容却是上一套映射，这次真的会编坏）；
- 顺带修「根是否存在」的判法：原来只看根目录本身，而 `compiler-rt` 独立克隆时根
  是它的**父目录**（`/root`、`/home/u`），几乎总存在，于是直接判「路径都对得上」，
  一条都不改写。改成看 `<根>/<锚点>` 是否存在；
- 自验从「新名是否以旧根开头」改成「旧名集合 ∩ 新名字集」：短根是长根的父时
  （`/root` 与 `/root/llvm-project`），新路径本来就落在旧根下面，前缀判法会误判；
- 顺带：名字表只 `show` 一次落盘复用，不再每个根各跑一遍。

- `pgo-smoke` 74 → 89（多根、嵌套前缀、`PROFILE_ROOT_MAP` 部分指定、换源不复用）
- `docs/pgo-bolt.md` / README：写清「对外发原始 profile，不发 relocated」
- 用真 `llvm-profdata` 验过：两个根（`/tmp/vt/llvm-project` + `/tmp/vt`）都改写成功，
  relocated 里旧名清零、新名就位；换 `PROFILE_ROOT_MAP` 后第二次运行直接复用

## 2026-12-06（源码路径不一致：直接改写 profile，别去动 /root）

53 号只是把「profile 里的路径和本机对不上」这件事报出来，给的修法是
`sudo ln -s` + `chmod 711 /root`。`chmod 711 /root` 确实难看，重新克隆也是一遍
全量下载。改成不改动文件系统：

- `llvm-profdata show --all-functions` 找出带绝对路径的内部链接函数，
  生成 `旧名 新名` 映射表，`llvm-profdata merge --remapping-file` 出一份
  `<WORK>/profdata/round-N.relocated.profdata`，原文件不动；
- 改完再 `show` 一遍，旧前缀还有残留（说明名字格式和预期不同）就删掉改好的
  那份、退回原文件，并说明只能靠软链接 —— 不拿一份半残的 profile 去编一小时；
- 认根不认分隔符：本地符号名在不同版本里有 `/路径;名字` 和 `/路径:名字` 两种，
  用「最后一个 `/llvm/`、`/clang/` 锚点」切，两种都吃；
- `PGO_RELOCATE=0` 只检查不改写，`PGO_CHECK_PATHS=0` 连检查都跳过。

用真 llvm-profdata 验过：映射表两列、改名后旧前缀 0 条、新前缀 2 条。

- `pgo-smoke` 70 → 74（自动改写、改用 relocated 那份、映射表格式、两个开关）
- README / `docs/pgo-bolt.md`：PC 侧改成 `LLVM_SRC=... pgo.sh build`，删掉 sudo 那段

## 2026-12-06（跨机器用 profile：源码路径要对上，旧的 WORK 会假装编过）

手机（`/root/llvm-project`）采的 profile 拿到 PC（`/home/xxx/llvm-project`）上构建，
两个坑都不会报错，只会「PGO 好像生效了但没效果」：

- **本地符号带绝对路径**。`static` / 匿名命名空间的 profile 名是
  `源码绝对路径;mangled`，路径不同这些条目全部对不上，`llvm-profdata` 静默丢弃。
  新增 `check_profile_paths`：build 前用 `llvm-profdata show --all-functions` 把带路径的
  条目数一遍，算出多少个在本机不存在，并直接打印 `sudo ln -s <源码> <训练机路径>`
  的做法（不用重新克隆，也不用 root 身份构建）。`PGO_CHECK_PATHS=0` 关掉。
- **复用旧 WORK 会跳过 final build**。`final-pgo` 的 stamp 还在时，`build` 一句
  「已完成，跳过」就结束，外部 profile 白拷。现在这种情况会明确说出来，并提示
  用干净的 WORK（`WORK=~/pgo-work-arm`）。

- `pgo-smoke` 66 → 70（路径不一致的警告、`ln -s` 修法、`PGO_CHECK_PATHS=0`、
  旧 WORK 的提醒）
- README / `docs/pgo-bolt.md`：PC 侧命令改成 `WORK=... PROFILE_FROM=... pgo.sh build`

## 2026-12-06（android 档必须跟上游走 TILES=1）

日志里 `SDL3/SDL.h`、`SDL_keyboard.h` 找不到，接着 `uilist.cpp` 报
`use of undeclared identifier 'GetAndroidJNIEnv'`。根因不是头文件路径，是**配置选错了**：

- `system_locale.cpp` 在 `__ANDROID__` 下无条件 `#include "sdl_wrappers.h"`（要 SDL3 头）
- `uilist.cpp` 的 `#if defined(__ANDROID__)` 块调 `GetAndroidJNIEnv()`，声明在
  `sdl_wrappers.h`，而该头只有 `TILES=1` 才经 `sdltiles.h` 进来

上游的 android 构建（`android/app/build.gradle`，走 CMake）编的就是 tiles 版。
curses + `__ANDROID__` 是上游不存在的组合。

改动：`mode_android` 改成 `TILES=1 SOUND=1` + 目标 `cataclysm-tiles`，SDL3 头用宿主
前缀（`pkg-config` 的 `-isystem`，与架构无关），缺 `sdl3/-image/-ttf/-mixer` 的 `.pc`
就跳过并说明。另加 `WARNINGS= CXX_WARNINGS=`：上游 android 不带这套 `-Werror`，
JNI 那几处 `( JNIEnv * )` 过不了 `-Wold-style-cast`。

`pgo.sh` 的 SDL3 阶段条件从「含 tiles」放宽到「含 tiles 或 android」，android 单独跑
也会先编 SDL3 拿头文件。

## 2026-12-06（android 档不该编宿主工具）

android 档的日志里几百条 `json_formatter.cgi` 的 `cannot locate symbol
_ZTTNSt6__ndk114basic_ifstream...` 和 `jstyle-check-stamp` 失败，根因是默认目标
`all`：

- `all: version prefix $(CHECKS) $(TARGET) $(L10N) $(TESTSTARGET) $(ZZIP_BIN) ...`
- `RELEASE=1` 时 `LINTJSON` 默认 1 → `CHECKS += style-json` → 要 `tools/format/json_formatter.cgi`；
  `zzip` 同理。这两个都是**在本机跑**的小工具，用 `--target=aarch64-linux-android24`
  的 clang 编出来就是 android 二进制，执行时动态链接器（Termux 的 libc++）找不到
  `std::__ndk1` 的符号。

android 档改成显式目标 `cataclysm` + `LINTJSON=0`：只编 `$(OBJS)`，不碰
`CHECKS`/`zzip`/`L10N`/`tests`。链接仍会失败（缺 curses/SDL3-android），那是预期的
partial ok。

## 2026-12-06（android 交叉缺 builtins / libunwind；astyle 与 tests 的噪音）

android 档的日志里两件事：

1. 开头 `Cannot run an astyle check...`：`RELEASE=1` 时 Makefile 默认
   `ASTYLE=1`，会加 `astyle-check` 到 `CHECKS`。它对采 profile 毫无意义，还刷一条
   警告。`ASTYLE=0` 关掉（`ifndef` + `ifeq` 判值，传 0 不会像 `TILES=0` 那样误开分支）。
   顺手 `TESTS=0`：tests 只为跑单元测试，链接命令更短更脆。
2. `cannot open .../lib/aarch64-unknown-linux-android24/libclang_rt.builtins.a`
   + `unable to find -l:libunwind.a`：交叉到 android 时 clang 强制
   `--rtlib=compiler-rt`，而自编译的 clang 资源目录里没有 builtins/libunwind。
   clang 19 按 `<资源目录>/lib/<归一化 triple>/` 找，名字还去掉了 `-aarch64-android`
   后缀。`cdda.sh` 新增 `link_android_runtimes()`：从 NDK 的
   `toolchains/llvm/prebuilt/*/lib/clang/*/lib/linux/` 把
   `libclang_rt.builtins-aarch64-android.a`、`aarch64/libunwind.a` 链成 clang 要的
   名字，不复制、不改 NDK。`--sysroot-only` 的骨架没有这些 runtime，会明确说
   「链接会失败，编译与 profile 不受影响」。

另外 curses 也改成显式目标 `version prefix cataclysm`（`all` 会带上 tests）。

- `cdda-smoke` 41 → 45（`link_android_runtimes` 接线、归一化 triple 目录、ASTYLE/TESTS）

## 2026-12-06（tiles 链接缺 hb_*；自编译 clang 找不到 profile runtime）

手机实跑 CDDA 实验版（`cdda-experimental-2026-12-03-1634`）暴露两处：

1. `tiles` 挂在 `tests` 的链接上：`libSDL3_ttf.a` 里有 `hb_*` 未定义符号。
   SDL_ttf 默认 `SDLTTF_HARFBUZZ=ON`、`SDLTTF_PLUTOSVG=ON`，系统有 harfbuzz 就编进去；
   而 CDDA 的 `tests` 只链 `cataclysm.a`，不带 SDL 那串库，于是 `cata_test` 挂掉，
   `make` 一失败，前面几千个 TU 白等。
   - `sdl3.sh` 固定 `-DSDLTTF_HARFBUZZ=OFF -DSDLTTF_PLUTOSVG=OFF`（只影响文字整形与
     彩色 emoji，对采 profile 零价值）。
   - `cdda.sh` 的 tiles 显式给目标 `cataclysm-tiles`：`all` 会把 `tests` 也带上，
     而我们要的只是「clang 编过这些源文件」。
2. `pgo.sh` 用 `pgo-work/train-build-r1/bin/clang` 当训练编译器时报
   `找不到 .../lib/clang/19/lib/aarch64-unknown-linux-gnu/libclang_rt.profile.a`。
   自编译的 clang 只带 `clang;lld`，资源目录里没有 compiler-rt；系统的
   `libclang-rt-19-dev` 在 `/usr/lib/llvm-19/lib/clang/19/lib/linux/`。
   - 新增 `profile_rt_path()` / `ensure_profile_rt()`：先问 `-print-file-name`，
     回裸名就按 `-print-runtime-dir` + `-dumpmachine` 在资源目录、`/usr/lib/llvm-*`、
     `$PROFILE_RT_DIRS` 里找 `libclang_rt.profile-<arch>.a`，找到就链进
     `<资源目录>/lib/<triple>/libclang_rt.profile.a`。
   - `probe_instrumentation` 先接再探；`train_build` 编完后也给自编译 clang 接上，
     免得下次拿它当 `HOST_CC` 才炸。
3. `pgo.sh append --only cdda`：修一档时只重跑那一档，合成语料/自举/SDL3 不再空转
   （`--only corpus,bootstrap,sdl3,cdda` 任选）。

- `pgo-smoke` 61 → 66（自编译 clang 的 runtime 查找与接入）
- `cdda-smoke` 38 → 41（tiles 目标改成 `cataclysm-tiles`；`--only` 过滤）
- `sdl3-smoke` 30

## 2026-12-06（android 训练不需要 NDK 包；fetch-ndk 可只取 sysroot）

「先打 NDK 包再跑 android 档」这条路走不通，而且方向也反了：

`makedk.sh` 的输入是**最终 build 的 `llvm-install`**，它是打包（塞进官方骨架 + strip +
tar），不是编译。想在手机上打出来，得先在手机上跑完 final build —— 那才真多一遍。
而 CDDA 的 android 档只读 NDK 的 `sysroot`（头文件 + 目标 `.so/.a`，纯数据），NDK 里的
`clang`/`llvm-tblgen` 一个都不会被执行，所以官方 x86_64 骨架在 aarch64 手机上本来就够用。

改动：

1. `fetch-ndk.sh --sysroot-only`：只解 `source.properties` + `toolchains/llvm/prebuilt/
   <prebuilt>/sysroot`，落盘约 1GB（完整包 4.5GB）。留 `.sysroot-only` 标记；之后
   要完整包时能识别出来并重解。`source.properties` 保留，`pgo.sh` 的 NDK 探测照旧有效。
2. `cdda.sh`：NDK 没设/找不到 sysroot 时，除了说跳过，还给出「只要 sysroot」的做法。
3. `sdl3.sh`：android SDL3 跳过时的措辞说清楚 —— CMake 的 Android 平台模块必须要能跑的
   宿主 clang，CDDA 的 android 档不受影响。
4. `pgo.sh config`：NDK 为空时补一行 `--sysroot-only` 提示。

- `fetch-ndk-smoke` 12 → 18（sysroot-only 只解一半、幂等、再补成完整包）

## 2026-12-06（tiles 缺 glslang；android 档拿不到 NDK）

手机实跑暴露三件：

1. CDDA 的 tiles 在 `build_shaders.py` 那步挂掉：`glslangValidator` 不在 PATH。
   `glslang-tools` 之前只加进了 `deps-debian.sh`，chroot 那份的 apt 列表漏了。
   `cdda.sh` 也补了前置检查，缺就明说并跳过，不用等 make 跑到一半。
2. CDDA android 档说「没设 ANDROID_NDK_HOME」，但 `pgo.sh config` 明明探测到了：
   `ANDROID_NDK_HOME` 是普通 shell 变量，没 export，`bash cdda.sh` 子进程继承不到。
   补 `export`。
3. android SDL3 用官方骨架的 `linux-x86_64/bin/clang` 直接报「不是完整路径」——
   那是 x86_64 ELF，aarch64 上根本没有可执行性，而且 CMake 3.25 也推不出
   aarch64 宿主的 host tag。`sdl3.sh` 现在先真跑一次 `clang --version`，跑不了
   就明确跳过，并提示要先 `makedk.sh` 打出 aarch64 NDK；CMake 再报那个错也
   转成跳过而不是 die。

- `sdl3-smoke` 26 → 30（不可执行 NDK clang 的跳过路径）
- `cdda-smoke` 37 → 38（glslangValidator 前置检查）


## 2026-12-04（`command -v` 的旧缓存；profile runtime 到底在哪）

建好 `/usr/local/bin/clang` 之后手敲 `command -v clang` 仍返回 Termux 那份，
不是链接没建：bash 的 hash 表记着第一次解析到的路径，同一个 shell 里不刷新。
`hash -r` 就对了。脚本里不用 `command -v` 了，统一改 `type -P`（强制走 PATH，
绕过 hash），否则 `--install` 自己也可能被旧缓存骗。

另一件事：`libclang-rt-19-dev` 明明装了却报 `[缺] libclang_rt.profile.a`。
原来的检查只看 `clang -print-runtime-dir`，而 clang 按 argv[0] 推资源目录，
`/usr/local/bin/clang` 这种软链在某些版本上会推出 `/usr/local/lib/clang/19`
（不存在）。改成先问 `clang -print-file-name=libclang_rt.profile.a` —— 这个接口
直接回答「链接 -fprofile-generate 时你给我哪个文件」，回绝对路径就是真有。

- `pgo.sh`：`resolve_tool` / `config` 改用 `type -P`
- `deps-termux-chroot.sh`：新增 `profile_rt()` 与 `diag_profile_rt()`，
  缺的时候把 `-print-runtime-dir`、`-print-file-name` 的实际回显都打出来
- `--install` 结尾提示 `hash -r`
- `termux-chroot-smoke` 32 → 34


## 2026-12-04（容器里的 clang 其实是 Termux 的）

容器里 `command -v ld.lld` 返回 `/data/data/com.termux/files/usr/bin/ld.lld`，
而 `ld.lld-19` 是 `/usr/bin/ld.lld-19`。不是进了假容器：chroot-distro 默认把
`$PREFIX/bin` 追加进容器 PATH（`/etc/profile.d/chroot-profile.sh`，`/etc/profile`
重置 PATH 之后还会加回来），`/data` 又和容器同在一个文件系统 —— chroot 只换
root，不隔离 mount，那个目录真实可达。

更麻烦的是它会让建链接的逻辑失效：原来写的是
`command -v "$n" >/dev/null 2>&1 || ln -sf`，`command -v` 被 Termux 那份命中，
判定「已经有了」直接跳过，最后跑的其实是宿主 Termux 的 clang / lld。

- `deps-termux-chroot.sh`：无条件 `ln -sf` 到 `/usr/local/bin`，不再用
  `command -v` 判断；`--check` 单独列出 clang / clang++ / ld.lld 解析到哪
- `pgo.sh`：新增 `resolve_tool()`，preflight_train / preflight_final 把
  `HOST_CC`、`HOST_CXX` 钉成绝对路径，落在 `/data/data/com.termux/` 下直接拒绝
- `final_build` 的 `-DCMAKE_C_COMPILER` 从裸 `clang` 改成 `"$HOST_CC"`：之前
  跟 preflight 脱节，拦归拦，真正传给 CMake 的还是 PATH 里第一个
- `config` 打印训练编译器的绝对路径，指向 Termux 时单独提示一行
- `pgo-smoke` 59 → 61，`termux-chroot-smoke` 30 → 32


## 2026-12-04（lld 探测改成真编译；三种构建统一 Release + 断言关）

`-fuse-ld=lld` 在 CMake 里报错时，`llvm-bootstrap.sh` 只看了 `command -v ld.lld`：
只装 `lld-19` 时命令叫 `ld.lld-19`，`ld.lld` 这个链接位不一定有；反过来链接位
建了、包没装全，CMake 也会一路跑到 `HandleLLVMOptions.cmake:396` 才炸。改成编
一个最小程序探一次，不行就退回系统默认 linker，不让自举整个卡死。

顺手把构建模式钉死：stage-1 插桩、自举、最终构建三处都显式写
`CMAKE_BUILD_TYPE=Release` + `LLVM_ENABLE_ASSERTIONS=OFF`。之前训练那处没写
断言开关，靠上游「Release 下默认关」的隐式规则；万一哪天它变了，profile 会大量
落在 assert 分支上，而最终构建里没有那些分支。


## 2026-12-04（config 里的 musl/SYSROOT 为什么是空的）

手机上 `config` 打出「musl 根 / SYSROOT / GCC_TOOLCHAIN 没找到」，看着像缺东西，
其实这三项只喂 `build`（把 NDK 打出来那一步）。`round` 全程用自己的 clang，
不碰 musl，空着完全正常。改了输出，别让人白折腾：

- `config` 在三项都空时补一行「↑ 这三项只有 build 用；round 不需要」
- `SYSROOT` 为空时不再打印一行没意义的「默认/探测」
- `deps-debian.sh --fetch-musl` 加架构检查：musl.cc 的包是 x86_64 宿主，
  在 aarch64 上解出来跑不了，直接拒绝并给出 native musl 的做法
  （`apt install musl-dev musl-tools` + `SYSROOT=/usr`）


## 2026-12-04（装好了却说「还没有 debian」）

pip 版 3.3.0 的容器落在 `$PREFIX/var/lib/chroot-distro/containers/<名字>/rootfs`，
不是 Magisk 模块版的 `/data/local/chroot-distro/<名字>`。`cd_installed` 只查了后者，
`list` 又因为环境没带全而输出空，于是「[*] Finished installation」之后
`--enter` 仍说「还没有 debian：先 --install」。

两层原因：

1. 路径：pip 版根本不落 `/data/local`。
2. 更隐蔽的一层：pip 版靠 `TERMUX__PREFIX` / `TERMUX_VERSION` 判断「我在 Termux
   里」，su 会清环境，判错就转去 `$HOME/.local/share/chroot-distro` 找容器 ——
   这时连 `list` 都是空表。

改动：

- `cd_dirs()` 列出各家实现的落点（`/data/local`、`$PREFIX/var/lib`、
  `$HOME/.local/share`、`/root/.local/share`），`cd_installed` 挨个查
- su 重启时透传 `TERMUX__PREFIX` / `TERMUX__HOME` / `TERMUX__ROOTFS` /
  `TERMUX_VERSION` / `TERMUX_APP__*` / `HOME`
- 找不到时不再只说「先 --install」，而是打印查过的路径 + `chroot-distro list`
  原样输出 + `CD_NAME=<名字>` 的提示
- `termux-chroot-smoke` 24 → 30 项


## 2026-12-04（容器后端自动装：顺序才是关键）

「原来不是自动的吗」——不是，之前只报错 + 给装法。这轮补上，但有个硬约束：

`pkg` / `pip` 属于 Termux 这个 app，`su` 之后 uid 是 root，`pkg` 直接拒绝
（"This program can only be run as the Termux app user"），pip 装的东西也不
落在 `$PREFIX` 里。所以自动装必须排在 su 重启**之前**，这是顺序问题，不是权限
问题。上一版把后端检测放在 su 之后，从结构上就不可能自动装。

- 新增 `ensure_backend()`，在 Termux 用户身份下跑：
  - 已有 chroot-distro / `/system/bin/chroot-distro` / proot-distro → 什么都不做
  - 没有就 `pkg install -y python` + `pip install chroot-distro`
    （自动判断 pip 认不认 `--break-system-packages`，`PIP_INDEX=` 可换源）
  - 只在 `--install` 模式装；`--check` 只提示
- `NO_AUTO_BACKEND=1` 关掉自动装
- 后端探测补 `$PREFIX/bin/chroot-distro`：root 的 PATH 不一定含 `$PREFIX/bin`
- su 重启多带 `LD_LIBRARY_PATH=$PREFIX/lib`：pip 版 chroot-distro 是 python
  脚本，root 下去跑 Termux 的 python 偶尔找不到 libc++/libssl
- 报错分开两种：在 su 里 → 让用户退出去重跑；已退出去还是失败 → 指向网络，
  给 `PIP_INDEX` 和 Docker Hub 镜像写法
- `FAKE_UID` 只给冒烟测试用（沙箱本身是 root，没法真的切用户）
- `termux-chroot-smoke` 18 → 24 项


## 2026-12-04（修 su 重启：绝对 bash + 绝对脚本路径）

Termux 里非 root 跑 `deps-termux-chroot.sh`，`su -c "$0 ..."` 有两处会挂：

- `$0` 可能是相对路径（`scripts/deps-termux-chroot.sh`），su 之后 cwd 不保证
  还在原目录，`/system/bin/sh` 直接报 `No such file or directory`
- Magisk 的 su 用 `/system/bin/sh` 执行 `-c`，PATH 里没有 `$PREFIX/bin`，
  只写 `bash` 会得到 `bash: inaccessible or not found`

改成绝对解释器 + 绝对脚本路径，并把 `PREFIX`/`PATH` 显式带过 su —— 丢了
`PREFIX` 脚本会把自己当成 Debian，走错分支。`termux-chroot-smoke` 17 → 18 项。


## 2026-12-04（SDL3 进训练语料）

上一版说「tiles 不值得为它编 SDL3」，那笔账算错了：`tiles` 本来就要链接
SDL3 ≥ 3.4.0，bookworm 没有，这遍编译跑不掉；既然跑不掉，用插桩 clang 编和
普通 clang 编代价完全一样，profile 不采白不采。

- 新增 `training/sdl3.sh`：host 编 SDL3 + SDL3_image + SDL3_ttf + SDL3_mixer，
  aarch64 只编本体（image/ttf 交叉要 freetype/harfbuzz，不值）
- 第一版漏了 SDL3_mixer：CDDA 的 tiles 档是 `TILES=1 SOUND=1`，SOUND 那半走
  `sdl3-mixer.pc`，少了它 tiles 照样编不过。mixer 自带 stb_vorbis/dr_flac/
  dr_mp3/timidity，不额外依赖 mpg123/fluidsynth/wavpack
- 只开 dummy 后端（`SDL_UNIX_CONSOLE_BUILD=ON` + 关 X11/Wayland/ALSA），
  训练只编不跑，不需要任何图形头文件
- `pgo.sh` 在 `CDDA_MODES` 含 tiles 且探测到 `~/SDL` 时自动调用，profile 与其他
  语料共用同一个 `LLVM_PROFILE_FILE`；`SDL3_SRC` / `SDL3_LIBS` 可覆盖
- `cdda.sh` 接受 `SDL3_PREFIX`，把自编的 `.pc` 塞进 `PKG_CONFIG_PATH`
- 实测：host 四个库共 314 个 C TU，8 核一分钟内，磁盘 28 MB
- 新增 `tests/sdl3-smoke.sh`（26 项），CI 加一个套件
- 修正 README / `docs/pgo-bolt.md` 里「几十个 SDL UI 的 TU」的错误论述
  —— 那是 CDDA 里调 SDL 的文件数，不是 SDL3 本身的 TU 数

## 2026-12-04（手机训练补齐 CDDA 与 android 档）

上一版只说「容器里没有 CDDA，默认不跑」，但本项目的目标就是在 aarch64 设备上
构建 CDDA，这一档不能省。

- README 手机段补 `git clone -b 0.J` 到 `/root/Cataclysm-DDA`，`pgo.sh` 自动认领
- android 档不需要 NDK 的 host 工具（clang/make 是 x86_64，手机跑不了），
  只要 `scripts/fetch-ndk.sh` 下来的 sysroot；`pgo.sh` 会认 `<仓库>/ndk-r28b`
- 三档在手机上的可用性列表：curses 能跑、tiles 要 SDL3≥3.4（缺则跳过）、
  android 能跑但 NDK 无 ncurses 只能过少数 TU
- 容量提示从 20 GB 提到 35 GB（stage-1 + NDK 解包 + CDDA + profile）

## 2026-12-04（最终构建默认 ThinLTO）

官方 `clang --version` 的 `+lto` 是「这个 clang 自身用 LTO 编的」，对应上游
`LLVM_ENABLE_LTO`。之前一律传 OFF，等于白丢一层。

- 新增 `LTO=thin|full|off`，**默认 thin**（与官方一致）；`LTO=`/`off`/`0` 都算关，
  空值不能直接传给 `LLVM_ENABLE_LTO`（上游把任何非 OFF 值当 Full）
- `LTO_LINK_JOBS` 默认 `min(JOBS/2, 4)`：ThinLTO backend 并行，全核在 8 GB
  机器上会被 OOM 杀掉；同时给 `-Wl,--thinlto-jobs=N`（Full 没有这个参数）
- 插桩训练侧仍固定 OFF：它只要跑得动、能采到 profile，LTO 只会让它慢一倍
- PGO 与 LTO 顺序天然正确：哈希编译期、LTO 链接期，`-fprofile-instr-use`
  与 `-flto=thin` 同命令行是标准组合
- `preflight_final` 在可用内存 < 4 GB 时警告；`config` 打印 LTO 取值
- 文档补「再叠一层：ThinLTO」一节，时间/磁盘预算按 LTO 分档
- pgo-smoke 51 → 59 项

## 2026-12-04（源码统一钉在 llvmorg-19.1.7）

`llvmorg-19.1.7` 就是 `release/19.x` 的末点（`cd708029e0b2`，19.x 不再出
19.1.8），两者同 commit。文档原来写「想贴近 r28b 就 checkout 3b5e7c83」，那个点
在 19.1.0 之前，不含 19.1.x 的修复，且退回去也不会让版本串变成官方那个。

- README 的 clone 命令改成 `-b llvmorg-19.1.7`，说明用 tag 不用分支的理由
- `config` 在 `describe` 出 `tag-N-gHASH`（跟着分支走）时加一句提醒
- 更正上一版 CHANGELOG 里「release/19.x 还在收 backport」的说法：19.x 已收官
- pgo-smoke 49 → 51 项（在 tag 上不提醒 / 离开 tag 提醒）

## 2026-12-04（记下与官方 r28b 的 LLVM 版本差异）

r28b 的 clang 是 Android 的 fork：`clang-r530567d`，`clang --version` 仍写
19.0.0，带 `+pgo +bolt +lto +mlgo`。本仓库用 upstream `llvmorg-19.1.7`，不是
同一个 commit，但同一 major、ABI 兼容。

- README「已知限制」补一条：sysroot / libc++ / `libclang_rt.*` 与编译器版本解耦，
  日常编译、sanitizer、profile 都对得上（`INSTR_PROF_RAW_VERSION` 在 19.1.x 内是 10）
- 拿不到的是 Android 私有补丁与 BOLT/MLGO，属重打包固有限制
- 状态表加一行「LLVM 版本」

## 2026-12-04（源码镜像与 commit 对账）

`mirrors.cernet.edu.cn/llvm-project.git` 是 GitHub 的全量镜像（实测
`release/19.x` 与 GitHub 同一个 commit `cd708029e0b2`，会 302 到 SJTU），
手机上下源码比 GitHub 快得多。但两边必须是同一个 commit，否则 profile 全废。

- `scripts/pgo.sh config` 多打一行 `commit xxxxxxxx（tag）`，PC 和手机贴出来对一眼
- README 给出 `git clone --depth 1 -b llvmorg-19.1.7` 的写法，并说明为什么用 tag
  而不是分支（release/19.x 还在收 backport）
- 顺带核实镜像版 `llvm.sh`：`-m` 只是拼出同一行 deb，key 仍写死官方，默认包里
  没有 `libclang-rt-19-dev`，不值得替换现有实现

## 2026-12-04（国内网络：Debian 源、LLVM 源可换）

容器内装 clang-19 要加 apt.llvm.org，国内拉不动；Debian 12 的源还是 deb822 格式
（`/etc/apt/sources.list.d/debian.sources`），改 `/etc/apt/sources.list` 无效。

- `DEBIAN_MIRROR=<url>`：apt update 前替换 `deb.debian.org` / `security.debian.org`，
  deb822 文件和传统 list 都处理
- `LLVM_APT` / `LLVM_APT_KEY`：clang-19 的源根与 key（镜像站一般只镜像包不镜像 key，
  所以默认 key 仍取官方）
- README 补了 Termux 换源、pip 换源、Docker Hub 镜像（`-n debian` 保名字）、
  容器内换源的完整序列；实测 cernet 的 `termux/apt`、`pypi/web/simple`、
  `debian`、`llvm-apt/<codename>` 四条路径可用

## 2026-12-03（`pkg install chroot-distro` 并不存在）

- 官方 main 仓库无此包（对照 `proot-distro` 正常），`termux-root-packages` 的
  60 多个包列表里也没有，`pkg install chroot-distro` 只会报 Unable to locate package
- `pkg` 能装的相关东西是 `proot-distro` 和 `proot` 包自带的 `termux-chroot`
  （假 chroot，只重定向 $PREFIX，装不了发行版）
- 脚本在「只有 termux-chroot、没有容器后端」时明确点一句，避免拿它当替代品
- README 补上这条，测试 15 项

## 2026-12-03（chroot-distro 三种同名实现都认）

上一版把 chroot-distro 一律说成「Magisk 模块」，不准确：同名项目至少三个，
Magisk-Modules-Alt-Repo 的才是模块（还要配 osm0sis 的 BusyBox-NDK），
sabamdarif 的是 pip 包（`pip install chroot-distro`），另有 -suse 一类 fork。

- 「装没装」不再靠解析 `list` 输出：先看 `/data/local/chroot-distro/<名字>`，
  list 只作补充（pip 版只列已安装，有的 fork 没实现 list）
- `install` 用新增的 `CD_IMAGE`（默认同 `CD_NAME`），pip 版可写 `debian:12`；
  返回非零但容器已在时不直接失败
- 没有后端时的提示拆成 Magisk 模块版 / pip 版两条，附具体命令
- README 同步，不再把 chroot-distro 等同于 magisk 模块

## 2026-12-03（Termux chroot 依赖脚本 + BOLT）

手机上跑 aarch64 原生训练需要一套能对齐 musl 工具链的环境，Termux 原生 clang 是
bionic，triple 对不上，所以补了 chroot 那条路；顺手把 BOLT 从「暂时不做」变成
「先探再做」。

- `scripts/deps-termux-chroot.sh`：**双模式**，靠「有没有 `$PREFIX`」判断自己在哪。
  Termux 侧只管容器（优先 `chroot-distro`，走内核 chroot；没有才退到
  proot-distro 下 rootfs 再用 `chroot` 进，不用慢好几倍的 `proot login`），
  普通用户时用 `su` 重启自己。Debian 侧只装依赖：clang-19/lld-19/llvm-19/
  tablegen/`libclang-rt-19-dev` 等（bookworm 没有 clang-19 时自动加 apt.llvm.org），
  并把带版本号的名字软链成 `clang`/`llvm-tblgen`；`--bolt` 查 llvm-bolt 与 perf 权限。
- `scripts/bolt.sh`：`probe` 把 clang 复制一份交给 llvm-bolt 改写、再执行 `--version`
  （静态 PIE 常见「改完不报错但跑不起来」），`apply` 带 `-data` 正式做、原件备份成
  `clang.prebold`、产物跑不起来自动保留原件。
- 测试 +23（bolt 10、termux-chroot 13），CI 两个新套件。


## 2026-12-03（跨架构 profile 的真实代价 + `PROFILE_FROM`）

实测把 hash mismatch 的账算清了：1600/4003 个 TU 时 1917 条警告、415 个文件、
丢掉 1.04e12 次计数，丢得最多的全是热代码（`SemaDeclCXX` 71、`SemaExpr` 61、
`SLPVectorizer` 57、`ScalarEvolution` 55）。原因是前端 IR 天生不同（`char` 符号性、
`long double`、`__aarch64__` 分支、libstdc++ 版本），不是优化级别 ——
哈希在 `buildModuleSimplificationPipeline` 里、主内联之前算，`-O2`/`-O3` 那段几乎没差。

- 新增 `PROFILE_FROM=<profdata>`：`build` 直接吃外部 profile，顶替
  `WORK/profdata/round-N.profdata`，路径自动转绝对（cmake 会按构建目录解析相对路径）。
- `docs/pgo-bolt.md`：把「x86 采的 profile 能跨架构用」改成有数据的说明，
  新增「跨机训练」一节（aarch64 上跑 `round`，拷回来 `build`），列出三条前置：
  同一 commit、同版本 clang、同一套 sysroot 与 `OPT_FLAGS`。


## 2026-12-03（WORK 丢失的那次「profdata 一个都没有」）

- 关掉终端重开后 `WORK` 回落到 `$ROOT/pgo-work`，而训练产物在
  `~/pgo-work`，于是 `build` 报「一个 profdata 都没有 —— 训练阶段没跑到
  merge」，看着像训练白跑了，其实数据在另一个目录。
- `WORK` 现在也自动发现：仓库下没有 stamp/profdata 时，会认
  `~/pgo-work`、`~/.pgo-work`。判据是「有 stamp/ 或 profdata/」，不是目录存在
  —— 空目录是刚建出来的，不能当数据。
- `build` 找不到 profdata 时会扫描这几个候选位置，直接把
  `WORK=<那个目录> scripts/pgo.sh build --rounds N` 打出来，不再让人以为
  训练挂了。`config` 会标注 WORK 来自环境变量还是探测。
- `tests/pgo-smoke.sh` 仍 45 项（测试显式指定 WORK，不走探测）。

## 2026-12-03（长步骤的日志落到 pgo-work/logs/）

- 构建警告只在 stderr，终端滚过去就没了。想事后查「到底报了多少 hash
  mismatch」时才发现没有文件可 grep。现在 `train-config` / `train-build` /
  `corpus-rN` / `bootstrap-rN` / `cdda-rN` / `merge-rN` / `final-config` /
  `final-build` 都会同时写一份到 `$WORK/logs/`，失败提示直接给出日志路径。
- `status` 会打印日志目录位置；`prune` 不动 logs（体积很小，留着有用）。
- `tests/pgo-smoke.sh` 加 1 项，共 45 项。

## 2026-12-03（清掉 CMake 黄字，给 mismatch 警告一个开关）

- `final_build` 不再传 `CLANG_BUILD_TESTS`、`LLVM_ENABLE_TERMINFO`：19.x 的
  toolchain-only 配置里没有任何地方读它们，CMake 会打
  `Manually-specified variables were not used by the project` 黄字。配置本身
  没问题，删掉纯为少一句误导。
- 优化级别统一后，剩下的 hash mismatch 多是跨架构导致的
  `up to 0 count discarded`（训练时根本没执行过的函数），属于噪音。
  新增 `PGO_WARN_MISMATCH=0` 会加 `-Wno-backend-plugin`；默认仍然显示，
  因为「丢了多少计数」是判断 PGO 是否真的生效的重要信号。
- `tests/pgo-smoke.sh` 加 3 项，共 44 项。

## 2026-12-03（训练与最终构建的优化级别不一致，导致 hash mismatch）

- 应用 profile 时大量
  `warning: ... function control flow change detected (hash mismatch) ... count discarded`。
  原因是 IR PGO 的 CFG 哈希由**优化后的基本块/边结构**算出（边索引 CRC +
  `select` 数 + 间接调用点 + `memop` 数 + 边数），而训练构建吃 CMake Release
  默认的 `-O3`，最终构建显式写了 `-O2`，内联不同 → 哈希全变，整份计数被丢弃。
- 新增 `OPT_FLAGS`（默认 `-O3 -DNDEBUG`），训练与最终构建共用；`build` 开始前
  读 `train-build-r1/CMakeCache.txt` 对账，不一致直接警告并说明怎么修。
- 已经跑完的训练不用重来：插桩构建本来就是 `-O3`，只重跑 `build`。
- `tests/pgo-smoke.sh` 加 1 项断言，共 41 项；`docs/pgo-bolt.md` 补一节原理说明。

## 2026-12-03（挡住「输出目录落在骨架里面」）

- `makedk.sh` 只把官方骨架当只读输入（`cp -a "$SRC/." "$DST/"`），所有删除、
  覆盖、`sed -i` 都发生在输出目录的副本上，`<仓库>/ndk-r28b` 不会被改。
  但它原先只检查了「输出目录包含输入 NDK」，没查反方向：输出设成
  `<骨架>/out` 时 `rm -rf` 会先删子目录、`cp -a` 再把骨架复制进自己。
  补上这条检查，`tests/makedk-smoke.sh` 加 1 项，共 41 项。

## 2026-12-03（PGO 参数写成默认值，新终端不用再 export）

- 每天重开终端都要重新 export 一大堆路径（`LLVM_SRC`、`SYSROOT`、
  `GCC_TOOLCHAIN`、`CDDA_SRC`、`ANDROID_NDK_HOME`），忘一个就要重跑半小时才
  报错。现在 `scripts/pgo.sh` 自己带默认值并自动探测：
  `LLVM_SRC` 找仓库同级与 `~` 下的 `llvm-project`；`SYSROOT` / `GCC_TOOLCHAIN`
  从 `~/toolchains/aarch64-linux-musl-cross`（或 `/opt/...`）按 musl.cc 的
  两种目录布局推；CDDA 找 `~/Cataclysm-DDA`；NDK 找 `<仓库>/ndk-r28b`
  和 `~/Android/Sdk/ndk/*`。
- 默认值按本机这套定：`TARGETS=AArch64;ARM`、`CDDA_MODES=curses,tiles,android`、
  `LLVM_BOOTSTRAP=1`、`VP_COUNTERS=8`。探测只认「结构对得上」的目录，找不到
  就留空交给 preflight 报错，不会拿猜的路径跑两小时。
- `${VAR-default}` 而不是 `${VAR:-default}`：显式设成空字符串表示「明确不要」，
  所以 `CDDA_SRC= scripts/pgo.sh round` 仍然只跑合成语料。
- 新增 `scripts/pgo.sh config`，打印每个参数的生效值和来源（环境变量 /
  默认探测），新终端先跑它确认路径。
- 修 `preflight_final` 里调用了未定义的 `warn`（`GCC_TOOLCHAIN` 下没有
  `lib/gcc` 时会以 127 退出，掩盖真正的报错）。
- `tests/pgo-smoke.sh` 加 3 项 config 断言，共 40 项。

## 2026-12-03（最终交叉构建只给 CXX 传 --gcc-toolchain）

- **`scripts/pgo.sh build` 在 CMake 第一步就失败**：
  `ld.lld: error: cannot open crtbeginT.o` / `unable to find library -lgcc`。
  `--gcc-toolchain` 只加到了 `CMAKE_CXX_FLAGS`，而 CMake 的 `CMakeTestCCompiler`
  用**C 编译器**做第一次链接探测，于是 `project()` 直接失败。
  `-static` 链接要的 `libgcc.a`、`crtbeginT.o` 都不在 sysroot 里，在 GCC 自己的
  目录下，必须靠 `--gcc-toolchain` 指过去。
- 改为同时给 `CMAKE_C_FLAGS` 和 `CMAKE_CXX_FLAGS`；未设 `GCC_TOOLCHAIN` 时
  按 `dirname $SYSROOT` 推断（musl-cross 的标准布局），推不出就明确报错，
  不再让 ld.lld 报那种看不出根因的话。
- 顺手修 `--dry-run` 下 `preflight_final` 往不存在的 `$WORK` 写 `probe.c`。
- `tests/pgo-smoke.sh` 加 2 项断言（C 与 CXX 都得带 `--gcc-toolchain`），共 37 项。

## 2026-12-03（android 档整档挂在 -fuse-ld=lld 上）

- **CDDA 的 android 档只编过 37 个 TU**，日志里满屏
  `argument unused during compilation: '-fuse-ld=lld' [-Werror,-Wunused-command-line-argument]`。
  原因是 `cdda.sh` 把 `-fuse-ld=lld` 塞进了 `CC`/`CXX`，而它是纯链接期参数：
  每个 `-c` 编译都会报「参数没用到」，CDDA 的 `WARNINGS` 里有 `-Werror`，
  于是整个 TU 失败。
- 改为通过 `LDFLAGS="-fuse-ld=lld"` 传给 make（编译阶段不再出现），并给
  `CC`/`CXX` 加 `-Wno-unused-command-line-argument` 兜底。
- 结尾按错误类型归类：日志里 `ncurses.h` not found 的 TU 数量会单独报出来
  —— NDK 的 sysroot 不含 ncurses，curses 那部分 UI 文件注定跳过，与本地环境无关。
- `tests/cdda-smoke.sh` 加 2 项断言（CC 里不许出现 `-fuse-ld`、必须带
  `-Wno-unused-command-line-argument`），共 37 项。

## 2026-12-03（cdda.sh 谎报「0 个 profraw」）

- **`cdda.sh` 结尾统计的是 `--out` 目录下的 `*.profraw`**，而 profile 实际写在
  `LLVM_PROFILE_FILE` 指向的 `pgo-work/train-build-r1/profiles/`，所以永远报
  「结束：0 个 profraw」——看着像 CDDA 训练白跑，其实数据都在。
- 改为解析 `LLVM_PROFILE_FILE` 的目录并统计那里；没设该变量时明确警告
  profile 会落到各编译进程的 cwd（`default_*.profraw`）。
- `tests/cdda-smoke.sh` 加 4 项（真跑一次 cursors、统计指向真实目录、不再报 0、
  报出实际个数），共 35 项；环境没 clang++ 时自动跳过这组。

## 2026-12-03（自举后端写死 X86;AArch64，白采 ARM 缺口）

- **`llvm-bootstrap.sh` 的后端写死成 `X86;AArch64`**，不跟随 `TARGETS`。设
  `TARGETS='AArch64;ARM'` 时，自举照样编 X86 而不编 ARM：X86 后端采到的 profile
  在最终产物里根本匹配不到（白采），真正需要的 ARM 后端反而没训。
- 自举的 `-DLLVM_TARGETS_TO_BUILD` 决定「编译 LLVM 源码里的哪些后端」，也就决定
  会执行插桩 clang 的哪部分后端代码，必须与最终产物一致。现在默认继承 `TARGETS`
  并补本机后端（补 host 是因为 LLVM 的 CMake 在 host 不在 target 集里时会把
  `LLVM_DEFAULT_TARGET_TRIPLE` 置空）；`BOOTSTRAP_TARGETS` 可单独覆盖。
- `pgo.sh` 的 dry-run 会打印自举实际用的后端，方便核对。
- `tests/cdda-smoke.sh` 加 2 项断言（自举含本机后端、跟随 `TARGETS` 不写死），共 31 项。

## 2026-12-02（TARGETS 裁掉本机后端导致 Target: unknown）

- **`export TARGETS='AArch64;ARM'` 后插桩 clang 报 `Target: unknown`**，corpus 48
  次编译全部失败。原因：插桩 clang 是 x86_64 二进制、跑在本机，只编了 AArch64/ARM
  后端时 CMake 无法确定默认 triple，把它置空，clang 连 host 语料都编不了。
- `pgo.sh` 新增 `TRAIN_TARGETS`（默认 `$TARGETS` + 本机后端，自动去重），只有
  插桩构建用它；`TARGETS` 仍只决定最终产物。`TRAIN_TARGETS` 可显式覆盖。
- 已在插桩构建上加回归断言（训练用的 `LLVM_TARGETS_TO_BUILD` 必须含本机后端）。
- 急救：不用全量重编，在 `train-build-r1` 里
  `cmake -DLLVM_TARGETS_TO_BUILD='AArch64;ARM;X86' . && ninja` 增量补后端即可。

## 2026-12-02（训练语料补 aarch64 目标：这才是 NDK 真正干活的地方）

- `training/corpus.sh` 在 `SYSROOT` 可用时，把同一批模板/STL 语料以
  `--target=$TARGET_TRIPLE --sysroot=$SYSROOT`（有 `GCC_TOOLCHAIN` 就带
  `--gcc-toolchain`）再编一遍。理由：前端（词法/语义/模板/诊断）与 target 无关，
  host 那遍已覆盖；**后端**（指令选择、寄存器分配、调度、汇编）按 target 走，
  只有编 aarch64 才进入。这个 NDK 的 clang 在 Android 上编的就是 aarch64，
  训 x86_64 后端等于白训。失败只 warn，不影响 host 那遍。
- `pgo.sh` 的 `run_workloads` 把 `TARGET_TRIPLE` / `SYSROOT` / `GCC_TOOLCHAIN`
  传进训练环境，corpus 自动接管；不设 `SYSROOT` 就只跑 host，行为向后兼容。
- 新增 `tests/corpus-smoke.sh`（9 项）：无 SYSROOT 不编 aarch64、有则编 12 个 TU、
  aarch64 全失败不致命。CI 接入，共六个离线冒烟套件。
- 文档同步：`training/README.md`、`docs/pgo-bolt.md`、`README.md` 说明
  「NDK 最该训 aarch64 目标」，以及 tiles 为什么可能不跑（要 SDL3 ≥3.4）。

## 2026-12-02（vp-counters-per-site 默认 6→8，改三段式传法）

- 核实 LLVM 19 的 `HandleLLVMOptions.cmake`：上游有 CMake 变量
  `LLVM_VP_COUNTERS_PER_SITE`（默认 `1.5`），但**只在 `LLVM_LINK_LLVM_DYLIB=ON`
  （动态链接 LLVM）时才拼进编译标志**。我们静态构建（`BUILD_SHARED_LIBS=OFF`）
  下它不生效，所以设了等于白设，必须自己传。也正因如此，自己传的这份不会和
  上游自动追加的那份撞车 —— 该选项只能出现一次，重复会报
  `may only occur zero or one times!`。
- 传法改为上游/社区一致的三段式：`-Xclang -mllvm -Xclang -vp-counters-per-site=N`，
  写进 `CMAKE_C_FLAGS` / `CMAKE_CXX_FLAGS`。实测（cmake 3.28 + clang）确认会
  原样落到 `flags.make` 且只出现一次。
- 默认值 `6` → `8`：LLVM 是典型大项目，社区实践 6~8（Homebrew 6，
  ClickHouse/AlmaLinux 8），按最重的 LLVM 取 8。
- 文档写清「不是越小越好」：它是精度/开销权衡，溢出是静默丢间接调用目标，
  没法事先知道某个站点刚好够用的点。
- `tests/pgo-smoke.sh` 加 4 项断言（默认 8、三段式、C/CXX 各一处不重复、
  不误用 `LLVM_VP_COUNTERS_PER_SITE`），另加 `VP_COUNTERS=` 关闭与
  `VP_COUNTERS=N` 覆盖，共 34 项。

## 2026-12-02（去掉「用上一轮 profile 重新插桩」——clang 根本不允许）

- **`round --rounds 2` 在第 2 轮必定失败**：
  `clang++: error: invalid argument '-fprofile-instr-use=' not allowed with
  '-fprofile-generate='`。原设计是「每一轮用上一轮的 profdata 重新插桩」，但
  `LLVM_PROFDATA_FILE` 会加 `-fprofile-instr-use`（前端 PGO），
  `LLVM_BUILD_INSTRUMENTED=IR` 会加 `-fprofile-generate`（IR 插桩），clang 禁止
  二者出现在同一次编译里。这是设计错误，不是配置问题；LLVM 官方发布版从来只做
  两阶段。
- 现在插桩 clang **只编一次**，`--rounds N` 的含义改为「把语料跑 N 遍让计数
  累加」。同一份语料跑两遍对 PGO 没有额外收益，默认 1 就够；真要扩覆盖用
  `append`。
- 顺带把「Running out of static counters」的警告压下去：插桩构建加
  `-mllvm -vp-counters-per-site=6`（可用 `VP_COUNTERS=N` 调，`VP_COUNTERS=` 关闭）。
  这条只是精度损失，不致命。
- 文档同步：`docs/pgo-bolt.md` 的流程图、时间预算按「插桩只一次」重算，
  两轮合计从 3.5–5 h 降到 2–3 h（仅合成语料）。

## 2026-12-02（插桩构建缺 libclang_rt.profile.a）

- **插桩构建在第一个可执行文件上链接失败**：`cannot find .../lib/clang/19/lib/
  x86_64-pc-linux-gnu/libclang_rt.profile.a`。`-fprofile-generate` 需要 profile
  runtime，Debian/Ubuntu 把它拆在 `libclang-rt-19-dev` 里，只装 `clang-19` 没有。
  这个缺失很阴险：CMake 的 `try_compile` 全部链接失败，于是 `sys/resource.h`、
  `dlfcn.h` 都被判为 not found，配出个特性残缺的 LLVM，最后才在链接阶段炸。
- `deps-debian.sh` 增加该包，并用 `clang -print-runtime-dir` 检查
  `libclang_rt.profile*.a` 是否存在。
- `pgo.sh` 训练前新增插桩探针：用 `$HOST_CC -fprofile-generate` 编一个最小 C
  程序并链接，失败立刻给出包名与命令。几十秒暴露，不用等构建跑五十分钟才发现。
  用 C 而非 C++ 是为了只验 profile runtime，不把 libstdc++ 之类无关依赖扯进来。
- `pgo.sh build` 找不到 profdata 时列出已有的轮次，并说明"一个都没有=训练阶段
  没跑到 merge"。

## 2026-12-02（修 CI 上 cdda 冒烟测试误报）

- **`tests/cdda-smoke.sh` 在 GitHub Actions 上挂了**：ubuntu runner 预装了
  Android NDK 并设了 `ANDROID_NDK_HOME`，脚本于是走进真 NDK 分支、不再打印
  「跳过 android」，而断言测的正是那句提示。测试现在显式
  `ANDROID_NDK_HOME= ANDROID_NDK_ROOT=` 清空环境，另加一条反向断言
  （给假 NDK 时必须真的去编 android 档），两条路径都覆盖。
- 顺手改掉 `cdda.sh` 里「android 档不产生额外 profile 价值」的错误措辞 ——
  交叉编译同样是几千次 clang 调用，profile 有效，只是链接过不了。

## 2026-12-01（append：PGO 跑完后追加语料）

- 新增 `scripts/pgo.sh append`：复用最近一轮的 `train-build-r<N>`（同一插桩
  clang），把新语料跑一遍，profile 按模块签名在线累加进原文件，再 `build` 重出包。
  省掉插桩 clang 重编的 1–1.5 小时。
- 不能跨轮混 profile：PGO 优化会改 CFG，插桩点哈希随轮次变，r1 的 profraw 喂给
  r2 的插桩二进制是无效数据。所以 append 严格限制在同一轮；`train-build-r*`
  被 prune 掉就只能重跑 `round`。
- `training/cdda.sh` 的 worktree 复用时跟随 `CDDA_SRC` 的新提交；`CDDA_FRESH=1`
  可强制丢弃构建标记做全量重编（否则 make 增量几乎不产生新的 clang 调用）。
- `tests/cdda-smoke.sh` 增加到 27 项：append 找不到插桩 clang 时报错、选中正确
  轮次、不清空已有 profile。

## 2026-12-01（真实项目训练语料：LLVM 自举 + CDDA 三档）

- **`pgo.sh` 的训练阶段其实采不到 profile**：`train_run` 只把插桩 clang 放进
  `PATH`，没设 `LLVM_PROFILE_FILE`，profile runtime 会往当前目录写
  `default_*.profraw`，而 `merge_profiles` 在 `$b/profiles/` 下找 —— 必然报
  「训练脚本可能根本没调用插桩 clang」。现在统一设成
  `<轮次>/profiles/%m.profraw`：同一二进制的所有进程写同一个文件，runtime
  加锁在线合并。用 `%p` 会在 CDDA 那种上万次调用的场景下生成上万个几 MB 的
  profraw，光 merge 就要一小时。
- 新增 `training/cdda.sh`：按 `doc/c++/COMPILING.md` 编 CDDA 的 `curses` /
  `tiles` / `android` 三档。每档一个 `git worktree`，因为 CDDA 是原地 make
  构建、三档 obj 不能复用。`tiles` 缺 SDL3 ≥ 3.4.0 时自动跳过；`android` 用
  NDK sysroot 交叉，链接基本过不了，能编过多少 TU 就算多少 —— profile 只关心
  clang 编 TU 的过程，产物能否运行与此无关。
- 新增 `training/llvm-bootstrap.sh` + `pgo.sh --with-llvm-bootstrap`：用插桩
  clang 再编一遍 LLVM/Clang 自身，官方发布版的训法，后端覆盖率最高但最慢。
- `deps-debian.sh --cdda`：检查/安装 ncursesw 与 SDL3（SDL3 版本不够只警告）。
  磁盘预算提示区分「仅 LLVM」和「加 CDDA」两种峰值。
- `tests/cdda-smoke.sh`：22 项离线断言，覆盖参数校验、worktree 隔离、
  dry-run 输出、`pgo.sh` 接线，不需要真源码或 SDL3。

## 2026-12-01（版本推断加 lib/clang/<major> 兜底）

- 打包时开了 `LLVM_INSTALL_TOOLCHAIN_ONLY=ON`，LLVM 不会安装完整的
  `lib/cmake/llvm/` 包，`LLVMConfigVersion.cmake` 可能不存在，
  `verify.sh` 于是打印「无法确定」。新增第二级兜底：用
  `lib/clang/<major>/` 资源目录名推断 major 版本（`lib/clang/19` → 19.x）。
  这个目录 NDK 必然有，比 cmake 文件更稳定。
- `makedk.sh` 的 `BUILD-INFO.txt` 同样两级兜底，不再写「无法执行」。
- `verify-smoke.sh` 增加到 13 项：cmake 文件存在、只有资源目录、两者都没有
  三种情况都覆盖。

## 2026-12-01（版本串改为读安装元数据）

- **`verify.sh` 在 x86_64 上报「clang 版本不是 19.x（读到: 无）」**：上一版用
  `grep -a 'clang version 19\.[0-9.]*' bin/clang-19`，但 clang 的 `--version`
  是运行时把 `"clang version "` 和 `"19.1.7"` 两个字符串常量拼起来的，它们在
  `.rodata` 里不一定相邻，grep 匹配不到完整串。改为读安装时生成的
  `lib/cmake/llvm/LLVMConfigVersion.cmake` 里的 `PACKAGE_VERSION`，这个值是准确的。
- 两级兜底：拿不到版本元数据（老包）时，只提示"到 aarch64 上确认"，**不判失败**，
  不再因为读不到字符串就拦住整个自检。
- `makedk.sh` 生成 `BUILD-INFO.txt` 时同一问题：以前在 x86_64 上固定写
  `clang: 无法执行`，现在优先执行、失败则读 `LLVMConfigVersion.cmake`。
- `tests/verify-smoke.sh` 增加对应断言（11 项）：版本来自元数据、缺元数据时不失败。

## 2026-12-01（verify.sh 支持非 aarch64 宿主）

- **`verify.sh --quick` 在 x86_64 上直接崩在 `bin/clang --version`**：
  `exec format error`。`--quick` 原本只跳过 CMake / ndk-build，但版本检查
  仍要执行包里的 aarch64 clang。现在先看 `uname -m`：宿主不是 aarch64 时
  不执行任何包内二进制，clang 版本串改为从 `bin/clang-19` 的 `.rodata` 里
  `grep -a` 读出来（实测能拿到 `clang version 19.x`）。
- 静态链接检查从 `ldd` 改为读 `PT_INTERP`（`readelf -l`）。`ldd` 本质是
  "试运行"，宿主架构不对时动态/静态都返回失败，会漏掉动态链接的工具；
  没有 `readelf` 时仍回退 `ldd`。`makedk.sh` 第 6 步自检同步改法。
- 非 aarch64 且没加 `--quick` 时，明确提示"实编只能在 aarch64 上做"后退出 0，
  不再抛出难懂的报错。
- `verify.sh` 目录不存在时给出明确报错，而不是裸的 `cd: 没有那个文件或目录`。
- 新增 `tests/verify-smoke.sh`（9 项断言，假成品包）：验证 x86_64 上能跑通
  `--quick`、能识别动态链接与 x86_64 残留。CI 一并跑。

## 2026-12-01（fetch-ndk 解包不再多套一层）

- **`fetch-ndk.sh` 解包后 `./ndk-r28b/android-ndk-r28b/` 多一层**，导致
  `makedk.sh ./ndk-r28b` 报「缺 source.properties」。现在解包后把 zip 内的
  `android-ndk-r28b/` 目录直接 rename 成目标目录，**目标目录本身就是 NDK 根**。
  `NDK_READY` 打印的路径与传入 `makedk.sh` 的路径从此一致。
- `fetch-ndk.sh` 幂等：目标里已有同版本 `source.properties` 就跳过下载和解包，
  不必为了试错重下 688MB。
- `fetch-ndk.sh` 目标目录保护：拒绝 `/`、`$HOME`、仓库根本身，以及会包含仓库或
  家目录的路径（脚本对其执行 `rm -rf`）。
- `makedk.sh` 兼容旧布局：第一个参数下若只有一层含 `source.properties` 的子目录，
  自动下钻并提示；有多层则报错要求显式指定。
- **修 `makedk.sh` 的输出目录保护过严**：原规则拒绝 `$HOME/*`，而正常用法就是
  输出到 `~/.../out/`，会误杀。现在只拒 `$HOME` 本身与仓库根。
- 新增 `tests/fetch-ndk-smoke.sh`（9 项断言，假 zip，不联网），CI 一并跑。

## 2026-12-01（修 c-index-test 链接失败）

- **`build-llvm-cross.sh` 链接到 `bin/c-index-test` 时失败**：
  `cannot find -llibclang_static`。根因是 `-DLLVM_BUILD_STATIC=ON` 与
  `-DLLVM_ENABLE_PIC=OFF` 冲突——前者让 `c-index-test` 去链 target
  `libclang_static`，后者让 libclang 只建成单个 `libclang`（静态）target，
  `libclang_static` 不存在，CMake 就退化成裸库名 `-llibclang_static`。
  改为显式 `-DLLVM_BUILD_STATIC=OFF`（必须写 OFF，删掉参数不会清掉缓存里的旧值），
  静态链接靠 `CMAKE_EXE_LINKER_FLAGS=-static` + `CMAKE_FIND_LIBRARY_SUFFIXES=.a`。
  只在交叉构建改；PGO 那条线本来就没设这个变量，不受影响。

## 2026-12-01（依赖脚本通用化 + 磁盘管理）

- `deps-ubuntu.sh` → **`deps-debian.sh`**：Debian 12/13 与 Ubuntu 22.04/24.04 通用。
  发行版代号改为 `lsb_release` 优先、`/etc/os-release` 兜底；apt.llvm.org 白名单
  扩到 `bookworm/bullseye/trixie/buster`；新增 cmake ≥ 3.20 检查（Debian 11 自带
  3.18，会被拦下）。
- 磁盘检查改看**仓库所在分区**（构建目录默认在 `pgo-work/`），不再量 `/tmp`——
  `/tmp` 常是 tmpfs，量出来没有参考意义。
- `pgo.sh prune`：删中间构建目录，保留 profile / stamp / 最终产物；
  `status` 顺带列出各目录占用。两轮 PGO 峰值 25~40GB，这个很实际。
- `pgo.sh --help` 之前会把 `set -euo pipefail` 也打出来，修掉。
- README 补上 LLVM 源码到底从哪来（官方 monorepo `llvm-project`，浅克隆命令），
  之前只写 `/path/to/llvm-project` 没说怎么得到。

## 2026-11-30（脚本修订，未出包）

这一轮全部是脚本和文档的修正，**没有重新构建、也没有发布产物**。
之前那个包是旧脚本打出来的，形态与下面的描述有差异。

### 修正

- **外层宿主目录**：`prebuilt/<host>/bin/{make,yasm,vsyasm,ytasm}` 和
  `shader-tools/<host>/*` 里的 x86_64 二进制以前完全没处理，在 aarch64 上会
  `exec format error`。现在一并删除；`ndk-build` 稳定回退到系统 `make`。
- **版本串不再伪造**：`-DCLANG_VENDOR` 从官方的
  `Android (13324770, +pgo, +bolt, +lto, +mlgo, based on r530567d)` 改为
  `Android NDK r28b aarch64 repack`。本包没有 PGO/BOLT/LTO，源码也不是
  `r530567d`，照抄会误导解析版本串的构建系统。
- **文档与代码对齐**：README / packaging.md 里描述过「补 `clang -> clang-19`、
  `ld.lld -> lld`、`llvm-strip -> llvm-objcopy`」，但脚本里从来没有这段代码。
  现在真的实现了（幂等，缺什么补什么）。
- **静默失效的补丁**：`ndk_bin_common.sh` / `android*.toolchain.cmake` 的锚点
  找不到时，以前是 `grep ... && echo` 这种写法，补丁没打上也不报错，问题会推迟到
  `ndk-build` / CMake 阶段才以「找不到目录」的形式爆出来，且看不出真正原因。
  现在锚点对不上会明确报错并说明是上游改了写法。
- **死代码**：`build/ndk-build` 里那段 `HOST_ARCH` 补丁无效（紧接着就
  `. ndk_bin_common.sh` 会被覆盖），已删除。
- **Termux 补丁漏改**：之前只替换了带引号的 `STREQUAL "Linux"`，而
  `android.toolchain.cmake` 实际写的是不带引号的 `STREQUAL Linux`；现在两种都替换，
  并且在未生效时报错。
- **输出目录保护**：`rm -rf "$DST"` 现在拒绝 `/`、`$HOME`、输入目录本身及其祖先。
- **PGO 路线前提搞清**：LLVM 的 `LLVM_PROFDATA_FILE` 在 `HandleLLVMOptions.cmake` 里
  硬性要求编译器是 clang，插桩阶段的 `-fprofile-generate=<dir>` 也是 clang 专属。
  所以 PGO 不能走 `build-llvm-cross.sh` 的 musl GCC，得用宿主 clang 交叉
  （`scripts/pgo.sh` 按这条路实现）。

### 新增

- `MISSING-TOOLS.txt`：与官方包逐项对账，列出本包到底少了哪些宿主工具，
  随包生成。
- `BUILD-INFO.txt`：clang 版本串、构建时间、LLVM 来源，便于复现与排错。
- `.sha256`：打包时一并输出。
- `tests/makedk-smoke.sh`：不需要真 NDK、也不需要 aarch64 机器的离线冒烟测试
  （用假 ELF 头拼骨架，38 项断言）。
- `verify.sh --quick`：只做静态检查；`verify.sh` 本身扩展到外层 `prebuilt/`、
  `shader-tools/`、静态链接、`MISSING-TOOLS.txt`。
- CI：`bash -n` + `shellcheck` + 离线冒烟测试（不构建 NDK）。
- `scripts/pgo.sh`：迭代 PGO 编排，每阶段落 stamp、可续跑、支持 `--dry-run`。
  全程在 x86_64 上跑（插桩→训练→merge→clang 交叉出包），不需要手机。
- `training/corpus.sh` + `training/README.md`：默认训练语料，以及换成自己 workload 的接法。
- `tests/pgo-smoke.sh`：用假 cmake/clang/llvm-profdata 验证阶段机、flag 和续跑行为
  （21 项断言，也抓到过一次真实 bug）。
- `NOTICE`；`LICENSE` 换成 Apache-2.0 完整原文（之前缺 APPENDIX）。
- `scripts/deps-debian.sh`：依赖检查（默认只检查、缺什么列什么；Debian 12/13 与 Ubuntu 22.04/24.04 通用），
  `--install` 装系统包并加 apt.llvm.org 的 llvm/clang/lld 19，
  `--fetch-musl` 下载 musl.cc 交叉工具链（支持 `-C -` 续传）。
  非 Linux（含 MSYS2/Cygwin）直接拒绝并解释原因：产物是 Linux ELF，
  MSYS2 的 `ln -s`/`chmod` 语义不足以正确生成 NDK 的符号链接布局。
  顺带检查内存与磁盘（两轮 PGO 常需 30~50GB）。

### 体积

两个构建脚本默认加 `-DLLVM_INSTALL_TOOLCHAIN_ONLY=ON`，不再把 `libLLVM*.a` 和
头文件装进包；`STRIP_EXTRA=1` 顺带删掉 `opt`/`llc`/`llvm-tblgen` 等用不到的工具。
下次出包应明显小于之前的 286M。
