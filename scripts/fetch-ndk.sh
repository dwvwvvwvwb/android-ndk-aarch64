#!/usr/bin/env bash
# 下载并校验 Google 官方 NDK r28b（只做骨架用，宿主工具会被替换掉）。
#
# 用法: fetch-ndk.sh [目标目录]      默认 <仓库>/ndk-r28b
#
# 解包后会去掉 zip 里的 android-ndk-r28b/ 这一层，**目标目录本身就是 NDK 根**，
# 可以直接传给 makedk.sh：
#   scripts/fetch-ndk.sh ./ndk-r28b
#   scripts/makedk.sh ./ndk-r28b ./llvm-install out/android-ndk-r28b
#
# 环境变量: NDK_URL 换镜像；CACHE 换缓存目录；NDK_SKIP_VERIFY=1 跳过 sha1/大小校验（仅测试用）
set -euo pipefail

VERSION=28.1.13356709
INNER=android-ndk-r28b
ZIP=$INNER-linux.zip
URL=${NDK_URL:-https://dl.google.com/android/repository/$ZIP}
SHA1=f574d3165405bd59ffc5edaadac02689075a729f   # 来自 repository2-3.xml
EXPECTED_SIZE=722264879

ROOT=$(cd "$(dirname "$0")/.." && pwd)
DEST=$(realpath -m "${1:-$ROOT/ndk-r28b}")
CACHE=${CACHE:-$ROOT/.cache}

die() { echo "错误: $*" >&2; exit 1; }

# 这个脚本会对 $DEST 执行 rm -rf，先挡住会误删的取值
case $DEST in
  / | "$HOME" | "$ROOT") die "拒绝把目标目录设为 $DEST" ;;
esac
case "$ROOT" in "$DEST"/*) die "目标目录 $DEST 包含了仓库本身" ;; esac
case "$HOME" in "$DEST"/*) die "目标目录 $DEST 包含了家目录" ;; esac

mkdir -p "$CACHE" "$(dirname "$DEST")"
ZIP_PATH=$CACHE/$ZIP

if [ -f "$DEST/source.properties" ] &&
  grep -q "^Pkg.Revision = $VERSION" "$DEST/source.properties"; then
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
unzip -q "$ZIP_PATH" -d "$TMP"

[ -f "$TMP/$INNER/source.properties" ] ||
  die "压缩包里没有 $INNER/source.properties，可能不是官方 NDK 包"

rm -rf "$DEST"
mv "$TMP/$INNER" "$DEST"

grep -q "^Pkg.Revision = $VERSION" "$DEST/source.properties" ||
  die "$DEST/source.properties 里没有 Pkg.Revision = $VERSION"
echo "NDK_READY $DEST"
