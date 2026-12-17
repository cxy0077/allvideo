# AllVideo

本地优先的跨平台视频播放器。**没有账号、没有后端服务器、不上传任何数据** —— 媒体库、收藏、观看进度全部只存在这台设备的一个 SQLite 文件里，卸载即清空。

播放内核是 mpv（libmpv），支持 HLS / DASH / MKV / 多音轨 / 内嵌字幕 / 倍速。

> 请只播放你有权访问的内容：你自己买的、自己录的、公有领域的、CC 协议的、你订阅的服务发给你的播放列表、你局域网 NAS 上的文件。

---

## 拿到 APK

### 路子 A：GitHub Actions 云端出包（本机零安装，推荐）

你机器上现在没有 Flutter、没有 Android SDK，Java 还是 1.8（Android Gradle Plugin 要 17+）。云端构建能绕开这一切。

```bash
cd d:\workSpace\allVideo
git init -b main
git add .
git commit -m "init: AllVideo 本地优先播放器"

# 在 GitHub 上新建一个空仓库（不要勾 README / .gitignore），然后：
git remote add origin https://github.com/<你的用户名>/allvideo.git
git push -u origin main
```

推上去之后 workflow 会自动跑。几分钟后：

**仓库页面 → Actions → 点最新那次运行 → 页面底部 Artifacts → 下载 `allvideo-android-apk`**

解压得到：

| 文件 | 装哪 |
|---|---|
| `app-arm64-v8a-release.apk` | **绝大多数手机装这个** |
| `app-armeabi-v7a-release.apk` | 老的 32 位设备 |
| `app-x86_64-release.apk` | 安卓模拟器 |
| `app-release.apk` | 通用包，三个架构都塞进去了，体积最大 |

传到手机点开安装即可（需要在系统设置里允许「安装未知来源应用」）。

### 路子 B：本地构建

先装工具链（JDK 17 + Android SDK + Flutter，全程不需要管理员权限，也不碰你系统里已有的 Java 8）：

```powershell
cd d:\workSpace\allVideo
powershell -ExecutionPolicy Bypass -File tool\install-windows.ps1
```

默认装到 `D:\dev`，想换地方加 `-Root E:\devtool`。**装完必须关掉终端重开一个**，环境变量才生效。

然后生成 APK：

```bash
bash tool/setup.sh
flutter build apk --release --split-per-abi
```

产物在 `build/app/outputs/flutter-apk/`。

首次构建要下 Gradle 和一堆依赖，慢是正常的，10 分钟以内都算合理。之后再构建就是增量了。

---

## 工程是怎么组织的

```
lib/
├── main.dart                 启动入口：MediaKit 初始化、健康度统计接入、下载任务恢复
├── app.dart                  MaterialApp + 五 tab 外壳（首页/分类/收藏/本地/我的）+ 每周验证码门锁
├── core/
│   ├── database.dart         SQLite 单例，schema 建表
│   ├── theme.dart            暗色主题
│   ├── format.dart           时长 / 相对时间 / 标题格式化（不引 intl）
│   ├── episode.dart          剧名/季/集解析 + 跨源归一键（含繁→简折叠）
│   ├── local_video_scan.dart 首次进「本地」tab 扫公共媒体目录导入手机视频
│   └── nav.dart              进播放页、长按条目的操作菜单
├── models/                   Source / MediaItem / ApiSourceConfig + 稳定 ID 计算
├── data/
│   ├── m3u.dart / cms.dart   M3U / 苹果CMS 解析
│   ├── aggregator.dart       多源聚合搜索 + 按剧分组 + 跨源同集匹配
│   ├── api_client.dart       自定义 API 源 HTTP 层
│   ├── subscription.dart     TVBox 订阅导入
│   ├── downloader.dart       离线缓存：直链断点续传 + HLS 逐段下载
│   ├── backup.dart           全量备份/恢复（源 + 收藏/进度/历史）
│   ├── source_health.dart    源健康度（搜索成功率/延迟，换源排序用）
│   ├── update_check.dart     应用内检查更新（latest Release）
│   ├── subtitles.dart        在线字幕（OpenSubtitles / assrt）
│   └── repository.dart       所有落盘读写的唯一入口
├── state/library_state.dart  ChangeNotifier + InheritedNotifier（没用 provider）
├── screens/                  首页热榜 / 分类浏览 / 收藏片库 / 本地 / 我的 / 播放器 / 源管理
└── widgets/media_card.dart   卡片 / 列表行 / 进度条 / 空状态
```

`android/`、`windows/` 这些平台目录**不入 git**（见 `.gitignore`）—— 它们完全由 Flutter 版本决定，入库只会带来没完没了的冲突。每次需要时 `bash tool/setup.sh` 重新生成，脚本会顺带打好 Android 权限（INTERNET / 媒体读取）和 minSdk 的补丁。

---

## 三种源

| 类型 | 说明 |
|---|---|
| **播放列表地址** | 一个 http(s) 的 M3U / M3U8 / TXT 链接，App 拉下来解析入库 |
| **本地播放列表文件** | 选一个 `.m3u` / `.m3u8` / `.txt` 文件 |
| **扫描本地文件夹** | 把目录（含子目录）里的视频文件建成一个源 |

解析支持标准 M3U 扩展属性：

```
#EXTM3U
#EXTINF:-1 tvg-logo="https://x/logo.png" group-title="央视",CCTV-1 综合
#EXTVLCOPT:http-user-agent=Mozilla/5.0
#EXTVLCOPT:http-referrer=https://x.com
https://x.com/stream.m3u8
```

`#EXTVLCOPT:http-*` 会被转成 mpv 认的请求头（`http-user-agent` → `user-agent`，`http-referrer` → `referrer`）。很多源不带 UA 直接返回 403，这个转换是必需的。

**重复导入同一个地址不会让条目翻倍** —— 条目 ID 由 `源ID + 媒体地址` 做 FNV-1a 哈希得到，是稳定的；刷新时只更新标题和封面，观看进度和收藏原样保留。

---

## 聚合搜索与换源

配了 **2 个以上 API 源**时，浏览页默认进入「聚合 · 全部源」模式：

- 一次搜索**并行**打所有源（每源独立 12s 超时，单个源挂了不拖累其它源的结果），哪个源先返回哪张卡先出现
- 同一部剧在不同源的结果归到**一张卡片**（左上角「N 源」角标），点开弹「选线路」挑一个源播放
- 失败/超时的源在顶部一行灰字里列出，不弹窗不打断

播放页顶栏「选集」旁边多了个「**换源**」按钮：

- 按当前剧名 + 集数到其它源反查**同一集**，选定后从**当前进度**继续播（mpv 的 start 属性是解复用级快速起播，直链约 1 秒内接上）
- 选集墙、上/下一集、自动连播全部跟着切到新源
- 播放失败页也有「换个源」按钮

集数匹配是纯本地计算（剧名/季/集标题解析 + 线路标签比对，带置信度分级）：**拿不准时弹选集让你手点，绝不自动猜**。繁简差异、中英译名、跨站别名对不上是正常的，此时在候选列表里手动挑即可。

红线不变：只搜**你自己配置的源**，不内置任何站点，全部计算在本地完成。

### 订阅导入（TVBox 格式）

一个个手填源太累。浏览页 → 右上角 ⚙ → 「**导入订阅**」：粘贴一个 TVBox 风格的订阅地址（或直接贴整段 JSON 配置），App 会把其中 `type=1` 的 JSON 接口站点批量加成 API 源（单次最多 40 个，自动跳过不支持的类型和重复地址）。`{"urls":[…]}` 形式的「配置索引」会自动展开（最多 5 个子配置）合并导入；`lives` 段的纯地址播放列表（m3u/txt）也会一并导成直播源。解析失败时会告诉你到底拉回了什么、为什么一个都导不进。

注意：TVBox 生态里大量配置是「蜘蛛盒」——`sites` 几乎全是 `type:3` 的 jar/Python 扩展，那些只能在 TVBox 自己的运行时里跑，本 App（以及任何非 TVBox 播放器）都用不了。**要找「采集盒」**：`sites` 里一大批 `type:1`、`api` 以 `/api.php/provide/vod/` 结尾的配置才是对路的。

苹果CMS 采集接口约定（`?ac=videolist&wd=`）开箱即用：`vod_play_url` 的「第01集$url#第02集$url」串和多线路「线路1|线路2」都能正确解析成选集列表。

订阅地址从哪来由你自己决定 —— App 不内置、不推荐任何订阅来源。

---

## 网页里找资源（油猴式）

「网页」tab（Android）不再是纯壳子：

- 每个页面右下角会注入一个「**🎬 找资源**」悬浮按钮（顶栏也有同款入口）
- 点它 → 读取一次页面标题、`<video>` 地址和资源记录里的 m3u8 / mp4 直链，弹出动作面板：
  - **全网搜索这部剧（聚合）**：自动切到浏览页、填入剧名、并行搜所有 API 源
  - **直接播放这条流**：嗅到的直链加进媒体库后用 mpv 播放（进度、收藏都能记）
  - 复制流地址
- 标题会先按常见分隔符截掉站点名后缀、再剥掉集数只留剧名，搜索命中率更高

边界：不去广告、不改写任何响应、不注入改变页面内容的脚本；读取只在你**主动点击**时发生一次，数据全部留在本地。已知局限：`blob:` 假地址（hls.js/MSE 站点）喂不了播放器会被过滤；跨域 iframe 里嵌的播放器读不到（此时仍可只带标题去聚合搜索）。

---

## 播放页

- 单击画面 → 显隐控制条（4 秒无操作自动隐藏）
- 双击左 / 右三分之一 → 快退 / 快进 10 秒
- 双击中间 → 播放 / 暂停
- 长按画面 → 2× 临时倍速（松开恢复原速）
- 右半屏上下拖动 → 音量
- 拖动进度条 → 跳转（直播流无时长，进度条自动换成「直播」标记）
- 顶栏：倍速 / 字幕轨 / 音轨 / 在线字幕 / 从文件挂字幕（.srt/.ass，支持 ±0.5 秒延迟微调）/ 选集
- 底栏：音量静音 / 收藏

Windows 上还支持键盘：`空格` 或 `K` 播放暂停，`←` `→` 快退快进，`↑` `↓` 音量，`Esc` 退出。

**续播**：播放中每 5 秒存一次进度，退出时再存一次。下次打开自动跳到上次位置 —— 但如果已经播到离结尾不足「续播判定」秒数（设置里可调，默认 20 秒），就当成看完了，从头播。

---

## 签名

`flutter build apk --release` 默认用 **debug 密钥**签 release 包。自己手机装完全没问题，但**不能上传到应用商店**。

要正式签名：

```bash
keytool -genkey -v -keystore allvideo.jks -keyalg RSA -keysize 2048 -validity 10000 -alias allvideo
```

然后建 `android/key.properties`（**这个文件已经被 gitignore，别提交**）：

```properties
storePassword=你的密码
keyPassword=你的密码
keyAlias=allvideo
storeFile=/绝对路径/allvideo.jks
```

Flutter 的 gradle 模板检测到这个文件就会自动改用正式签名。

---

## 数据存在哪

| 平台 | 位置 |
|---|---|
| Android | `/data/data/com.allvideo.allvideo/app_flutter/allvideo.db` |
| Windows | `%APPDATA%\com\allvideo\allvideo\allvideo.db` |

就一个文件。删掉它就是恢复出厂。

「源管理 → 导出备份」的全量备份 JSON 里含 assrt / LLM 的接口密钥(明文)——自己保管，别随手转发给别人。每周还会自动往 App 文档目录的 `backups/` 静默导一份(保留最近 3 份)。

---

## 下一步

- iOS / macOS：`PLATFORMS=ios,macos bash tool/setup.sh`，但 iOS 需要 Mac 和开发者证书
- 完整剧集维度进度表：进度/收藏真正挂「剧」上（现在换源靠显式迁移 + 最近列表按剧去重，是 v1 凑合版）
- 聚合搜索的模糊匹配（中英译名/跨站别名）：错并两部剧的代价高于少并一部，现在只做了简繁归一
- Windows 端内置浏览器 + iframe 级流嗅探：评估迁移 flutter_inappwebview（shouldInterceptRequest 双端可用）
- assrt 字幕的 GBK 编码转码（现在交给 mpv 自动探测，个别乱码）
- 播放页亮度手势（左半屏；需要额外插件）

已从这张清单上划掉的：播放失败自动换源 + 卡顿看门狗、起播失败先重解析本源、外挂字幕加载、字幕延迟微调、长按 2× 临时倍速、HLS 离线缓存、下载断点续传、全量备份/恢复、源健康度、应用内检查更新、本地视频首次导入。
