<div align="center">

# fmusic

**面向 macOS 的原生 AppKit 本地与 WebDAV 音乐播放器**

`macOS 14+` · `Swift 6` · `AppKit` · `Apple Silicon` · [GPL-3.0](./LICENSE)

[核心特性](#核心特性) • [支持格式](#支持格式) • [安装使用](#安装使用) • [从源码构建](#从源码构建) • [项目架构](#项目架构) • [开发文档](./AI_QUICKSTART.md)

</div>

fmusic 是一款面向 macOS 的本地与 WebDAV 音乐播放器，采用 **跨平台 SwiftPM 核心（`FmusicKit`）+ 原生 AppKit 界面** 的分层架构，兼顾低内存占用、原生微动效与高解析无损音频播放体验。

## 核心特性

### 资料库与多来源管理
- **本地文件夹 & WebDAV**：支持添加多个本地音乐目录与 WebDAV 账户并自由切换；WebDAV 支持增量扫描，仅处理新增与变更文件。
- **Finder 单文件直开**：在 Finder 中用 fmusic 打开音频文件会自动入库并立即播放，重复打开不会产生冗余记录。
- **页内实时搜索与歌单**：专辑、艺人、歌曲及详情页均支持顶部工具栏实时筛选；支持歌单创建、编辑以及 `.m3u` 导入导出。
- **封面与元数据**：保留手动选择，自动匹配依次检查内嵌、同名图片、目录图片、网易云、QQ 音乐、酷我和 MusicBrainz / Cover Art Archive。缺失或冲突时用曲库检查核对，合作曲保留完整署名。

### 播放与音效
- **无损与高解析播放**：支持无缝切歌、交叉淡入淡出（关闭 / 3 / 5 / 8 秒）、随机、循环、歌曲续播与睡眠定时器。
- **音效调校**：内置均衡器（EQ）与 ReplayGain 响度归一化。
- **队列与交互控制**：支持播放队列列表内与跨分组拖拽排序、全局媒体控制、进度条方向键快退/快进（±5s）及悬停时间预览。

### 歌词系统
- **本地与多源在线歌词**：读取与音频同名的 `.lrc` / `.yrc` / `.qrc` / `.krc` 文件，支持网易云、QQ、酷狗、LRCLIB 在线搜索，优先匹配逐字与双语歌词。
- **多形态展示**：内置播放器歌词侧栏、桌面浮窗歌词与菜单栏歌词，支持字号、透明度、对齐方式、位置锁定、点击穿透与手动偏移校准。

### 原生 macOS 体验
- **现代界面与液态玻璃**：Apple Music 风格侧边栏、悬浮胶囊播放条与大播放页；支持浅色/深色/跟随系统、三档液态玻璃质感、主题色与自定义应用图标。
- **系统级设置界面**：采用 macOS 分组卡片布局、全项实时搜索与中英文双语切换，所有微动效均遵循系统「减弱动态效果」设置。
- **性能与内存优化**：封面按视图尺寸分级降采样缓存，暂停或空闲时自动停止高频定时器，降低 CPU 与内存占用。

## 支持格式

| 类别     | 支持格式                                                     |
| :------- | :----------------------------------------------------------- |
| **音频** | `flac` `mp3` `m4a` `mp4` `aac` `wav` `aiff` `aif` `ogg` `oga` `opus` |
| **歌词** | `.lrc` `.yrc` `.qrc` `.krc`（与音频同名，逐字格式保留词级时间） |
| **歌单** | `.m3u`（导入 / 导出）                                        |

## 系统要求

- **运行环境**：macOS 14.0 及以上（液态玻璃特性适配 macOS 26+），Apple Silicon（arm64）及 Intel（x86_64）
- **开发环境**：Xcode 16+ / Swift 6

## 安装使用

### 下载安装包
1. 当前提供本地测试包。文件名带 `-test` 的安装包使用临时签名，尚未公证。首次打开时 macOS 可能提示无法验证开发者。请在 Finder 中对 `fmusic.app` 右键选择“打开”，再次确认“打开”，或前往“系统设置 → 隐私与安全性”允许打开。该提示来自 macOS Gatekeeper，不代表应用损坏。
2. 打开 `.dmg` 文件，将 `fmusic.app` 拖入「应用程序」文件夹。

### 安装包验证

GitHub Actions 生成的 ad-hoc 安装包仅供测试。下载后请核对随包提供的 SHA256 校验值。公开分发前，请使用 Developer ID 签名并完成 Apple 公证。若系统提示无法验证来源，请先确认安装包和签名。

### 账号与升级

远程账号的登录信息保存在系统钥匙串中。旧版升级时请允许 fmusic 访问钥匙串，写入并回读成功后才会替换原配置。数据库结构升级前的副本保存在数据目录下的 MigrationBackups 文件夹中。手动导出的 JSON 仅包含收藏、普通歌单和播放记录，不包含音频和登录信息。

## 从源码构建

### 1. 编译跨平台核心包（`FmusicKit`）

```bash
swift build --package-path Packages/FmusicKit --disable-automatic-resolution
```

### 2. 编译原生 macOS 应用（Debug）

```bash
xcodebuild -project fmusic.xcodeproj -scheme fmusic-macOS -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath /tmp/fm-mac-dd \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGNING_IDENTITY="" build
```

> **开发提示**：在 `fmusic-macOS/` 下新增或删除 Swift 文件后，请运行 `ruby BuildTools/sync-macos-sources.rb` 自动同步工程文件，不要手动编辑 `project.pbxproj`。更多启动参数、测试副本安装方式与开发约束请参阅 [AI_QUICKSTART.md](./AI_QUICKSTART.md)。

### 3. 启动与自测

以下命令从仓库根目录分别运行。首次构建需要下载锁定依赖。启动前退出已打开的 fmusic，不同版本默认共用本机资料库。

```bash
open /tmp/fm-mac-dd/Build/Products/Debug/fmusic.app
swift test --package-path Packages/FmusicKit --disable-automatic-resolution
# 完整回归需安装 ffmpeg、Python 3 和可用音频输出设备
python3 BuildTools/test-playback.py
```

完整回归会生成静音文件和临时回环 WebDAV 服务，覆盖连续切歌、拖动、慢网、离线和损坏文件。普通 Swift 测试会跳过需要这些样本的场景。

### 4. 自建测试包

```bash
dd=$(mktemp -d /private/tmp/fmusic-build.XXXXXXXX)
python3 BuildTools/release-source.py "$dd/source"
(cd "$dd/source" && shasum -a 256 -c SOURCE.sha256 && xcodebuild -project fmusic.xcodeproj \
  -scheme fmusic-macOS -configuration Release -destination 'platform=macOS' \
  -derivedDataPath "$dd/products" -disableAutomaticPackageResolution \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= ONLY_ACTIVE_ARCH=NO build)
app="$dd/products/Build/Products/Release/fmusic.app"
bash BuildTools/package-macos.sh "$app" "$dd/images" test
bash BuildTools/verify-dmg.sh "$dd"/images/*.dmg "$(plutil -extract CFBundleVersion raw "$app/Contents/Info.plist")"
```

源码快照包括 Git 已跟踪和未忽略的新文件，分享前逐项复核私人文件、授权和对应源码。验证脚本只读挂载并复制应用到临时目录，不会启动或替换已安装的应用。公开分发另外需要 [Developer ID 和公证](https://developer.apple.com/developer-id/)，详见[发布清单](MACOS_RELEASE_AUDIT.md)。

### 5. WebDAV、隐私和恢复

- 设置 → 音乐来源与资料库，选择本地目录或输入 WebDAV 音乐目录 URL。推荐 HTTPS，账号和密码分栏填写。目录需允许列举及读取，支持 Range 有助于拖动。同步不完整时保留来源并重试。
- 在线搜索或自动匹配会向对应歌词、元数据和图片服务发送歌名、艺人等查询信息或资源请求。纯本地使用前检查联网选项。第三方内容的使用与再分发授权需单独核对。
- 升级前先退出程序并复制整个 `~/Library/Application Support/fmusic/`，另外导出 JSON。恢复收藏、播放记录和歌单时先同步同一账号，再导入 JSON。数据库恢复需退出应用，保留故障副本，再使用同一时间点的一整套备份。避免直接用旧版打开新模型。音频、离线文件和凭据需另行保留。
- 新 iPhone / iPad 客户端在规划中，共享 FmusicKit，导航按窗口宽度调整。旧版模拟器构建通过不代表真机发布。

## 项目架构

```text
fmusic/
├── Packages/FmusicKit/    # 跨平台核心（SwiftPM，支持 iOS 17+ / macOS 14+）
│                          # Core Data、播放与队列、WebDAV/本地索引、歌词与元数据、L10n
├── fmusic-macOS/          # 主开发目标：原生 AppKit macOS 客户端
├── fmusic-iOS/            # iOS Target 配置（可直接复用 FmusicKit 构建 SwiftUI 端）
├── fmusic/                # 旧版 Mac Catalyst 源码（参考保留）
├── Vendor/AudioStreaming/ # 本地魔改版 AudioStreaming（含 FLAC seek 等补丁）
└── BuildTools/            # 工程源码同步与格式化脚本
```

## 依赖与致谢

- [AudioStreaming](https://github.com/dimitris-c/AudioStreaming) — 流式音频播放引擎（本地补丁记录见 [Vendor/AudioStreaming/PATCHES.md](./Vendor/AudioStreaming/PATCHES.md)）
- [Ifrit](https://github.com/ukushu/Ifrit) — 模糊搜索
- [ID3TagEditor](https://github.com/chicio/ID3TagEditor) — 音频标签解析

[第三方许可全文](THIRD_PARTY_NOTICES.txt)同时列出 Ogg 与 Vorbis 组件。

## 开源协议

本项目基于 [GNU General Public License v3.0](./LICENSE) 开源。