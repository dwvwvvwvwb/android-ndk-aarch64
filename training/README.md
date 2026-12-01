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

三档的收益不是线性的：`corpus.sh` 就能吃掉大部分该吃的热路径，真实项目主要是
把「大文件的模板深度实例化」「超大 TU 的寄存器分配」「诊断格式化」补上。
只跑 `corpus.sh` 的包也能发，加真实项目是锦上添花。

## CDDA 三档

`training/cdda.sh` 对应上游 `doc/c++/COMPILING.md`：

```sh
CDDA_SRC=~/Cataclysm-DDA CDDA_MODES=curses,tiles scripts/pgo.sh round --rounds 2
```

| 配置 | 怎么编 | 说明 |
|---|---|---|
| `curses` | `make RELEASE=1 LOCALIZE=0` | 一千多个 TU，性价比最高，**建议至少跑这档** |
| `tiles` | `make TILES=1 SOUND=1 RELEASE=1` | 需要 SDL3 ≥ 3.4.0；缺了自动跳过，不影响结果 |
| `android` | `--target=aarch64-linux-android24` + NDK sysroot | 链接基本过不了，只要编过一批 TU 就已经采到 profile |

几个实现上的取舍：

- **每种配置一个 git worktree**。CDDA 是原地 make 构建，三档的 `obj/` 不能复用
  （你说的没错，编译缓存基本不通用），worktree 让它们互不干扰，又只多出源码文本。
- **android 档允许失败**。交叉链接要 SDL3-android 的预编译库，本来就不可能过；
  但 profile 只关心 clang 编 TU 的时候跑了哪些代码，编到哪算哪。
- **不跑产物**。`cataclysm` 跑起来记录的是 cataclysm 的 profile，对 clang 的
  profile 没有任何贡献，纯属浪费时间。

依赖：`scripts/deps-debian.sh --cdda --install`。

## LLVM 自举

```sh
LLVM_SRC=~/llvm-project scripts/pgo.sh round --with-llvm-bootstrap
```

这是官方发布版的训法，覆盖最全（尤其后端和 MC 层），但也是最费时间的一档。
只编 `clang` 目标 + X86/AArch64 后端，大约 60–90 分钟。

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
