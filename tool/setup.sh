#!/usr/bin/env bash
# 把仓库补齐成一个能直接 `flutter build apk` 的工程。
#
# 平台目录（android/ ios/ windows/）不入 git —— 它们完全由 Flutter 版本决定，
# 入库只会带来无休止的 merge 冲突。每次需要时重新生成就行。
#
# 用法：
#   bash tool/setup.sh              # 生成 android + windows
#   PLATFORMS=android bash tool/setup.sh
set -euo pipefail

cd "$(dirname "$0")/.."

PROJECT_NAME="allvideo"
ORG="com.allvideo"
PLATFORMS="${PLATFORMS:-android,windows}"

echo "==> [1/4] 备份 lib/（flutter create 有可能覆盖 lib/main.dart）"
rm -rf lib.bak
cp -r lib lib.bak

echo "==> [2/4] 生成平台工程：$PLATFORMS"
flutter create . \
  --project-name "$PROJECT_NAME" \
  --org "$ORG" \
  --platforms="$PLATFORMS"

echo "    恢复 lib/"
rm -rf lib
mv lib.bak lib

# flutter create 会生成一个默认的 test/widget_test.dart，里面 import 了
# `package:allvideo/main.dart` 然后 new 一个根本不存在的 MyApp ——
# 留着它 `flutter analyze` 必红。我们有自己的 test/m3u_test.dart。
if [[ -f test/widget_test.dart ]]; then
  rm -f test/widget_test.dart
  echo "    - 删掉模板生成的 test/widget_test.dart"
fi

echo "==> [3/4] 打 Android 补丁"

MANIFEST="android/app/src/main/AndroidManifest.xml"
if [[ -f "$MANIFEST" ]]; then
  # 拉取远程 M3U / 播放网络流必须要 INTERNET 权限
  if ! grep -q 'android.permission.INTERNET' "$MANIFEST"; then
    sed -i 's|<application|<uses-permission android:name="android.permission.INTERNET"/>\n    <application|' "$MANIFEST"
    echo "    + INTERNET 权限"
  fi

  # 相当一部分播放列表地址是明文 http，不开这个会被 Android 9+ 默认拦掉
  if ! grep -q 'usesCleartextTraffic' "$MANIFEST"; then
    sed -i 's|<application|<application android:usesCleartextTraffic="true"|' "$MANIFEST"
    echo "    + usesCleartextTraffic"
  fi

  # 桌面上显示的应用名
  sed -i 's|android:label="[^"]*"|android:label="AllVideo"|' "$MANIFEST"
  echo "    * 应用名 -> AllVideo"
else
  echo "    ! 没找到 $MANIFEST，跳过"
fi

# media_kit 要求 minSdk 21。Flutter 默认值本来就是 21，这里显式钉死，
# 免得哪天默认值变了导致 libmpv 的 .so 加载失败。
for f in android/app/build.gradle android/app/build.gradle.kts; do
  [[ -f "$f" ]] || continue
  sed -i 's/minSdkVersion flutter\.minSdkVersion/minSdkVersion 21/' "$f"
  sed -i 's/minSdk = flutter\.minSdkVersion/minSdk = 21/' "$f"
  echo "    * $f: minSdk -> 21"
done

echo "==> [4/4] flutter pub get"
flutter pub get

echo
echo "完成。接下来："
echo "  flutter build apk --release --split-per-abi"
echo
echo "产物在 build/app/outputs/flutter-apk/"
echo "  app-arm64-v8a-release.apk      <- 绝大多数手机装这个"
echo "  app-armeabi-v7a-release.apk    <- 老的 32 位设备"
echo "  app-x86_64-release.apk         <- 模拟器"
