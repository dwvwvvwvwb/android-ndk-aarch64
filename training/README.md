# 训练语料

PGO 的质量几乎完全取决于「用插桩 clang 跑什么」。`scripts/pgo.sh` 默认调用
`corpus.sh`，它生成一批模板/STL/诊断密集的 C++，覆盖 clang 的常见热路径
（模板实例化、重载决议、诊断格式化、代码生成）。

## 换成自己的 workload

任何可执行的脚本都行，只要遵守两条约定：

1. 用环境变量 `$CLANGXX` 来编译（pgo.sh 会把它指向插桩过的 clang++，
   `$CLANG` 是 clang）；
2. 尽量编译**真实项目**，而不是只跑 `--version`，否则 profile 里几乎没有有效计数。

```sh
# my-workload.sh
set -euo pipefail
# 例：把 CDDA 的 Android 部分整个编一遍
cmake -S ~/src/CDDA/android/app/src/main/cpp -B /tmp/cdda-build \
  -DCMAKE_C_COMPILER="$CLANG" -DCMAKE_CXX_COMPILER="$CLANGXX"
cmake --build /tmp/cdda-build -j "${JOBS:-4}"
```

然后：

```sh
TRAIN=./my-workload.sh scripts/pgo.sh round
```

## 选什么当语料

- **LLVM 自己**是最标准的语料（官方发布版就是这么训的），但要有完整构建目录，
  直接在源码树上编单文件缺生成的头文件，容易失败。
- **CDDA / 你自己的 C++ 项目**更贴近实际用途，收益通常比通用语料更明显。
- 混合两类各跑一遍最稳；只训一个仓库会略微偏。

参考 `docs/pgo-bolt.md` 里的取舍说明。
