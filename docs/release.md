# 发布

一次发布的完整流程。产物是「tar 包 + 校验和 + profile + 发布说明」，全部挂在
GitHub Release 上；仓库不存二进制。

## 0. 发布前检查

这几条任何一条不过就别打tag。

```bash
# 单元/冒烟：全部离线，x86_64 上几秒跑完
for t in tests/*-smoke.sh; do bash "$t" || { echo "FAIL $t"; exit 1; }; done

# 静态自检（x86_64 可跑）
scripts/verify.sh out/android-ndk-r28b --quick
```

**真机验收**（必须，`--quick` 查不出运行时问题）：把包解到 aarch64 设备上，
`scripts/verify.sh out/android-ndk-r28b` 不加 `--quick`，它会用包里的 clang 编
`tests/` 的样例，走一遍 CMake 工具链和 `ndk-build`。`HOST_TAG`、Termux 的
`CMAKE_HOST_SYSTEM_NAME` 补丁这类问题只有这一步能暴露。

再确认两件事：

```bash
# 1) profile 里的源码根只有一个（多个也没关系，但要知道是哪几个）
llvm-profdata show --all-functions ~/pgo-work-arm/profdata/round-1.profdata \
| grep '^  /' | sed 's|;.*||; s|:[^/:]*$||' | sed 's|/[^/]*$||' | sort | uniq -c | sort -rn

# 2) commit 三方一致：源码 HEAD、clang 版本串、profile 文件名
git -C ~/llvm-project rev-parse HEAD
```

commit 不一致时 profile 基本作废——IR PGO 的键是 (mangled名, CFG哈希)，换 commit
哈希就对不上。`clang --version` 输出里那串 commit 必须等于 `rev-parse HEAD`。

## 1. 重打主包

`ARCHIVE_TOP` 让 tar 名带架构（避免和官方 `android-ndk-r28b` 混），三个 PGO 变量
写进 `BUILD-INFO.txt`：

```bash
C=$(git -C ~/llvm-project rev-parse --short HEAD)

ARCHIVE_TOP=android-ndk-r28b-aarch64 \
LLVM_COMMIT=$C \
PROFILE=llvm-profdata-r28b-$C.profdata \
PGO_TRAIN_HOST=aarch64/Termux \
  scripts/makedk.sh ./ndk-r28b ~/pgo-work-arm/llvm-install-pgo out/android-ndk-r28b
```

产物：`out/android-ndk-r28b-aarch64.tar.xz` + 同名 `.sha256`，顶层目录
`android-ndk-r28b-aarch64`。

## 2. 打 profile 包

**发原始的 `round-1.profdata`，不发 `relocated` 那份。** 理由见
[docs/pgo-bolt.md](pgo-bolt.md)：relocated 里写死的是本机路径，对别人既不可预测
也不可用，还抹掉了训练环境的事实；原始那份配合 `LLVM_SRC` / `PROFILE_ROOT_MAP`
能改写成对方自己的路径。

```bash
C=$(git -C ~/llvm-project rev-parse --short HEAD)
mkdir -p out/pgo
cp ~/pgo-work-arm/profdata/round-1.profdata out/pgo/llvm-profdata-r28b-$C.profdata
( cd out/pgo && sha256sum *.profdata > SHA256SUMS \
    && tar -cJf ../llvm-profdata-r28b-$C.tar.xz llvm-profdata-r28b-$C.profdata SHA256SUMS )
```

不要打包整个 `pgo-work-arm`（十几 GB，含构建树和中间产物）。

这份 profile 里是四路语料累加的结果：合成 C++、LLVM 自举、SDL3、CDDA
（`curses` / `tiles` / `android` 三档）。写发布说明时四路都要列，档位也别省：
`curses` 那档 TU 最多、贡献的前端计数最厚；`android` 那档才有交叉到目标的部分。
**自举尤其不能漏**——它才是后端/MC 那部分计数的唯一来源，只说 CDDA 会让人误以为
profile 只覆盖前端。

## 3. 填 RELEASE-NOTES

仓库根的 [RELEASE-NOTES.md](../RELEASE-NOTES.md) 是模板兼成品，替换两处占位：

- `LLVM commit` 那一格：填 `git rev-parse HEAD` 的**完整**哈希（短哈希也行，
  但要和 profile 文件名一致）；
- 安装、PGO、已知限制、校验四节里凡是 `<commit>` 的地方。

数据类内容按本次 `pgo.sh build` / `makedk.sh` 的日志更新，别沿用上一次：

- 「关于 PGO」里的 mismatch 条数与丢弃计数；
- 「性能」表：同机同 TU 的耗时与峰值 RSS（lzhiyong 的 r29 那份要不要重测，取决于
  clang 21 有没有换过版本）；
- 解包体积与 tar.xz 体积（strip 前后差得多，别抄旧值）。

## 4. 打 tag 并发布

tag 带架构：`r28b-aarch64.<序号>`（当前 `.2`），和官方 `r28b` 区分。

```bash
TAG=r28b-aarch64.2      # 每次发布递增

git add RELEASE-NOTES.md README.md
git commit -m "发布说明：$TAG"
git tag -a "$TAG" -m "NDK r28b aarch64 宿主，IR PGO"
git push origin master --tags

gh release create "$TAG" \
  out/android-ndk-r28b-aarch64.tar.xz \
  out/android-ndk-r28b-aarch64.tar.xz.sha256 \
  out/llvm-profdata-r28b-$C.tar.xz \
  out/pgo/SHA256SUMS \
  --title "Android NDK r28b · aarch64 宿主 · PGO" \
  --notes-file RELEASE-NOTES.md
```

## 5. 发布后核对

换一台机器（至少换个目录）走一遍下载方的路径：

```bash
wget <release 里的 tar.xz 和 .sha256>
sha256sum -c android-ndk-r28b-aarch64.tar.xz.sha256
tar -xf android-ndk-r28b-aarch64.tar.xz
scripts/verify.sh android-ndk-r28b-aarch64 --quick
cat android-ndk-r28b-aarch64/BUILD-INFO.txt   # commit / PGO / profile 三项都在
```

顺手更新 README 的「现状」表：「发布产物」那行和「暂无下载」的警告块要改成指向
这次 Release。

## 常见坑

| 症状 | 原因 |
|---|---|
| 下载者说「PGO 没效果」 | 他用的 profile 和源码 commit 不一致，或 `LLVM_SRC` 没设导致没改写 |
| `BUILD-INFO` 里 PGO 写着「未声明」 | 打包时漏传 `PROFILE` |
| tar 名和官方撞车 | 忘了 `ARCHIVE_TOP` |
| 发布包在 aarch64 上 `HOST_TAG` 为空 | Termux 的 CMake 补丁没打上，`verify.sh` 不加 `--quick` 能抓到 |
