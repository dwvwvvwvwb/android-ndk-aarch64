#!/usr/bin/env bash
# 下载并校验 Google 官方 NDK r28b（只做骨架用，宿主工具会被替换掉）。
#
# 用法: fetch-ndk.sh [--sysroot-only] [目标目录]      默认 <仓库>/ndk-r28b
#
# 解包后会去掉 zip 里的 android-ndk-r28b/ 这一层，**目标目录本身就是 NDK 根**，
# 可以直接传给 makedk.sh：
#   scripts/fetch-ndk.sh ./ndk-r28b
#   scripts/makedk.sh ./ndk-r28b ./llvm-install out/android-ndk-r28b
#
# --sysroot-only 只解 source.properties 和 sysroot（约 1GB，完整包约 4.5GB）。
# 训练时 android 档只用 sysroot（头文件 + 目标 .so/.a，纯数据），NDK 里的
# clang/tblgen 这些宿主工具一个都不会被执行 —— 手机上跑训练用这个就够了。
#
# 环境变量: NDK_URL 换镜像；CACHE 换缓存目录；NDK_SKIP_VERIFY=1 跳过 sha1/大小校验（仅测试用）
set -euo pipefail

VERSION=28.1.13356709
INNER=android-ndk-r28b
ZIP=$INNER-linux.zip
URL=${NDK_URL:-https://dl.google.com/android/repository/$ZIP}
SHA1=f574d3165405bd59ffc5edaadac02689075a729f   # 来自 repository2-3.xml
EXPECTED_SIZE=722264879
PREBUILT=${PREBUILT:-linux-x86_64}

ROOT=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "错误: $*" >&2; exit 1; }

SYSROOT_ONLY=0
DEST_ARG=
for a in "$@"; do
  case $a in
    --sysroot-only) SYSROOT_ONLY=1 ;;
    -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "未知选项: $a（只支持 --sysroot-only）" ;;
    *) DEST_ARG=$a ;;
  esac
done
DEST=$(realpath -m "${DEST_ARG:-$ROOT/ndk-r28b}")
CACHE=${CACHE:-$ROOT/.cache}

# 这个脚本会对 $DEST 执行 rm -rf，先挡住会误删的取值
case $DEST in
  / | "$HOME" | "$ROOT") die "拒绝把目标目录设为 $DEST" ;;
esac
case "$ROOT" in "$DEST"/*) die "目标目录 $DEST 包含了仓库本身" ;; esac
case "$HOME" in "$DEST"/*) die "目标目录 $DEST 包含了家目录" ;; esac

mkdir -p "$CACHE" "$(dirname "$DEST")"
ZIP_PATH=$CACHE/$ZIP

ndk_ready() {
  [ -f "$DEST/source.properties" ] &&
    grep -q "^Pkg.Revision = $VERSION" "$DEST/source.properties" || return 1
  # sysroot-only 的目录没有 host 工具，别让「源码齐全」掩盖「训练用不了」
  [ "$SYSROOT_ONLY" = 0 ] || [ -d "$DEST/toolchains/llvm/prebuilt/$PREBUILT/sysroot" ]
}

if [ -f "$DEST/.sysroot-only" ] && [ "$SYSROOT_ONLY" = 0 ]; then
  echo "== $DEST 只有 sysroot，按完整包重新解一次"
elif ndk_ready; then
  echo "NDK_READY $DEST（已存在，跳过下载与解包）"
  exit 0
fi

if [ ! -f "$ZIP_PATH" ]; then
  echo "== 下载 $URL"
  curl -fL --retry 5 -o "$ZIP_PATH.part" "$URL"
  mv "$ZIP_PATH.part" "$ZIP_PATH"
fi

if [ "${NDK_SKIP_VERIFY:-0}" = 1 ]; then
  echo "== 跳过校验（NDK_SKIP_VERIFY=1）"
else
  echo "== 校验 sha1"
  ACTUAL=$(sha1sum "$ZIP_PATH" | cut -d' ' -f1)
  [ "$ACTUAL" = "$SHA1" ] || die "sha1 不匹配: 期望 $SHA1，实际 $ACTUAL"

  SIZE=$(stat -c %s "$ZIP_PATH")
  [ "$SIZE" = "$EXPECTED_SIZE" ] || die "大小不匹配: 期望 $EXPECTED_SIZE，实际 $SIZE"
fi

echo "== 解包到 $DEST"
# 解到同分区的临时目录再 mv，避免跨设备复制几百 MB；
# 同时把 zip 内的 android-ndk-r28b/ 这一层消掉。
TMP=$(mktemp -d "$(dirname "$DEST")/.ndk-unpack.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
if [ "$SYSROOT_ONLY" = 1 ]; then
  unzip -q "$ZIP_PATH" "$INNER/source.properties" \
    "$INNER/toolchains/llvm/prebuilt/$PREBUILT/sysroot/*" -d "$TMP" ||
    die "只解 sysroot 失败（unzip 退出码 $?）"
else
  unzip -q "$ZIP_PATH" -d "$TMP" || die "解包失败（unzip 退出码 $?）"
fi

[ -f "$TMP/$INNER/source.properties" ] ||
  die "压缩包里没有 $INNER/source.properties，可能不是官方 NDK 包"
if [ "$SYSROOT_ONLY" = 1 ]; then
  [ -d "$TMP/$INNER/toolchains/llvm/prebuilt/$PREBUILT/sysroot" ] ||
    die "压缩包里没有 toolchains/llvm/prebuilt/$PREBUILT/sysroot（PREBUILT=$PREBUILT 不对？）"
fi

rm -rf "$DEST"
mv "$TMP/$INNER" "$DEST"

grep -q "^Pkg.Revision = $VERSION" "$DEST/source.properties" ||
  die "$DEST/source.properties 里没有 Pkg.Revision = $VERSION"
[ "$SYSROOT_ONLY" = 0 ] || : >"$DEST/.sysroot-only"
echo "NDK_READY $DEST"
if [ "$SYSROOT_ONLY" = 1 ]; then
  echo "  只有 sysroot（$(du -sh "$DEST" 2>/dev/null | cut -f1)）：够训练，不能当 NDK 发布物"
fi
