#!/usr/bin/env bash
# 下载并校验 Google 官方 NDK r28b（只做骨架用，宿主工具会被替换掉）。
# 用法: fetch-ndk.sh [目标目录]   默认 ./ndk-r28b
set -euo pipefail

VERSION=28.1.13356709
ZIP=android-ndk-r28b-linux.zip
URL=${NDK_URL:-https://dl.google.com/android/repository/$ZIP}
SHA1=f574d3165405bd59ffc5edaadac02689075a729f   # 来自 repository2-3.xml
EXPECTED_SIZE=722264879

DEST=${1:-./ndk-r28b}
CACHE=${CACHE:-./.cache}
mkdir -p "$CACHE" "$DEST"

ZIP_PATH=$CACHE/$ZIP

if [ ! -f "$ZIP_PATH" ]; then
  echo "== 下载 $URL"
  curl -fL --retry 5 -o "$ZIP_PATH.part" "$URL"
  mv "$ZIP_PATH.part" "$ZIP_PATH"
fi

echo "== 校验 sha1"
ACTUAL=$(sha1sum "$ZIP_PATH" | cut -d' ' -f1)
if [ "$ACTUAL" != "$SHA1" ]; then
  echo "sha1 不匹配: 期望 $SHA1，实际 $ACTUAL" >&2
  exit 1
fi

SIZE=$(stat -c %s "$ZIP_PATH")
if [ "$SIZE" != "$EXPECTED_SIZE" ]; then
  echo "大小不匹配: 期望 $EXPECTED_SIZE，实际 $SIZE" >&2
  exit 1
fi

echo "== 解包到 $DEST"
rm -rf "$DEST"
mkdir -p "$DEST"
unzip -q "$ZIP_PATH" -d "$DEST"

test -f "$DEST/android-ndk-r28b/source.properties"
grep -q "Pkg.Revision = $VERSION" "$DEST/android-ndk-r28b/source.properties"
echo "NDK_READY $DEST/android-ndk-r28b"
