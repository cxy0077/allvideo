#!/usr/bin/env bash
# 把仓库补齐成一个能直接 `flutter build apk` 的工程。
#
# 平台目录（android/ ios/ windows/ macos/）不入 git —— 它们完全由 Flutter 版本决定，
# 入库只会带来无休止的 merge 冲突。每次需要时重新生成就行。
#
# 用法：
#   bash tool/setup.sh              # 生成 android + windows
#   PLATFORMS=android bash tool/setup.sh
#   PLATFORMS=macos bash tool/setup.sh   # macos-build.yml 用
#   PLATFORMS=ios bash tool/setup.sh     # ios-build.yml 用
set -euo pipefail

cd "$(dirname "$0")/.."

PROJECT_NAME="allvideo"
ORG="com.allvideo"
PLATFORMS="${PLATFORMS:-android,windows}"

echo "==> [1/6] 备份 lib/（flutter create 有可能覆盖 lib/main.dart）"
rm -rf lib.bak
cp -r lib lib.bak

echo "==> [2/6] 生成平台工程：$PLATFORMS"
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

echo "==> [3/6] 打 Android 补丁"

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

  # 「首次导入手机视频」(core/local_video_scan.dart):读公共媒体目录的权限。
  # Android 13+ 走 READ_MEDIA_VIDEO;老系统 READ_EXTERNAL_STORAGE(到 32 为止,
  # 33+ 系统直接忽略它)。运行时弹窗由 permission_handler 发起。
  if ! grep -q 'READ_MEDIA_VIDEO' "$MANIFEST"; then
    sed -i 's|<application|<uses-permission android:name="android.permission.READ_MEDIA_VIDEO"/>\n    <uses-permission android:name="android.permission.READ_EXTERNAL_STORAGE" android:maxSdkVersion="32"/>\n    <application|' "$MANIFEST"
    echo "    + READ_MEDIA_VIDEO / READ_EXTERNAL_STORAGE 权限"
  fi

  # Android 10 的 scoped-storage 豁免:不开的话 File API 直读公共目录被拒。
  # 11+ 的系统忽略此标记、按上面的媒体权限放行,不受影响。
  if ! grep -q 'requestLegacyExternalStorage' "$MANIFEST"; then
    sed -i 's|<application|<application android:requestLegacyExternalStorage="true"|' "$MANIFEST"
    echo "    + requestLegacyExternalStorage"
  fi

  # 桌面上显示的应用名
  sed -i 's|android:label="[^"]*"|android:label="AllVideo"|' "$MANIFEST"
  echo "    * 应用名 -> AllVideo"
else
  # 花括号必须加：macOS 自带 bash 3.2 会把紧跟变量名的全角逗号粘进变量名，
  # 变成 MANIFEST<乱码> 触发 set -u 的 unbound variable（Linux bash 5 没这问题，
  # 所以 Android CI 从没暴露过）。
  echo "    ! 没找到 ${MANIFEST}，跳过"
fi

# media_kit 要求 minSdk 21。Flutter 默认值本来就是 21，这里显式钉死，
# 免得哪天默认值变了导致 libmpv 的 .so 加载失败。
for f in android/app/build.gradle android/app/build.gradle.kts; do
  [[ -f "$f" ]] || continue
  sed -i 's/minSdkVersion flutter\.minSdkVersion/minSdkVersion 21/' "$f"
  sed -i 's/minSdk = flutter\.minSdkVersion/minSdk = 21/' "$f"

  # media_kit_libs_android_video / media_kit_video 明确要求 compileSdk 36。
  # 低于 36 时 Gradle 只会警告，但某些 AGP 组合会直接失败，所以抬上去。
  sed -i 's/compileSdk = flutter\.compileSdkVersion/compileSdk = 36/' "$f"
  sed -i 's/compileSdkVersion flutter\.compileSdkVersion/compileSdkVersion 36/' "$f"
  sed -i -E 's/compileSdk = 3[0-5]\b/compileSdk = 36/' "$f"
  sed -i -E 's/compileSdkVersion 3[0-5]\b/compileSdkVersion 36/' "$f"
  echo "    * $f: minSdk -> 21, compileSdk -> 36"
done

# screen_brightness_android（media_kit_video 的传递依赖，甩不掉）在 build.gradle.kts
# 里用了 Kotlin 2.x 才引入的 compilerOptions {} DSL。Kotlin 1.8/1.9 会在 Gradle
# configure 阶段抛 KotlinAndroidProjectExtension.compilerOptions(Function1) 然后整个构建挂掉。
#
# 只在检测到 1.x 时才抬到 2.1.0；Flutter 模板已经给 2.x 的话这里是空操作。
# 用 /addr/ s/// 把替换限制在含 kotlin 插件 id 的那一行 —— 否则会把同一文件里
# flutter-plugin-loader 的 version "1.0.0" 也一起改掉。
for f in android/settings.gradle android/settings.gradle.kts; do
  [[ -f "$f" ]] || continue
  if grep -qE 'org\.jetbrains\.kotlin\.android.*version "1\.' "$f"; then
    sed -i -E '/org\.jetbrains\.kotlin\.android/ s/version "1\.[0-9]+(\.[0-9]+)?"/version "2.1.0"/' "$f"
    echo "    * $f: Kotlin 1.x -> 2.1.0"
  fi
done

# --- 把所有 Flutter 插件子工程的 compileSdk 也抬到 36 ------------------------
# 上面只改了 android/app/build.gradle，那是不够的：每个 Flutter 插件都是一个独立的
# Gradle 子工程，compileSdk 写死在它自己 pub-cache 里的 android/build.gradle 里。
# file_picker 8.x 写的是 34，而它的传递依赖 flutter_plugin_android_lifecycle 要求 36，
# 于是 :file_picker:checkReleaseAarMetadata 直接失败。
#
# 挂点必须是 settings.gradle 的 gradle.beforeProject，不能是根 build.gradle 的
# subprojects { afterEvaluate { } }。后者会抛：
#   Cannot run Project.afterEvaluate(Action) when the project is already evaluated.
# 因为 Flutter 的 Gradle 插件会触发 evaluationDependsOnChildren，等根工程脚本跑到
# subprojects{} 时，部分子工程已经 evaluate 完了，再注册 afterEvaluate 就非法。
#
# beforeProject 在每个 project 求值「之前」触发，此时注册 afterEvaluate 永远合法；
# 而且我们的回调注册得比 AGP 自己的早 → 先执行，正好赶在 AGP 配置任务之前改完值。
MARK='tool/setup.sh 注入的 compileSdk 覆盖'
SETTINGS_GRADLE=''
for f in android/settings.gradle.kts android/settings.gradle; do
  if [[ -f "$f" ]]; then SETTINGS_GRADLE="$f"; break; fi
done

if [[ -z "$SETTINGS_GRADLE" ]]; then
  echo "    ! 没找到 settings.gradle(.kts)，跳过子工程 compileSdk 覆盖"
elif grep -q "$MARK" "$SETTINGS_GRADLE"; then
  echo "    = $SETTINGS_GRADLE 已注入过，跳过"
elif [[ "$SETTINGS_GRADLE" == *.kts ]]; then
  cat >> "$SETTINGS_GRADLE" <<'KTS'

// --- tool/setup.sh 注入的 compileSdk 覆盖 ---
// 用反射而不是 extensions.configure<BaseExtension>：后者要求脚本能解析到 AGP 的类型，
// 跨 Flutter / AGP 版本不稳；反射只依赖 java.lang.reflect，一定能编译过。
// Gradle Kotlin DSL 给 org.gradle.api.Action 装了 sam-with-receiver，
// 所以 beforeProject / afterEvaluate 的 lambda 里 this 就是 Project。
gradle.beforeProject {
    afterEvaluate {
        val androidExt = extensions.findByName("android") ?: return@afterEvaluate
        val target = 36
        val ms = androidExt.javaClass.methods

        // 已经 >= 36 的工程不要动，否则等于把它降级
        val getter = ms.firstOrNull { it.name == "getCompileSdk" && it.parameterTypes.isEmpty() }
        val current = getter?.let { runCatching { it.invoke(androidExt) as? Int }.getOrNull() }
        if (current != null && current >= target) return@afterEvaluate

        // AGP 各版本暴露的写法不一样（setCompileSdk / setCompileSdkVersion /
        // compileSdkVersion(int)），按顺序试，第一个成功的就用它。
        var applied = false
        for (m in ms) {
            if (m.parameterTypes.size != 1) continue
            if (m.name != "setCompileSdk" && m.name != "setCompileSdkVersion") continue
            if (runCatching { m.invoke(androidExt, target) }.isSuccess) {
                applied = true
                break
            }
        }
        if (!applied) {
            ms.firstOrNull {
                it.name == "compileSdkVersion" &&
                    it.parameterTypes.size == 1 &&
                    it.parameterTypes[0] == Int::class.javaPrimitiveType
            }?.let { runCatching { it.invoke(androidExt, target) } }
        }

        // 关掉 release 的 lint vital：个人项目里它只贡献几分钟构建时间和偶发的
        // lint 自身崩溃（webview_flutter_android 的生成代码在 JDK<21 上必崩）。
        // 双保险：CI 已升 JDK 21，这里再把它关掉。
        runCatching {
            val lint = ms.firstOrNull { it.name == "getLint" && it.parameterTypes.isEmpty() }
                ?.invoke(androidExt)
            lint?.javaClass?.methods
                ?.firstOrNull { it.name == "setCheckReleaseBuilds" && it.parameterTypes.size == 1 }
                ?.invoke(lint, false)
        }
    }
}
KTS
  echo "    + $SETTINGS_GRADLE: beforeProject compileSdk -> 36 (Kotlin DSL)"
else
  cat >> "$SETTINGS_GRADLE" <<'GROOVY'

// --- tool/setup.sh 注入的 compileSdk 覆盖 ---
gradle.beforeProject { p ->
    p.afterEvaluate {
        if (p.hasProperty('android')) {
            def ext = p.android
            def current = null
            try { current = ext.compileSdk } catch (ignored) { }
            if (current == null || current < 36) {
                try { ext.compileSdk = 36 } catch (ignored) { ext.compileSdkVersion 36 }
            }
            // 同 Kotlin DSL 分支：关掉 release 的 lint vital
            try { ext.lint.checkReleaseBuilds = false } catch (ignored) { }
        }
    }
}
GROOVY
  echo "    + $SETTINGS_GRADLE: beforeProject compileSdk -> 36 (Groovy)"
fi

echo "==> [4/6] 打 macOS 补丁"

# macOS 沙盒:Flutter 模板生成的 Release.entitlements 只有 app-sandbox,
# 没有 network.client —— Release 构建里所有 HTTP(搜索/播放/热榜)都会被
# 沙盒静默拦死,是 macOS 桌面版最阴的坑。这里整份重写成已知良好的内容:
# network.client(联网) + files.user-selected.read-write(file_picker 选本地视频)。
# DebugProfile.entitlements 模板自带 network.client,不用动。
if [[ -d macos/Runner ]]; then
  cat > macos/Runner/Release.entitlements <<'ENTITLEMENTS'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<true/>
	<key>com.apple.security.network.client</key>
	<true/>
	<key>com.apple.security.files.user-selected.read-write</key>
	<true/>
</dict>
</plist>
ENTITLEMENTS
  echo "    * Release.entitlements: +network.client +files.user-selected"
else
  echo "    ! 没找到 macos/Runner,跳过"
fi

echo "==> [5/6] 打 iOS 补丁"

# iOS 的 ATS(传输安全)默认禁止明文 http —— 而大量采集站/直播源就是 http 的。
# 不放宽的话 iOS 版一播 http 流就被系统静默掐断(Android 侧对应
# usesCleartextTraffic)。整段 NSAppTransportSecurity 插进 Info.plist。
if [[ -d ios/Runner ]]; then
  PLIST=ios/Runner/Info.plist
  if grep -q 'NSAppTransportSecurity' "$PLIST"; then
    echo "    = $PLIST 已含 NSAppTransportSecurity,跳过"
  else
    python3 - "$PLIST" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding='utf-8').read()
block = (
    "\t<key>NSAppTransportSecurity</key>\n"
    "\t<dict>\n"
    "\t\t<key>NSAllowsArbitraryLoads</key>\n"
    "\t\t<true/>\n"
    "\t</dict>\n"
)
i = s.rfind("</dict>")
if i < 0:
    sys.exit("Info.plist 结构异常:找不到 </dict>")
open(p, "w", encoding="utf-8").write(s[:i] + block + s[i:])
print("    + NSAppTransportSecurity/NSAllowsArbitraryLoads")
PY
  fi
else
  echo "    ! 没找到 ios/Runner,跳过"
fi

echo "==> [6/6] flutter pub get"
flutter pub get

echo
echo "完成。接下来："
echo "  flutter build apk --release --split-per-abi"
echo
echo "产物在 build/app/outputs/flutter-apk/"
echo "  app-arm64-v8a-release.apk      <- 绝大多数手机装这个"
echo "  app-armeabi-v7a-release.apk    <- 老的 32 位设备"
echo "  app-x86_64-release.apk         <- 模拟器"
