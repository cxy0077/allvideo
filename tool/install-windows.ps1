<#
.SYNOPSIS
  在一台干净的 Windows 上装齐构建 Android APK 所需的全部工具链。

.DESCRIPTION
  会装四样东西到 -Root 指定的目录（默认 D:\dev）：
    1. Eclipse Temurin JDK 17        Android Gradle Plugin 要求 17+，系统自带的 Java 8 不够
    2. Android commandline-tools     不装 Android Studio，省 3GB
    3. platform-tools / platform-35 / build-tools
    4. Flutter SDK（当前 stable）

  全部装在用户目录下，不需要管理员权限，也不碰系统里已有的 Java。
  装完会把环境变量写进「用户级」环境变量表，重开终端生效。

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tool\install-windows.ps1

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File tool\install-windows.ps1 -Root E:\devtool
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
  [string]$Root = 'D:\dev',
  [string]$AndroidPlatform = 'android-35',
  [string]$AndroidBuildTools = '35.0.0',
  [switch]$SkipFlutter
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest 带进度条会慢 10 倍

function Step([string]$m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    $m" -ForegroundColor DarkGray }
function Warn([string]$m) { Write-Host "    ! $m" -ForegroundColor Yellow }

function Get-Zip([string]$Url, [string]$Dest) {
  Write-Host "    下载 $Url" -ForegroundColor DarkGray
  Invoke-WebRequest -Uri $Url -OutFile $Dest -UseBasicParsing
}

# 解压出来往往套了一层目录（jdk-17.0.x+y / cmdline-tools），统一拍平到 $Target
function Expand-Flat([string]$Zip, [string]$Target, [string]$InnerName) {
  $tmp = "$Target.extract"
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
  Expand-Archive -Path $Zip -DestinationPath $tmp -Force

  $src = $tmp
  if ($InnerName) {
    $candidate = Join-Path $tmp $InnerName
    if (Test-Path $candidate) { $src = $candidate }
  } else {
    $dirs = @(Get-ChildItem $tmp -Directory)
    if ($dirs.Count -eq 1) { $src = $dirs[0].FullName }
  }

  Remove-Item -Recurse -Force $Target -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path (Split-Path $Target -Parent) | Out-Null
  Move-Item -Path $src -Destination $Target
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
  Remove-Item -Force $Zip -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------- 准备目录

Step "工作目录：$Root"
New-Item -ItemType Directory -Force -Path $Root | Out-Null

$JdkDir   = Join-Path $Root 'jdk17'
$SdkRoot  = Join-Path $Root 'android-sdk'
$CmdLine  = Join-Path $SdkRoot 'cmdline-tools\latest'
$Flutter  = Join-Path $Root 'flutter'

# ---------------------------------------------------------------- JDK 17

if (Test-Path (Join-Path $JdkDir 'bin\java.exe')) {
  Step "JDK 17 已存在，跳过"
} else {
  Step "安装 Eclipse Temurin JDK 17"
  $zip = Join-Path $env:TEMP "jdk17-$([guid]::NewGuid().ToString('N')).zip"
  # Adoptium 的这个端点会 302 到最新 GA 版本，不用自己查版本号
  Get-Zip 'https://api.adoptium.net/v3/binary/latest/17/ga/windows/x64/jdk/hotspot/normal/eclipse' $zip
  Expand-Flat -Zip $zip -Target $JdkDir
  Ok "已装到 $JdkDir"
}

# sdkmanager 自己就要靠 JAVA_HOME 才能跑，先给当前进程设上
$env:JAVA_HOME = $JdkDir
$env:Path = "$JdkDir\bin;$env:Path"

# ------------------------------------------------------- Android SDK 组件

if (Test-Path (Join-Path $CmdLine 'bin\sdkmanager.bat')) {
  Step "commandline-tools 已存在，跳过"
} else {
  Step "下载 Android commandline-tools"
  New-Item -ItemType Directory -Force -Path (Join-Path $SdkRoot 'cmdline-tools') | Out-Null
  $zip = Join-Path $env:TEMP "cmdline-$([guid]::NewGuid().ToString('N')).zip"
  # 11076708 = cmdline-tools 11.0，Google 的 _latest 链接会一直指向较新的稳定版
  Get-Zip 'https://dl.google.com/android/repository/commandlinetools-win-11076708_latest.zip' $zip
  Expand-Flat -Zip $zip -Target $CmdLine -InnerName 'cmdline-tools'
  Ok "已装到 $CmdLine"
}

$SdkManager = Join-Path $CmdLine 'bin\sdkmanager.bat'

Step "接受 Android SDK 许可"
$yes = ("y`r`n" * 40)
$yes | & $SdkManager --sdk_root="$SdkRoot" --licenses | Out-Null

Step "安装 platform-tools / platforms;$AndroidPlatform / build-tools;$AndroidBuildTools"
& $SdkManager --sdk_root="$SdkRoot" `
  'platform-tools' `
  "platforms;$AndroidPlatform" `
  "build-tools;$AndroidBuildTools" | Out-Null
Ok "SDK 组件就绪"

# ---------------------------------------------------------------- Flutter

if ($SkipFlutter) {
  Warn "-SkipFlutter 已指定，不装 Flutter SDK"
} elseif (Test-Path (Join-Path $Flutter 'bin\flutter.bat')) {
  Step "Flutter 已存在，跳过（要升级就手动删掉 $Flutter 再跑一次）"
} else {
  Step "查询 Flutter 当前 stable 版本"
  $meta = Invoke-RestMethod 'https://storage.googleapis.com/flutter_infra_release/releases/releases_windows.json' -UseBasicParsing
  $stableHash = $meta.current_release.stable
  $release = $meta.releases | Where-Object { $_.hash -eq $stableHash } | Select-Object -First 1
  if (-not $release) { throw '拿不到 Flutter stable 版本信息' }
  $url = "$($meta.base_url)/$($release.archive)"
  Ok "版本 $($release.version)，Dart $($release.dart_sdk_version)"

  $zip = Join-Path $env:TEMP "flutter-$([guid]::NewGuid().ToString('N')).zip"
  Get-Zip $url $zip
  Step "解压 Flutter SDK（约 1GB，会慢一会儿）"
  Expand-Flat -Zip $zip -Target $Flutter -InnerName 'flutter'
  Ok "已装到 $Flutter"
}

# ------------------------------------------------------------ 环境变量

Step "写入用户级环境变量"

function Set-UserEnv([string]$Name, [string]$Value) {
  [Environment]::SetEnvironmentVariable($Name, $Value, 'User')
  Set-Item -Path "Env:$Name" -Value $Value
  Ok "$Name = $Value"
}

Set-UserEnv 'JAVA_HOME'       $JdkDir
Set-UserEnv 'ANDROID_HOME'    $SdkRoot
Set-UserEnv 'ANDROID_SDK_ROOT' $SdkRoot

$adds = @("$JdkDir\bin", "$SdkRoot\platform-tools", "$SdkRoot\cmdline-tools\latest\bin")
if (-not $SkipFlutter) { $adds += "$Flutter\bin" }

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (-not $userPath) { $userPath = '' }
$parts = $userPath.Split(';') | Where-Object { $_ -ne '' }
foreach ($a in $adds) {
  if ($parts -notcontains $a) { $parts += $a }
}
$newPath = ($parts -join ';')
[Environment]::SetEnvironmentVariable('Path', $newPath, 'User')
$env:Path = "$($adds -join ';');$env:Path"
Ok "PATH 已追加 $($adds.Count) 项"

# --------------------------------------------------------------- 体检

if (-not $SkipFlutter) {
  $FlutterBat = Join-Path $Flutter 'bin\flutter.bat'

  Step "告诉 Flutter 去哪找 SDK"
  & $FlutterBat config --no-analytics | Out-Null
  & $FlutterBat config --android-sdk "$SdkRoot" --jdk-dir "$JdkDir" | Out-Null

  Step "flutter doctor"
  & $FlutterBat doctor
}

Write-Host @"

============================================================
装完了。

请【关掉当前终端，重开一个】让环境变量生效，然后：

  cd d:\workSpace\allVideo
  bash tool/setup.sh
  flutter build apk --release --split-per-abi

APK 在 build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
============================================================
"@ -ForegroundColor Green
