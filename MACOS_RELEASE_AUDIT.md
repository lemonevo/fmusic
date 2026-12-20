# fmusic macOS 发布前代码审计与整改计划

审计基线为 2026-12-17 的 1.0.1 Build 22。先发布原生 macOS 客户端，后续开发原生 iOS 和 iPadOS 客户端。

[整改进度](#进度与交接) · [审计结论](#审计范围与结论) · [复用设计](#代码复用设计与移动端路线) · [自测索引](#最小回归清单索引) · [批次验收](#分批实施与验收) · [执行记录](#执行记录)

## 进度与交接

恢复上下文时先读本节、对应批次和末尾的执行记录。以用户最新指示为准。初始状态为只读审计与文档整理，实际进度以复选框及执行记录为准。这里的批次独立于此前功能开发的批次和 Build 编号。

- [ ] 第 1 批 · 播放器稳定性与异常跳曲（P0，修改风险中高）
  - [ ] 1.1 错误分类与队列恢复（P0-01）
    - [ ] 1.1.1 隔离队列按正常曲 A、截断 FLAC、不支持编码、正常曲 B 排列。坏曲各报告一次，最终播放 B
    - [ ] 1.1.2 移除待播文件，确认标记失效、可查看原因且继续下一首
    - [x] 1.1.3 单曲循环遇到损坏文件也能退出失败循环。全坏队列遍历有界，终止后可手动播放正常曲
    - [x] 1.1.4 模拟 HTTP 404 跳过失效项，401/403 提示检查账号，避免连续请求整库
    - [ ] 1.1.5 超时由网络层有限重试，记录次数，播放器不得重启整轮重试。断网优先可用缓存
  - [ ] 1.2 会话隔离与队列（P1-01）
    - [ ] 1.2.1 为播放、预载、封面和歌词关联同一播放会话，旧回调不能覆盖当前曲
    - [ ] 1.2.2 连续切歌 20 次，最后标题、声音、封面、歌词一致
    - [x] 1.2.3 预载 B 后删掉 B 或插入 C，播放顺序与新队列一致
    - [x] 1.2.4 切歌瞬间暂停，等网络返回后仍保持暂停
    - [ ] 1.2.5 分别验证顺序末尾停止、单曲重复、列表首尾衔接和随机模式，完成事件只处理一次
  - [ ] 1.3 进度与断点（P1-02）
    - [ ] 1.3.1 播放、暂停、缓冲中连续拖动，只有最后位置生效，暂停状态不改变
    - [ ] 1.3.2 拖到 0 秒、最后 1 秒和超界位置，进度有效且不重复切歌
    - [ ] 1.3.3 续播开启时退出重启恢复原位置，关闭时按设置从头播放
    - [ ] 1.3.4 主动重播、自然结束清零。核对剩余不足 5 秒的建议阈值后再实施
    - [x] 1.3.5 异常恢复与文件时长改变分别测试，恢复位置不超界
    - [ ] 1.3.6 遍历支持的倍速并组合循环和 Seek，按媒体时间保存进度，歌词不漂移
  - [ ] 1.4 格式与设备回归
    - [x] 1.4.1 分别播放 MP3、FLAC、AAC、WAV 的本地及 WebDAV 样本并跳转
    - [ ] 1.4.2 播放中断开蓝牙耳机、切换输出设备，核对声音、按钮和系统媒体状态
    - [ ] 1.4.3 记录首个错误、重试次数、最终曲目和实际恢复时间，补充失败路径自动测试

- [x] 第 2 批 · 数据库与缓存安全（P0，修改风险高）
  - [x] 2.1 数据库与文件提交顺序（P0-02）
    - [x] 2.1.1 隔离数据库中注入保存失败，核对歌曲、缓存路径、文件内容和容量均与事务前一致
    - [x] 2.1.2 清理前取消扫描，验证回滚不丢原有链接和缓存
    - [x] 2.1.3 提交成功后才处理待删除项。模拟清理失败及重启，重复执行安全且不重复扣减容量
    - [x] 2.1.4 重新下载同路径文件后执行旧清理任务，不误删新文件
  - [x] 2.2 路径与账号边界（P0-03）
    - [x] 2.2.1 统一读取、写入、移动、清理入口，对非法相对路径、越界目录和错误账号拒绝操作
    - [x] 2.2.2 用隔离原件和链接测试，只清理缓存链接，原件校验值不变
    - [x] 2.2.3 账号 A 与 B 使用相同文件名，退出或清理 A 后 B 仍能播放
    - [x] 2.2.4 清理普通缓存后手选封面、永久离线文件及原始音乐均保留
  - [x] 2.3 缓存与网络回归
    - [x] 2.3.1 同文件并发替换 64 次，等待任务结束，统计与目录实际字节一致
    - [x] 2.3.2 完整缓存再次播放，记录请求和传输字节，确认不重复拉取整首
    - [x] 2.3.3 下载中断留下的部分文件不能冒充完整缓存，重试成功后断网可播放
    - [x] 2.3.4 模拟磁盘空间不足、下载取消与离线副本移除，检查状态、临时文件和容量

- [ ] 第 3 批 · 文件移动、重命名与曲库热更新（P0/P1，修改风险高）
  - [x] 第三批代码交付及自动化回归 · Build 26（实际设备和界面验收见未勾选项）
  - [ ] 3.1 扫描完整性（P1-03/04）
    - [ ] 3.1.1 首次同步先展示已入库歌曲，后台继续，退出后重开可恢复
    - [ ] 3.1.2 区别正常空目录、无权限、磁盘离线、取消和子目录遍历失败，只有确认完整的扫描范围才允许清理
    - [x] 3.1.3 在副本中清空目录，验证旧记录进入可解释的失效状态
    - [x] 3.1.4 混入一首坏歌与已删除文件，正常范围能更新，失败范围保留
    - [x] 3.1.5 WebDAV 列目录中断后重试，原有歌曲不丢、已处理歌曲不重复
  - [ ] 3.2 稳定文件身份（P1-05）
    - [x] 3.2.1 按稳定 ID、文件资源标识、路径、大小时长与分段指纹核对迁移证据，弱匹配不自动合并
    - [ ] 3.2.2 同一文件改名和跨目录移动，分别核对收藏、历史、歌单、歌词偏移和封面锁定
    - [x] 3.2.3 同路径替换为另一首歌，不继承错误的元数据和进度
    - [x] 3.2.4 同曲不同音质、现场、伴奏保留可选版本，重复导入同源文件不增加行数
  - [ ] 3.3 热更新与路径（P1-06）
    - [x] 3.3.1 在 macOS 适配层合并 1–3 秒内的文件事件，批量复制时不反复全量扫描
    - [ ] 3.3.2 新增歌曲、修改标签、替换图片、添加同名 LRC，分别验证可见项刷新
    - [x] 3.3.3 逐项验证中文、空格、#、%、&、Emoji、Unicode 组合字符在本地与 WebDAV 上的扫描、播放和重扫
    - [ ] 3.3.4 拔出再接回测试磁盘，重新授权后可恢复，停止监听旧账号目录

- [ ] 第 4 批 · 元数据、歌词编码与封面匹配（P1，修改风险中）
  - [x] 第四批代码交付及自动化回归 · Build 27（未勾选的验收项见文末）
  - [ ] 4.1 歌词读取与同步（P1-07）
    - [x] 4.1.1 相同歌词分别保存为 UTF-8 有无 BOM、UTF-16 LE/BE、GBK、GB18030 与 Big5，逐个比对本地和 WebDAV 文本
    - [x] 4.1.2 CRLF、空行、多时间标签、同时间行、负偏移和非法标签不会导致错行或崩溃
    - [ ] 4.1.3 拖动、倍速和重播后桌面与侧边栏指向相同行，切歌不残留旧歌词
    - [ ] 4.1.4 长音、换行及回拖检查笔画高亮，字外无白块，暂停后动画停止
    - [x] 4.1.5 无歌词、纯文本与手动绑定分别验证，自动匹配不替换手动选择
  - [ ] 4.2 标签与多艺人（P1-08）
    - [x] 4.2.1 使用多 ARTIST FLAC 与 ID3v2.4 NUL 多值样本，确认独立字段优先，完整署名可回读
    - [x] 4.2.2 徐良, 汪苏泷、徐良、阿悄以及带 feat.、ft.、分号、斜杠、& 的合作样本按预期拆分
    - [x] 4.2.3 AC/DC、Simon & Garfunkel、Tyler, The Creator、Earth, Wind & Fire 各保持一个实体
    - [x] 4.2.4 重复姓名、空白和大小写变体不重复计数。构造徐良 4 首、汪苏泷 5 首独唱加 1 首合作的固定样本，两边可见同一合作曲
    - [ ] 4.2.5 检查艺人页歌曲和专辑去重计数，播放栏、搜索、编辑、导出保留完整署名
  - [ ] 4.3 专辑与封面来源（P1-09）
    - [x] 4.3.1 同时提供内嵌、同名、文件夹图，逐级移除确认回退，损坏图片不阻断后续来源
    - [ ] 4.3.2 用固定响应依次模拟网易云、QQ、酷我、MusicBrainz + CAA 的成功、空结果、超时与限流
    - [x] 4.3.3 已有封面但专辑未知时独立补专辑，不从图片相同直接推断发行版
    - [x] 4.3.4 验证《万有引力》主艺人与合作曲归入同一发行版，不同艺人的同名专辑不误合并
    - [x] 4.3.5 用《素颜》《他的猫》《City Of Stars》等样本复核标题、艺人、时长、版本及候选来源，不强制命中
    - [ ] 4.3.6 多首未知专辑不共用错误图片；手动锁定后重扫不覆盖，解除锁定后可重试
    - [ ] 4.3.7 自动补全无需手动打开曲库检查，失败可区分无候选、低可信、下载失败和写入失败

- [ ] 第 5 批 · 内存、网络调度与大曲库性能（P1，修改风险中高）
  - [x] 第五批代码交付及自动化回归 · Build 28（整机和长时间验收另列）
  - [ ] 5.1 网络与图片（P1-10/12）
    - [ ] 5.1.1 在相同网络条件下对比单独播放和同步期间播放，记录首响、缓冲次数及等待时长
    - [x] 5.1.2 当前曲缓冲或 Seek 时后台补全降速，恢复后低优先级任务不会永久饥饿
    - [x] 5.1.3 相同来源与尺寸只解码一次，取消一个消费者不影响其他视图
    - [ ] 5.1.4 快速滚动专辑网格，复用单元格不串图，替换图片后旧缓存失效
    - [x] 5.1.5 检查两套缓存实际所属目标与淘汰情况，记录解码像素和内存峰值
  - [ ] 5.2 万首曲库（P1-11/14）
    - [ ] 5.2.1 生成隔离的 1 千、1 万首样本，记录系统、设备、曲库、冷暖启动和重复次数
    - [ ] 5.2.2 测进入列表至首屏可交互，万首目标 500 ms，分开记录查询、渲染和图片时间
    - [ ] 5.2.3 连续输入、清空和切换歌曲搜索，常用查询目标 150 ms，旧结果不覆盖新结果
    - [ ] 5.2.4 比较筛选、排序、版本分组和批量更新前后主线程耗时，再决定是否分页
  - [ ] 5.3 资源生命周期（P1-13/14）
    - [ ] 5.3.1 用 Allocations 与 Leaks 对比切歌 100 次前后存活解码器、播放器、任务及监听者
    - [ ] 5.3.2 侧栏、桌面歌词和下载页开关 100 次，无持续新增定时器或视图
    - [ ] 5.3.3 切换账号、最小化、暂停，用 Time Profiler 核对高频刷新停止及 CPU 回落
    - [ ] 5.3.4 连续播放 8 小时，分时记录常驻内存、峰值、缓冲、崩溃与文件活动，排除持续增长
    - [ ] 5.3.5 在浅色、深色、全屏和小窗下核对歌词、列表与封面布局

- [ ] 第 6 批 · 重复逻辑清理与大文件拆分（P2，修改风险中）
  - [x] 第六批代码交付及自动化回归 · Build 29（实机交互与完整资源审计另列）
  - [x] 6.1 可复用工具与服务
    - [x] 6.1.1 用共享时长格式化替换两个 durationText，对照空值、零、秒、小时和毫秒舍入
    - [x] 6.1.2 复用第 2 批路径解析器和第 4 批歌词解码器，核对原有调用点已切换
    - [x] 6.1.3 MP3、FLAC、AVMetadata 输出相同模型，保留格式特有解析和原始署名
    - [x] 6.1.4 各平台 Provider 用固定响应比对候选、排序与失败原因，不通过重构改变匹配优先级
  - [ ] 6.2 拆分高耦合界面
    - [ ] 6.2.1 播放器按控制、进度、信息、音量和菜单拆分，核对快捷键与更多按钮选中状态
    - [x] 6.2.2 菜单复用时区分右键选中歌曲与正在播放歌曲，保留歌单移除及版本切换
    - [x] 6.2.3 侧栏与桌面继续复用逐字动画，侧栏独立保留滚动、翻译和点击跳转
    - [ ] 6.2.4 按职责拆分设置和登录，核对首次同步、账号切换、设置搜索和深浅色
  - [ ] 6.3 清理证据与回归
    - [ ] 6.3.1 列出候选文件、依赖、字符串与图片的所有目标引用，包含动态引用和资源配置
    - [x] 6.3.2 对照下方保留表，未证明无用的代码先隔离；记录每项移除理由及替代入口
    - [x] 6.3.3 Release 日志抽查无凭据与个人路径，保留必要诊断
    - [x] 6.3.4 每次拆分后运行对应测试，再完成核心包与原生客户端构建

- [ ] 第 7 批 · 共享核心与移动端适配（P1/P2，修改风险中）
  - [x] 第七批代码交付及自动化回归 · Build 30（系统交互与真机验收另列）
  - [x] 7.1 共享包边界
    - [x] 7.1.1 按下方复用矩阵逐项核对真实文件、调用方向和平台条件编译，标记实际可共用与仍需迁移的类型
    - [x] 7.1.2 确认共享模型和业务服务不依赖窗口、AppKit 控件或移动端视图生命周期
    - [x] 7.1.3 核查 Core Data v51、历史模型与资源在共享包内都可加载，保留旧库迁移链
    - [x] 7.1.4 使用支持的 Xcode SDK 分别编译 macOS 与 iOS 模拟器共享包，记录 scheme、destination 及失败原因
  - [ ] 7.2 系统适配与旧代码保护（P0-04）
    - [ ] 7.2.1 隔离 MediaRemote，关闭私有实现后测试控制中心标题、封面、稳定进度、播放暂停与切歌
    - [ ] 7.2.2 在支持的系统上对比公开路径和兼容路径，记录不可替代行为，避免双通道重复推送
    - [x] 7.2.3 检查旧 UIKit、SwiftUI、Catalyst、Intents 的引用及独立编译问题，区分旧 App 和共享包构建结果
    - [x] 7.2.4 确认移动端目标不会链接 macOS 私有框架，文件访问、音频会话和媒体控制都有明确适配边界
  - [x] 7.3 移动端交接设计
    - [x] 7.3.1 记录 iPhone 紧凑导航、iPad 分栏和窄窗切换共用的状态及页面接口
    - [x] 7.3.2 为移动端列出离线、权限、后台音频和中断恢复的测试样本与平台依赖
    - [x] 7.3.3 确认后续原生客户端待办独立跟踪，本批不要求交付移动端 App

- [ ] 第 8 批 · macOS 发布检查、压力测试与工程化（P0/P2，修改风险中）
  - [x] 第八批工程化与自动化验证 · Build 31。仅本地测试，公开发布暂缓，见文末。
  - [ ] 8.1 源码归档与文档（P0-05）
    - [x] 8.1.1 核对未跟踪源码、测试、模型、资源、工程引用和脚本；排除私人曲库、凭据和构建输出
    - [x] 8.1.2 核查忽略规则未遮蔽合法测试样本；确认锁文件与本地依赖能在隔离副本解析
    - [x] 8.1.3 README 补充根目录构建、启动、测试、打包、恢复、WebDAV、隐私及移动端规划
    - [ ] 8.1.4 检查开源许可证、网络数据来源说明、权限用途和发布渠道对系统接口的要求
  - [ ] 8.2 启动、升级与备份
    - [ ] 8.2.1 空白账户全新启动，检查首次配置和无曲库状态
    - [ ] 8.2.2 旧版本副本升级到当前模型，比较歌曲、艺人、专辑、收藏、历史、歌单与离线关联
    - [x] 8.2.3 注入迁移失败，确认原库仍可恢复，备份存在；不直接用旧版打开新库
    - [x] 8.2.4 导出 JSON 检查不含密码或令牌，再在隔离账号还原并比较数据
    - [ ] 8.2.5 损坏、旧格式、重复导入与取消导入分别测试，正常配置不被意外覆盖
    - [ ] 8.2.6 验证凭据迁移、重启登录、切换与退出账号，日志中不得出现认证信息
  - [ ] 8.3 候选版与交付
    - [x] 8.3.1 隔离副本执行全量测试及干净 Release 构建，记录版本、架构、警告和失败项
    - [ ] 8.3.2 对候选包重跑第 1–7 批适用的验收项，附本轮结果，不能复用旧勾选作为新证据
    - [x] 8.3.3 核对 arm64、x86_64 架构，分别标记是否真实运行，验证签名和测试 DMG
    - [ ] 8.3.4 从磁盘映像安装到隔离环境，核对版本、图标、首次启动、控制中心与更新路径
    - [x] 8.3.5 列出未通过项、证书、公证及发布阻塞项，未获授权不上传或对外发布

**维护规则**

1. 等用户指定批次后再动手。每次开始前核对当前代码、版本和工作区，保留已有修改。行号以审计时为准。
2. 每批完成实现和验收后，把对应的 `[ ]` 改为 `[x]`，在末尾追加日期、版本、改动、验证结果与遗留风险。部分完成或关键验证受阻时保留空框，记录下一步。
3. 上方按批次、子任务、验收项逐级勾选。下方移动端待办独立计算。重测记录按版本追加，不能沿用旧版测试结果。
4. 不直接操作真实曲库做破坏性测试。保留原始音乐、收藏、历史、手动锁定信息和永久离线副本。不得擅自提交、推送、公证或发布。
5. 保留未来移动端有用的代码和历史数据库模型。删除前核对所有目标、资源配置与动态引用，遵守项目 AGENTS.md 的文件删除规则。

## 审计范围与结论

原生 macOS 客户端和共享核心共统计 265 个 Swift 文件，41 个超过 500 行，约占 15.5%。共享核心有 119 个测试方法。此前 Build 22 记录为 119 项测试通过，本次静态审计未重新运行测试、启动应用或采集 Instruments 数据。

技术基线为 Swift 6、AppKit、Core Data v51、macOS 14+、共享包 iOS 17+。本地测试版为 arm64 与 x86_64 通用构建，使用本地签名，未公证。优先保证播放连续性、数据安全、曲库更新和大库性能，暂缓扩充主题、图标和非核心动画。

下文路径用以下目录缩写。每条按证据、影响和建议处理方式记录。P0 为发布前优先处理或排除的严重风险，P1 为稳定性、性能和体验问题，P2 为整理与维护。静态风险不代表已经发生故障。

- **K** = [Packages/FmusicKit/Sources/fmusicKit](Packages/FmusicKit/Sources/fmusicKit/)
- **M** = [fmusic-macOS](fmusic-macOS/)
- **I** = [fmusic](fmusic/)
- **V** = [Vendor/AudioStreaming](Vendor/AudioStreaming/)

## P0 · 严重问题与发布风险

| 编号 | 文件与行号 | 发现与影响 | 建议 |
|---|---|---|---|
| 01 | [K/Player/BackendAudioPlayer.swift:335–360](Packages/FmusicKit/Sources/fmusicKit/Player/BackendAudioPlayer.swift#L335)、AudioPlayer.swift:421–426、PlayerUtil.swift:56 | 出错后暂停、重建并通知。网络错误直接返回，部分错误重新插入当前曲目。未发现统一的失败跳曲策略，坏文件可能中断队列 | 区分不可播放、临时网络错误、权限失败。限制重试和连续跳曲，防止单曲循环反复失败 |
| 02 | [K/Api/FileSourceLibraryWriter.swift:324–346](Packages/FmusicKit/Sources/fmusicKit/Api/FileSourceLibraryWriter.swift#L324)、[K/Api/Local/LocalLibraryIndexer.swift:360–388](Packages/FmusicKit/Sources/fmusicKit/Api/Local/LocalLibraryIndexer.swift#L360)、[K/Storage/PersistentStorage.swift:100–125](Packages/FmusicKit/Sources/fmusicKit/Storage/PersistentStorage.swift#L100) | 清理缓存文件早于数据库提交，保存失败或取消时回滚无法恢复文件。可能产生有记录无缓存的歌曲，未发现正常流程删除原始音乐的证据 | 提交成功后再清理，失败可重试，同步更新容量统计 |
| 03 | [K/Storage/CacheFileManager.swift:265–270](Packages/FmusicKit/Sources/fmusicKit/Storage/CacheFileManager.swift#L265)、778–786，[K/Api/FileSourceLibraryWriter.swift:341–344](Packages/FmusicKit/Sources/fmusicKit/Api/FileSourceLibraryWriter.swift#L341) | 底层路径直接拼接，部分入口缺少账号目录边界校验。异常记录可能指向错误文件，实际可达性待验证 | 统一 CachePathResolver，校验相对路径、账号根目录、符号链接与离线保护。删除链接不得跟随至原文件 |
| 04 | [K/Platform/NowPlaying+AppKit.swift:28–35](Packages/FmusicKit/Sources/fmusicKit/Platform/NowPlaying+AppKit.swift#L28)、67–77、113–119 | 公开 MediaPlayer 与私有 MediaRemote 并用，存在系统升级、重复推送和商店审核风险 | 分离公开接口与 macOS 私有适配器，提供禁用构建并验证系统封面、进度和控制。替代方案通过前保留现有兼容实现 |
| 05 | Git 文件级状态，无单独行号。[K/Api/ArtistCredits.swift](Packages/FmusicKit/Sources/fmusicKit/Api/ArtistCredits.swift#L1)、LibraryHealth.swift、ListeningLibrary.swift、LyricTimeline.swift、WebDAV/OfflineDownloads.swift、BuildTools/package-macos.sh 等 | 审计时多项核心文件未跟踪，换机或从仓库构建可能缺少代码、模型、测试与脚本 | 逐项核对源码、资源、迁移、测试与脚本，排除凭据和个人数据。在隔离环境验证干净构建，经授权后归档版本 |

## P1 · 播放、曲库与性能

| 编号 | 文件与行号 | 发现与影响 | 建议 |
|---|---|---|---|
| 01 | [K/Player/BackendAudioPlayer.swift:400–413](Packages/FmusicKit/Sources/fmusicKit/Player/BackendAudioPlayer.swift#L400)、466–490，AudioPlayer.swift:154–165 | 已有限界、延迟 Seek、取消和预加载。切歌与拖动并发时旧结果覆盖新状态的风险待测 | 给播放、预加载、歌词和封面回调统一会话标识，检查完成事件幂等性 |
| 02 | [K/Player/AudioPlayer.swift:124–141](Packages/FmusicKit/Sources/fmusicKit/Player/AudioPlayer.swift#L124)、320–331，BackendAudioPlayer.swift:335–360 | 已支持歌曲断点开关，异常恢复和主动重播需要区分 | 退出保存位置，异常恢复原位，主动重播和正常结束清零。建议剩余不足 5 秒从头播放，换文件先核验时长，倍速按媒体时间保存 |
| 03 | [K/Api/Local/LocalLibraryIndexer.swift:357–379](Packages/FmusicKit/Sources/fmusicKit/Api/Local/LocalLibraryIndexer.swift#L357) | allRead 要求路径非空。真实清空文件夹后旧记录可能残留 | 区分成功空目录、磁盘断开、权限失败、取消。先标记异常，避免误清空 |
| 04 | 同文件:343–388 | 一首解析失败可能跳过整个失效清理，长期残留已删除记录 | 记录读取成功、解析失败、确认缺失和不可访问的范围，只清理确认完整的范围 |
| 05 | [K/Api/FileSourceLibraryWriter.swift:75–100](Packages/FmusicKit/Sources/fmusicKit/Api/FileSourceLibraryWriter.swift#L75)、166、198–210 | 身份匹配依赖 ID 和路径，移动或改名可能丢失收藏、历史、歌单与手动修正 | 依次核验稳定 ID、资源标识、路径、大小时长与分段指纹。低置信度不自动迁移，保护不同音质及版本 |
| 06 | [K/Api/Local/LocalLibraryIndexer.swift:399–427](Packages/FmusicKit/Sources/fmusicKit/Api/Local/LocalLibraryIndexer.swift#L399) | 已后台枚举并分批读取，静态搜索未找到明确的实时目录事件监听 | macOS 层监听音乐、标签、封面、歌词变化，合并 1–3 秒内事件，移动端独立适配 |
| 07 | [K/Api/WebDAV/WebDAVAttachments.swift:93](Packages/FmusicKit/Sources/fmusicKit/Api/WebDAV/WebDAVAttachments.swift#L93)、WebDAVLibraryIndexer.swift:619 | 两个入口仅明确读取 UTF-8，历史 LRC 可能失效 | 共用 LyricsTextDecoder，先识别 BOM，再尝试 UTF-8、UTF-16 LE/BE、GB18030/GBK、Big5，统一换行和偏移 |
| 08 | [K/Api/ArtistCredits.swift:4–51](Packages/FmusicKit/Sources/fmusicKit/Api/ArtistCredits.swift#L4)、Local/MP3TagReader.swift:34–51、Local/FlacTagReader.swift:103–151 | 已有独立艺人、多对多、完整署名及白名单。带分隔符的合法组合名仍需测试 | 优先保留多值标签边界，单字符串再拆分、去重，保护 AC/DC、Simon & Garfunkel、Tyler, The Creator 等 |
| 09 | [K/Api/OnlineLyricsService.swift:1–2496](Packages/FmusicKit/Sources/fmusicKit/Api/OnlineLyricsService.swift#L1)、MetadataBackfillService.swift:1–1046 | 搜索、解析、评分和调度过度集中，匹配错误难定位 | 分离平台、请求和评分，记录失败原因，封面与专辑分别评估，手动锁定优先 |
| 10 | [K/Api/Local/LocalLibraryIndexer.swift:392–394](Packages/FmusicKit/Sources/fmusicKit/Api/Local/LocalLibraryIndexer.swift#L392)、MetadataBackfillService.swift:1–1046、[K/Player/BackendAudioPlayer.swift:407](Packages/FmusicKit/Sources/fmusicKit/Player/BackendAudioPlayer.swift#L407) | 已有带宽保护，后台补全争抢播放带宽仍需验证 | 播放与 Seek 优先，其次预加载、当前歌词封面、可见图片、下载、全库补全和维护。缓冲时降低后台并发 |
| 11 | [M/Library/SongsViewController.swift:202–220](fmusic-macOS/Library/SongsViewController.swift#L202)、384，[K/Api/Local/LocalLibraryIndexer.swift:321–360](Packages/FmusicKit/Sources/fmusicKit/Api/Local/LocalLibraryIndexer.swift#L321) | 已有 NSTableView、异步 ID 查询和取消。全量 ID、版本分组、集合与整表刷新仍有成本 | 优先增量刷新和分批获取，实测后再决定分页，避免重写已有列表复用机制 |
| 12 | [K/Assets/ArtworkImageLoader.swift:68–69](Packages/FmusicKit/Sources/fmusicKit/Assets/ArtworkImageLoader.swift#L68)、[K/Screens/LibraryEntityImage.swift:58–59](Packages/FmusicKit/Sources/fmusicKit/Screens/LibraryEntityImage.swift#L58) | 两处缓存分别限制 300 张/32 MB 和 300 张/64 MB，是否同进程同时使用待核查 | 追踪平台调用，合并相同请求，按展示尺寸解码。保留移动端组件，不能把两项上限当作实测内存 |
| 13 | [K/Player/BackendAudioPlayer.swift:218–245](Packages/FmusicKit/Sources/fmusicKit/Player/BackendAudioPlayer.swift#L218)，[M/Player/PlaybackClock.swift:58](fmusic-macOS/Player/PlaybackClock.swift#L58)、Library/Lyrics/LyricsSidebarViewController.swift:276–290、Library/Downloads/DownloadsViewController.swift:189 | 多个独立定时器，已有弱引用与释放处理，尚未证实泄漏 | 验证隐藏、最小化、暂停、切换账号时停用无效刷新，检查解码器、监听者和异步任务释放 |
| 14 | 同上及 [M/Library/SongsViewController.swift:202–220](fmusic-macOS/Library/SongsViewController.swift#L202) | 暂无长期播放及真实大库渲染数据 | 用 Instruments 的 Allocations、Leaks、Time Profiler 和文件活动分析建立基线 |

### 应保留的匹配与性能策略

- 封面自动匹配顺序为内嵌图 → 同名图片 → cover/folder/front → 网易云 → QQ 音乐 → 酷我 → MusicBrainz + CAA。保留手动选择，未知专辑不能跨歌曲共享错误图片。
- 保留 Core Data v51 的 SongMO.performers、ArtistMO.creditedSongs 和 artistDisplay。合作曲在各艺人主页可见，播放与列表展示完整署名。避免直接降级旧模型。
- 建议解码尺寸为歌曲列表 64–128 px、播放栏 96–160 px、专辑网格 320–640 px、正在播放 512–1024 px、控制中心 512 px。
- 建议逐字动画最高 60Hz，进度条 10–30Hz，时间文字 1–2Hz，下载列表 2Hz。暂停或不可见时停止持续动画。
- 曲库规模由 1,000 首到 10,000 首先优化查询与增量刷新，10,000–50,000 首实测分批获取，超过 50,000 首再评估分页和索引。

## P2 · 结构、瘦身与代码卫生

### 重复逻辑

| 文件与行号 | 影响与建议 |
|---|---|
| [M/Library/LyricsSearch/LyricsSearchPreviewPane.swift:271–275](fmusic-macOS/Library/LyricsSearch/LyricsSearchPreviewPane.swift#L271)、LyricsSearchViewController.swift:881–885 | durationText 实现重复，抽取 MediaDurationFormatter，统一毫秒、秒、小时及无效值 |
| [K/Api/WebDAV/WebDAVAttachments.swift:93](Packages/FmusicKit/Sources/fmusicKit/Api/WebDAV/WebDAVAttachments.swift#L93)、WebDAVLibraryIndexer.swift:619 | 文本读取分散，统一编码检测与规范化 |
| [K/Storage/CacheFileManager.swift:778–786](Packages/FmusicKit/Sources/fmusicKit/Storage/CacheFileManager.swift#L778)、[K/Api/FileSourceLibraryWriter.swift:198–210](Packages/FmusicKit/Sources/fmusicKit/Api/FileSourceLibraryWriter.swift#L198)、341–344 | 统一路径解析与文件操作边界，避免各调用方直接清理 |
| [K/Api/Local/MP3TagReader.swift:34–51](Packages/FmusicKit/Sources/fmusicKit/Api/Local/MP3TagReader.swift#L34)、FlacTagReader.swift:103–151、LocalLibraryIndexer.swift:89–182 | 保留各格式解析器，统一输出标题、独立艺人、展示署名、专辑、专辑艺人、年份、轨号、碟号、时长、封面和歌词 |

### 大文件与拆分建议

下表行数为审计时整个文件的范围，均从第 1 行开始。先拆职责交叉的文件，避免按行数机械拆分。

| 文件 | 行数 | 建议边界 |
|---|---:|---|
| [K/Api/OnlineLyricsService.swift](Packages/FmusicKit/Sources/fmusicKit/Api/OnlineLyricsService.swift#L1) | 2496 | 网易云、QQ、酷我、MusicBrainz Provider，候选评分、请求缓存与封面服务 |
| [M/Library/NowPlaying/NowPlayingViewController.swift](fmusic-macOS/Library/NowPlaying/NowPlayingViewController.swift#L1) | 2172 | 播放展示、交互和菜单 |
| [M/Library/Lyrics/LyricsSidebarViewController.swift](fmusic-macOS/Library/Lyrics/LyricsSidebarViewController.swift#L1) | 1680 | 布局、滚动和交互，共用现有逐字渲染 |
| [M/Player/PlayerBarViewController.swift](fmusic-macOS/Player/PlayerBarViewController.swift#L1) | 1463 | 控制区、进度、曲目信息、音量与菜单 |
| [K/Storage/ResultController/FetchedResultsControllers.swift](Packages/FmusicKit/Sources/fmusicKit/Storage/ResultController/FetchedResultsControllers.swift#L1) | 1183 | 按实体和查询类型拆分 |
| [K/Player/BackendAudioPlayer.swift](Packages/FmusicKit/Sources/fmusicKit/Player/BackendAudioPlayer.swift#L1) | 1054 | 会话、状态、预加载、恢复、进度，保留对外接口 |
| [K/Api/MetadataBackfillService.swift](Packages/FmusicKit/Sources/fmusicKit/Api/MetadataBackfillService.swift#L1) | 1046 | 调度、匹配和写入 |
| [K/Api/QQMusicQrcDecrypter.swift](Packages/FmusicKit/Sources/fmusicKit/Api/QQMusicQrcDecrypter.swift#L1) | 973 | 保留算法完整性，隔离调用 |
| [K/Common/L10n.swift](Packages/FmusicKit/Sources/fmusicKit/Common/L10n.swift#L1) | 934 | 逐步迁移本地化资源，核查跨平台引用 |
| [M/Sidebar/SidebarViewController.swift](fmusic-macOS/Sidebar/SidebarViewController.swift#L1) | 921 | 菜单、拖动与导航 |
| [M/Library/LyricsSearch/LyricsSearchViewController.swift](fmusic-macOS/Library/LyricsSearch/LyricsSearchViewController.swift#L1) | 920 | 搜索与结果展示 |
| [K/Storage/CacheFileManager.swift](Packages/FmusicKit/Sources/fmusicKit/Storage/CacheFileManager.swift#L1) | 875 | 路径、容量统计、淘汰、音频和离线存储 |
| [M/Settings/SettingsComponents.swift](fmusic-macOS/Settings/SettingsComponents.swift#L1) | 853 | 按组件类型拆分 |
| [M/Login/LoginViewController.swift](fmusic-macOS/Login/LoginViewController.swift#L1) | 828 | 登录、验证、首次同步 |
| [K/Storage/Settings.swift](Packages/FmusicKit/Sources/fmusicKit/Storage/Settings.swift#L1) | 812 | 按业务域分组 |

### 保留与删除边界

- 共享包 [Package.swift:14–44](Packages/FmusicKit/Package.swift#L14) 的三个直接依赖均有用途。保留带 FLAC seek 补丁的 AudioStreaming、模糊搜索 Ifrit、标签与封面解析 ID3TagEditor。见 [K/Common/FuzzySearcher.swift:22](Packages/FmusicKit/Sources/fmusicKit/Common/FuzzySearcher.swift#L22)、[K/Api/Local/MP3TagReader.swift:12](Packages/FmusicKit/Sources/fmusicKit/Api/Local/MP3TagReader.swift#L12)、[K/Player/EmbeddedArtworkExtractor.swift:23](Packages/FmusicKit/Sources/fmusicKit/Player/EmbeddedArtworkExtractor.swift#L23)、[M/XCallback/XCallbackManager.swift:599](fmusic-macOS/XCallback/XCallbackManager.swift#L599)、[I/Intents/IntentManager.swift:1017](fmusic/Intents/IntentManager.swift#L1017)。
- M/MacIcons.xcassets/WaveformIcon.appiconset/Contents.json:53–59 等资源槽位存在同像素图片。wave-512-1 与 wave-256-2、wave-128-2 与 wave-256-1、wave-16-2 与 wave-32-1 内容相同但倍率不同，保留。
- [K/Common/L10n.swift:299](Packages/FmusicKit/Sources/fmusicKit/Common/L10n.swift#L299)、700 的旧字符串仍由 [I/Screens/Player/PlayerControlView.swift:553](fmusic/Screens/Player/PlayerControlView.swift#L553)、[I/SwiftUI/Settings/DeveloperView.swift:58](fmusic/SwiftUI/Settings/DeveloperView.swift#L58) 使用。保留 UIKit、SwiftUI、Catalyst、Siri/Intents、播客与广播相关模型、历史迁移和平台媒体控制。
- 本次基础扫描未确认可直接删除的私有函数、第三方库或文件。后续可用 Periphery 辅助检查，逐项核对 Selector、Core Data、配置、动态资源和各平台目标。
- 原生 macOS 和共享核心 Swift 文件未发现明显的个人绝对路径或直接 print 调用。继续检查脚本、工程配置、日志、样本和文档。日志不得记录凭据、令牌、认证头和不必要的个人路径。验证 Keychain 迁移及 JSON 备份不含明文密码。

### 工程化

- [.gitignore](.gitignore) 第 9、21、44–46 行已有 build、xcuserdata、SwiftPM 和工具缓存规则。建议检查 .env、个人 xcconfig、SQLite 及 WAL/SHM、LocalMusic、TestMusic、LocalFixtures、LocalBackups、DMG、PKG、归档、证书、描述文件和诊断输出。保留可公开的示例配置与获授权的音频测试样本，避免全局忽略音乐和歌词扩展名。
- [README.md:64–102](README.md#L64) 已有功能、技术栈、安装、升级、Debug 构建、依赖与协议。补充根目录运行方式、自动测试、Release、DMG、恢复、WebDAV、联网隐私与移动端规划。当前第一段命令会改变目录，第二段需回到项目根目录。
- [BuildTools/package-macos.sh:6–10](BuildTools/package-macos.sh#L6) 区分 test 和 public。测试阶段仅使用 test。原生目标新增文件时核对 README 第 81 行的工程同步说明。
- 共享核心负责数据库、扫描、WebDAV、标签、元数据、歌词时间轴、封面策略、队列、歌单、历史、备份。平台适配文件权限、媒体控制、音频会话、缓存根目录和渲染。macOS 保留 AppKit，iPhone 与 iPad 预期共享原生移动端并适配布局。暂不大规模移动目录。

## 代码复用设计与移动端路线

以下组件名为建议边界，已存在的实现优先复用。先收拢调用点和测试，再决定是否新建文件。避免把所有工具放入没有明确职责的 utils 目录。

| 现有入口 | 可提取或复用的契约 | 关键约束 |
|---|---|---|
| AudioPlayer、BackendAudioPlayer | PlaybackSession、PlaybackRecovery、PlaybackPreloader、PlaybackProgress | 保留 AudioPlayer 对外接口。状态、队列、错误策略共享，解码器生命周期由播放会话管理 |
| OnlineLyricsService、MetadataBackfillService | MetadataService、MetadataMatcher、MetadataCandidate、MetadataConfidence、MetadataRequestCache | 平台只返回候选，匹配层评分，写入层检查账号、锁定与旧值，调度层负责取消及限流 |
| NetEase、QQMusic、Kuwo、MusicBrainz | 各自 Provider 和响应样本 | 来源故障独立降级；歌词、录音与发行版匹配分开，CAA 使用已确认的发行标识 |
| LocalLibraryIndexer、WebDAVLibraryIndexer | AudioMetadata、ArtistCredits、FileSourceLibraryWriter | 共享标准化和入库，文件枚举与网络读取保持独立；按需保留标签原文及来源 |
| CacheFileManager | CachePathResolver、CacheAccounting、CacheEviction、AudioCache、OfflineStorage | 区分可淘汰与永久副本，按账号隔离，统一处理写入、提交及清理 |
| ArtworkImageLoader、LibraryEntityImage | ArtworkResolver、ArtworkDownloader、ArtworkValidator、ArtworkCache | 共享来源选择、字节校验和请求去重，平台负责最终图像对象与展示 |
| LyricTimeline、LyricsRenderingSupport | LyricsTextDecoder、时间轴、音节进度与动画参数 | 沿用现有 LyricsWordWave；抽取可移植计算，AppKit 图层与窗口不直接交给 UIKit |
| 两个歌词搜索界面 | MediaDurationFormatter | 明确输入单位、小时格式、空值和国际化；显示规则一致才合并 |
| PlayerBar、NowPlaying、LibraryMenu | PlayerMenuBuilder、歌曲操作命令 | 共享操作语义，界面按上下文展示；不要把 NSMenu 放入核心 |

### 跨平台复用矩阵

| 模块 | 复用程度 | macOS 保留 | iPhone / iPad 适配 |
|---|---|---|---|
| 数据库、迁移、备份 | 高 | 现有 v51 与旧库迁移 | 同模型和验证规则，各端独立沙盒，备份不携带设备绝对路径 |
| 本地扫描、WebDAV | 高 | 目录事件、磁盘访问 | 文件选择和授权恢复，移动端文件提供程序，受限后台任务 |
| 标签、去重、艺人与专辑 | 高 | 原生表格和网格 | 共用解析、查询与版本选择，同一套样本验证 |
| 歌词匹配与时间轴 | 高 | 桌面歌词、菜单栏和侧栏 | 播放页与分栏展示，适配触控、字体和减少动态效果 |
| 封面、缓存、离线 | 高 | NSImage 和桌面容量策略 | UIImage 或移动视图适配，内存警告、低空间与断网恢复 |
| 队列、历史、智能歌单 | 高 | 窗口与快捷键 | 共用业务状态，触控排序、多窗口不重复记录播放 |
| 播放引擎 | 较高 | 当前流式引擎与输出设备逻辑 | 验证音频会话、中断、后台播放、耳机和蓝牙路由 |
| 系统媒体与凭据 | 部分 | 控制中心、Keychain 及平台适配 | 公开锁屏控制与凭据存储，单独验证权限，不依赖 MediaRemote |
| 页面与交互 | 业务可复用 | AppKit、菜单和桌面窗口 | iPhone / iPad 同一原生客户端，按可用宽度适配，不强行复用桌面视图 |

建议依赖方向为平台界面 → 用例与接口 → 共享模型。平台适配器在各自应用入口装配。原报告对核心业务复用率的 70%–85% 为初步估算，尚未通过逐模块构建证明，不能当作交付指标。

### 移动端后续待办（独立于本轮八批）

项目已有 fmusic-iOS 目录和历史 fmusic 客户端。先核对目标和资源归属，不覆盖既有目录。以下任务在用户启动移动端开发后独立验收。

- [ ] 移动端 A · 共用业务与原生系统能力
  - [ ] A.1 数据与文件
    - [ ] 通过文件选择器导入样本，重启、撤销权限和重新授权后核对状态
    - [ ] 同一批 FLAC、MP3、LRC 在三端产生一致的署名、专辑、封面顺序和时间轴
    - [ ] 验证离线下载、低空间回收、备份恢复与账号隔离，不沿用 Mac 的绝对路径
  - [ ] A.2 播放与系统
    - [ ] 锁屏、切后台、音频中断与耳机断开后，系统和应用内状态一致
    - [ ] 公开媒体接口正确处理播放、暂停、下一首、进度与封面
    - [ ] 记录真机和模拟器的验证差异，确认后台限制下恢复未完成任务
- [ ] 移动端 B · iPhone 与 iPad 自适应界面
  - [ ] B.1 iPhone 紧凑布局
    - [ ] 从曲库、搜索、专辑进入迷你播放器及全屏播放器，返回保留列表位置
    - [ ] 用触控完成队列排序、歌词跳转与信息编辑，检查大字体和 VoiceOver
  - [ ] B.2 iPad 分栏与窗口
    - [ ] 横竖屏、分屏及窄窗口切换后保持选中歌曲、导航栈和播放进度
    - [ ] 键盘、指针与触控均可完成搜索、播放及队列操作
    - [ ] 多窗口共享同一播放会话，关闭一个窗口不停止其他窗口播放或重复写入历史

## 回归证据与命令参考

日常回归按下表选取关联批次的三级用例，候选发布版覆盖所有适用项目。建议记录用例编号、构建号、设备与系统、测试数据、步骤、预期、实际、日志位置和结论。结论区分通过、失败、受阻、未测。涉及私人信息时仅保存脱敏证据。

以下命令供后续执行，从仓库根目录运行。本次文档扩充不执行构建。测试签名不等于已完成公开分发签名或公证。

~~~bash
swift build --package-path Packages/FmusicKit
swift test --package-path Packages/FmusicKit --disable-automatic-resolution
xcodebuild -project fmusic.xcodeproj -scheme fmusic-macOS \
  -configuration Release -destination 'platform=macOS' \
  -derivedDataPath /private/tmp/fmusic-audit-dd \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
app=/private/tmp/fmusic-audit-dd/Build/Products/Release/fmusic.app
codesign --verify --deep --strict "$app"
lipo -archs "$app/Contents/MacOS/fmusic"
bash BuildTools/package-macos.sh "$app" build/Release test
~~~

## 最小回归清单索引

每批执行相关项并在执行记录中填写结果。发布候选版执行全部，未执行的项目明确注明。

| 范围 | 测试与预期 |
|---|---|
| 启动与数据 | 全新安装、旧库升级、账号切换、备份往返、损坏和重复备份导入。收藏、历史、离线数据与账号边界正确 |
| 播放 | MP3、FLAC、AAC、WAV，快切 20 首，暂停和加载中拖动、拖至最后一秒，循环、随机、倍速、退出续播、坏文件、蓝牙断开。无崩溃、重复结束或旧曲覆盖 |
| 本地 | 重复扫描、中文、空格、#、%、&、Emoji，重命名、移动、删除、正常空目录、磁盘断开、单文件损坏。关联正确且不误清空 |
| WebDAV | 渐进同步、中断恢复、缓存命中、离线播放、后台同步与播放并行。普通清理不伤原件或离线副本，容量与磁盘一致 |
| 元数据 | 验证七级封面顺序、自动补齐、手动锁定、同专辑合唱合并、未知专辑隔离、双向艺人关联、完整署名及控制中心封面稳定 |
| 歌词与界面 | UTF-8、UTF-16、GBK，Seek 后桌面和侧栏同步，无白块，切歌无旧歌词，暂停停止动画，深浅色、全屏、小窗口正常 |
| 性能 | 万首真实列表、搜索、专辑滚动、切歌 100 次、开关侧栏 100 次、连续播放 8 小时。检查内存增长、实例释放、最小化 CPU 和断网恢复 |
| 发布 | 自动测试、干净 Release 构建、双架构、签名、DMG、隐私、许可证、版本与升级验证 |

建议性能目标为万首曲库首屏 500 ms 内、常用查询 150 ms 内。记录机器、系统、冷暖缓存和数据规模，以上为目标，尚未实测。

## 分批实施与验收

以下均为计划。涉及文件以对应问题中的目录为准，每批先验证现状，独立回归。

| 批次 | 主要文件与实施内容 | 完成标准 |
|---|---|---|
| 1 | BackendAudioPlayer、AudioPlayer、PlayerUtil、PlaybackClock、PlayerBarViewController。处理 P0-01、P1-01/02 | 坏文件安全跳过，连续失败有界，切歌、Seek、倍速、循环和恢复通过 |
| 2 | CacheFileManager、PersistentStorage、FileSourceLibraryWriter、OfflineDownloads、LocalLibraryIndexer、WebDAVLibraryIndexer。处理 P0-02/03 | 注入保存失败和取消后缓存一致，链接、离线副本、原件及其他账号安全 |
| 3 | LocalLibraryIndexer、WebDAVLibraryIndexer、FileSourceLibraryWriter、LibraryStorage、LibraryHealth。处理 P1-03 至 06 | 移动保留关联、增量更新正确，失联和部分失败不会错误清库 |
| 4 | OnlineLyricsService、MetadataBackfillService、ArtistCredits、MP3TagReader、FlacTagReader、WebDAVAttachments、LyricTimeline。处理 P1-07 至 09 | 编码、艺人、版本和封面样本通过，保留手动设置，失败可追踪 |
| 5 | ArtworkImageLoader、LibraryEntityImage、SongsViewController、LyricsSidebarViewController、DesktopLyricsWindow、PlaybackClock、MetadataBackfillService。处理 P1-10 至 14 | 完成性能采样，验证并发、可见性、长期播放和大库刷新，记录指标与偏差 |
| 6 | 在线服务、播放器控制器、歌词侧栏、设置组件、缓存管理。处理 P2 重复逻辑和过大文件 | 分模块小步重构，功能回归通过，移除项有跨目标无引用证据 |
| 7 | Packages/FmusicKit、Platform、Player、Storage、Api、原生与旧客户端。处理 P0-04 和移动端隔离 | 共享核心通过 iOS 构建验证，公开接口路径独立可测，保留移动端资源和迁移 |
| 8 | .gitignore、README.md、Info.plist、Package.swift、BuildTools、Xcode 工程、FmusicKitTests。处理 P0-05 与发布检查 | 干净构建、全量回归、迁移恢复、签名和测试包验证完成。明确剩余公开发行阻塞项，等待发布授权 |

## 执行记录

| 日期 | 批次与版本 | 变更 | 验证结果 | 遗留与下一步 |
|---|---|---|---|---|
| 2026-12-17 | 审计基线 · Build 22 | 仅保存审计文档 | 只读检查，无新增运行测试 | 等待用户指定批次，建议从第 1 批开始 |
| 2026-12-17 | 第 1 批 · Build 23（部分验收） | 播放错误分类、队列恢复、会话 UUID、延迟 Seek 再限界、播放栏提示 | 125 项测试全部通过，含两项开启静音样本的集成测试。Release 双架构、本地签名、DMG 和 SHA-256 校验通过 | 真实 WebDAV、蓝牙、界面与重启场景待验收，暂不勾选整批 |
| 2026-12-18 | 第 1 批 · Build 24（部分验收） | 进度请求使用独立版本，缓冲期间接受跳转，按条目 UUID 撤销等待和解码中的预载 | 127 项测试通过，另重复 3 项静音集成测试通过。Release 双架构、签名、DMG 校验通过 | 已勾选 1.2.3；真实网络缓冲、蓝牙和界面联调仍待验证 |
| 2026-12-18 | 第 2 批 · Build 25 | 扫描、普通清理、下载页移除改为先提交后删文件，增加账号路径与文件身份校验、失效歌曲清理重试 | 全量 134 项通过，另增下载取消与离线重播专项 1 项通过。Release 双架构、签名与测试 DMG 校验通过 | 下一批为第 3 批。第 1 批实际设备项独立保留 |
| 2026-12-18 | 第 3 批 · Build 26 | 本地文件身份索引、移动后修复播放链接、目录事件合并与局部重读 | 全量 138 项及另增空目录专项 1 项通过，FSEvents 隔离测试通过，Release 双架构、本地签名与 DMG 校验通过 | 设备与界面待验收项保留，下一批为第 4 批 |
| 2026-12-18 | 第 4 批 · Build 27 | 多编码歌词、合作署名去重、内嵌正面图优先、跨平台候选回退与失败提示 | 143 项通过，Release 双架构、签名和 DMG 校验通过 | 第 5 批为内存、网络调度与大曲库性能 |
| 2026-12-18 | 第 5 批 · Build 28 | 限制封面解码并发、播放让流、后台歌词候选查询和页面任务回收 | 147 项通过，双架构 Release、签名与 DMG 校验通过 | 整机性能与长时间播放待验收，第 6 批为重构 |
| 2026-12-18 | 第 6 批 · Build 29 | 统一标签、时长、歌词输入，拆分在线服务与客户端界面 | 149 项通过，双架构 Release、签名与 DMG 校验通过 | 交互与动态引用全量核查待验收 |
| 2026-12-20 | 第 7 批 · Build 30 | 公开系统媒体通道、移动端编译与平台边界 | 151 项通过，兼容配置 8 项通过，两端构建通过 | 控制中心实测与移动端真机另验 |
| 2026-12-20 | 第 8 批 · Build 31 | 隔离源码、压力回归、安装包验收 | 153 项通过，另测 3 轮百次切歌 | 暂缓公开发布，缺正式签名、公证和实机长测 |

### 第 1 批 · Build 23 验收交接

- [播放恢复策略](Packages/FmusicKit/Sources/fmusicKit/Player/PlaybackRecovery.swift) 按失败类型处理。当前连续第 5 次失败或即将重访失败曲目时停止。正常渲染或手动选择重置计数。失效仅针对本次播放，不永久删除歌曲或修改原文件。
- [后台播放器](Packages/FmusicKit/Sources/fmusicKit/Player/BackendAudioPlayer.swift) 与 [队列](Packages/FmusicKit/Sources/fmusicKit/Player/AudioPlayer.swift) 已对接。复用底层条目 UUID 校验开始、结束、预载失败、取消和来源错误。封面、歌词原有校验仍独立，1.2.1 未整体验收。
- 1.1.3 由 [失败边界测试](Packages/FmusicKit/Tests/FmusicKitTests/PlaybackTests.swift) 及 [隔离 Core Data 队列](Packages/FmusicKit/Tests/FmusicKitTests/StorageRegressionTests.swift) 验证，覆盖单项、全坏回绕、次数上限、重新选择与用户队列优先级。
- 1.1.4 由 [网络测试](Packages/FmusicKit/Tests/FmusicKitTests/RemotePlaybackTests.swift) 验证 401、403、404 各只请求一次，前两者产生账号权限提示并阻止继续，404 可跳曲。播放器提示外观未目测。另测 503 总请求 4 次，断网等待与恢复，尚未验证真实账号断网后的整套缓存选择。
- 1.3.5 采用原有末尾 15 秒阈值，保留原测试约定。验证时长缩短后拒绝过期断点、异常恢复目标限制在媒体时长内。重启持久化仍需独立验证。
- [静音集成测试](Packages/FmusicKit/Tests/FmusicKitTests/PlaybackIntegrationTests.swift) 实测 20 次快速切换、暂停后依次拖至 1、6、2 秒并恢复，七档倍速下 Seek 后进度前进。正常 WAV、FLAC、MP3、AAC 本地与 HTTP Range 播放及跳转通过。80 字节截断 FLAC 和无效 MP3 最初只停止，修复后均进入错误状态。队列与解码分别测试，尚未在同一端到端用例核对每首只提示一次。
- 复测时设置 FM_SILENT_FIXTURES 指向隔离目录，提供 8 秒 44.1 kHz 双声道静音 sample.wav、sample.flac、sample.mp3、sample.aac，broken.flac 取 FLAC 前 80 字节，broken.mp3 内容为 not audio。设置 FM_LOOPBACK_AUDIO 为支持 HTTP Range 的本机测试目录 URL（仅 127.0.0.1），运行上方 swift test。未配置样本时两项集成测试跳过，仅配置样本时不测 HTTP。
- 后续按未勾选项继续。重点检查真实曲库移除文件、暂停时网络返回、预加载换队、单曲与列表循环、声画歌词同步、退出续播、真实 WebDAV 和蓝牙路由。不要用 HTTP 回环代替 WebDAV 认证和设备联调。测试版未公证，编译仍有原有链接器及 AppIntents 警告。

### 第 1 批 · Build 24 验收交接

- 1.2.3 已用 [testReplaceDecodedPreload](Packages/FmusicKit/Tests/FmusicKitTests/PlaybackIntegrationTests.swift) 验证。静音 WAV 播放中预载 MP3，取消后改排 FLAC，两轮均直接进入替换条目。撤销已缓冲内容时可按当前进度重新填充，真实弱网下的切换延迟待测。
- 1.3.1 已覆盖暂停连续拖动与解码中旧请求完成时保留最新目标。见 [testSeekWhileDecoderIsBusyDoesNotLoseLastTarget](Packages/FmusicKit/Tests/FmusicKitTests/RemotePlaybackTests.swift)。本轮未启用 HTTP 回环，尚未验证真实 WebDAV 缓冲期间连续拖动，保留空框。

### 第 2 批 · Build 25 验收交接

- [缓存文件](Packages/FmusicKit/Sources/fmusicKit/Storage/CacheFileManager.swift) 仅重试当前账号 songs 目录内身份仍匹配且未被重新引用的失效项。播放保护阻止清理后，模拟重建管理器再执行两轮，验证同路径替换文件不丢、容量不重复扣减。普通清理遗留文件等待下一次清理。
- [事务测试](Packages/FmusicKit/Tests/FmusicKitTests/CacheEvictionTests.swift) 在 Core Data 保存时注入磁盘空间不足，验证回滚。扫描取消保留符号链接，成功提交只移除链接。普通缓存清理保护离线副本、播放项及其他账号。手选封面路径位于独立 ChosenCovers 目录，按代码边界核验。
- [回归脚本](BuildTools/test-playback.py) 在仓库根目录运行 python3 BuildTools/test-playback.py，需 ffmpeg 和 Swift。使用临时静音样本、只读回环 DAV 和随机认证信息。验证四格式播放与跳转、延迟暂停、缓存文件重播额外音频请求 0 次和 0 字节、取消后无成品、重试后本地播放。缓存重播测试直接打开已写入文件，不覆盖实际用户账号下播放器自动选源。未连接私人服务器、未实际填满硬盘。
- 本批针对共享核心扫描、缓存维护和 macOS 下载页。历史移动端直接删除入口、真实服务器表现和蓝牙设备测试仍需后续验证。提交和磁盘操作间异常退出可能留下孤立文件，下一次维护时核查。未公证或对外发布。


### 第 3 批 · Build 26 验收交接

- [x] 在共享核心 LocalTrackIndex、LocalLibraryIndexer、FileSourceLibraryWriter 和 OpenedFileLibrary 中复用已有歌曲 ID。首次完整扫描按已有路径建立账号索引，后续同卷移动核对文件资源标识、时长与分段 SHA-256。副本不按内容强行合并。换盘或首次建索引前已移动的文件不保证找回关联。此机制仅用于本地目录。
- [x] 隔离数据库验证改名、跨目录移动、重复扫描、收藏、播放计数、歌单和链接目标。同路径换内容后不继承进度或收藏。模拟失败路径保留及已删除歌曲清理。空目录专项验证文件移出后曲库检查显示不可用，移回后恢复。
- [x] macOS AppDelegate 的 LocalMusicWatcher 使用 FSEvents 与 1.5 秒合并。隔离脚本使用实际文件事件和模拟同步回调，60 个音频文件及封面和歌词只追加一次回调，停止后无回调。普通事件仍枚举路径，仅重读变化目录和未建索引的歌曲。目录结构变化或事件丢失时全量复查。iOS 和 iPadOS 复用身份判断，监听由平台适配。
- [x] 本地与回环 WebDAV 静音样本两次枚举并播放特殊字符文件名。首次 503 后重试成功。另有截断 XML、失败重试、断点及分批可见性测试。
- [ ] 发布前实际验证首次导入中退出重开、磁盘拔插及重新授权、切换账号、界面实时更新、歌词偏移与锁定封面。未对真实用户库或服务器写入。


### 第 4 批 · Build 27 验收交接

- [x] 本地、WebDAV、手动导入共用 LyricsSidecarReader。WebDAVTransferTests 使用本地文件与模拟响应核对 UTF-8、UTF-16 LE/BE 各带及不带 BOM、GBK、GB18030、Big5 共九组。含负偏移、混合换行、同时间行和非法秒数。无 BOM 的中文旧编码可能有歧义，短文本不能保证自动识别。
- [x] ArtistCredits 保留独立标签并去掉重复署名。FileIdentityTests 覆盖 FLAC、ID3 多值、白名单、徐良 4 首和汪苏泷 6 首、专辑计数与完整合唱署名。
- [x] FLAC、MP3 优先有效正面图。以 FLAC 颜色样本验证封底先出现、正面优先、截断后回退同名图及目录图。沿用 WebDAV 索引版本 8，避免升级后全量重读。已缓存的旧封面不强制替换。
- [x] 已知图片与未知专辑独立处理。按网易云、QQ、酷我、MusicBrainz 顺序跨曲目尝试。用《素颜》《他的猫》《City Of Stars》构造固定候选，覆盖各来源命中、前置超时、429 及空结果回退。仅验证匹配逻辑，不代表真实服务命中。
- [x] 曲库检查与设置显示查询、候选、下载解码及图片保存失败的分类汇总。自动任务中临时错误不再按普通无结果缓存七天。旧失败记录随策略版本 12 重试。
- [ ] 发布前补验桌面及侧栏实际播放、暂停与切歌，艺人页和导出联调，真实锁图及解除锁定、自动补全与落盘失败，以及各服务和 CAA 的实际联网行为。未改动真实用户曲库。


### 第 5 批 · Build 28 验收交接

- [x] 播放调度与查询
  - [x] BackendAudioPlayer 缓冲事件预留 3 秒，Seek 预留 2 秒。WebDAV 批次及后台元数据、歌词、封面任务在发起工作前等待，单次等待上限 6 秒。持续预留时 WebDAV 批次缩至 1，流播放时上限 2。测试覆盖取消、到期和并发恢复。已发出的请求不强行中断。
  - [x] 本机回环 WebDAV 静音 WAV，单独播放与同时执行 6 轮目录和音频头读取各一次。首次进度 86.6 / 84.7 ms，之后约 1.2 秒内每 20 ms 采样，两组均观察到 0 次再缓冲、等待 0 秒。首次进度仅为首响代理，不能外推真实弱网。
  - [x] Apple M4，macOS 27.3，独立 XCTest，临时 SQLite 新建后各查询 3 轮。1000 首全部 ID 1.91–2.04 ms，多词匹配 2.09–2.73 ms。10000 首全部 ID 26.50–26.67 ms，多词匹配 21.28–21.88 ms，未命中 9.47–9.69 ms。未清系统文件缓存。歌曲搜索防抖 160 → 80 ms，旧任务取消并核对账号。保留 NSTableView 复用，是否分页等实测界面耗时再决定。
  - [x] LibraryStorage 按缺失歌词与已有歌词分开取 ID，MetadataBackfillService 停止整库预读和排序，按匹配预算处理，分段让出主线程。首次测试的合成歌曲缺文件大小和可用状态，被有效性谓词排除，补齐样本后重跑全量通过。
- [x] 图片与生命周期
  - [x] ArtworkImageLoader 共享请求按路径与尺寸合并，最多 4 个异步解码，最后一个消费者取消时撤销请求。100 请求隔离测试以 3 个并发上限验证排队取消。macOS 内存压力时清共享缓存，网格和下载页取消过期任务，下载页隐藏或最小化后停止轮询。
  - [x] 共享 ArtworkImageLoader 缓存 300 项 / 32 MiB，Screens/LibraryEntityImage 的 300 项 / 64 MiB 仅 UIKit 编译，保留给移动端。侧栏 240 项 / 16 MiB 是歌词栅格缓存。独立 XCTest 使用 100 份 1200×1200 PNG，缩至 384×384，约 309 ms，保留 56 张。测试进程最大 RSS 64.3 MiB，非正式应用峰值，NSCache 限额为建议值。
  - [x] 100 次 MP3 / WAV 快速切换及暂停拖动测试通过。复测可运行 python3 BuildTools/test-playback.py。
- [ ] 待实测
  - [ ] 冷暖启动与首屏交互、快速输入及滚动、界面渲染和主线程分组耗时，真实网络首响和弱网。
  - [ ] Instruments 对比切歌、反复打开页面、最小化与暂停，以及 8 小时连续播放、不同外观和窗口布局。以上均未在用户真实账号执行。


### 第 6 批 · Build 29 验收交接

- [x] 核心复用与替代记录
  - [x] 两处歌词搜索时长函数改用 Common/MediaDurationFormatter.swift，统一毫秒截断及小时显示。重复标签结构和轨号解析由 Api/Local/AudioTags.swift 与 FileSourceMetadataReader 承接，保留 FLAC、MP3 专用解析与 AVFoundation 回退。本地、WebDAV、缓存标签回读共用入口。
  - [x] 歌词文件读取复用 LyricsSidecarReader，缓存访问补充账号边界。Api/Lyrics/ 分离网络请求、模型、四种歌词服务、评分、缓存构建与发行信息。固定样本覆盖响应解码、异常、候选评分和发行来源优先级，未测试线上接口可用性。
  - [x] 播放栏和正在播放页共用 PlayerEntityActions.playbackMenu。静态核对列表仍传选中实体，保留移除、切换版本。侧栏与桌面共用 LyricsWordWave，侧栏控制器保留滚动与跳转。
- [x] 编译与回归
  - [x] 12 个新 App 文件核对工程引用，拆分进度、信息、菜单、音量、播放控制、队列、背景、歌词单元格、登录布局、备份和同步计划。专项 52 项与 65 项有重叠，最终 BuildTools/test-playback.py 全量 149 项零失败，含回环 WebDAV。工程与 Info.plist 校验通过。
  - [x] 抽查本地扫描、WebDAV、缓存播放日志，移除完整文件地址和可能带路径的错误描述，保留错误码。保留上表三项依赖、多倍率图标、移动端文案、旧界面和迁移模型，未删除跨端资源。
- [ ] 实机和引用复核
  - [ ] 键盘控制、更多按钮高亮、右键非当前曲、歌单移除、版本切换、歌词翻译和点击跳转。
  - [ ] 首次同步、切换账号、设置搜索、深浅色切换。跨目标动态资源与字符串尚未穷举，iOS/iPadOS 构建另验。


### 第 7 批 · Build 30 验收交接

- [x] Xcode 27.2 构建与隔离
  - [x] fmusic-macOS / platform=macOS / Release 与 fmusic-iOS / generic/platform=iOS Simulator / Debug 均编译了 fmusicKit，后者包含历史 UIKit、SwiftUI、Intents，设备族 [1,2]。初次下载缓慢、未完成的缓存缺失 Git 对象，按锁定版本复用本机仓库后成功。移除旧 AppDelegate.swift 唯一无定义的 applyMultiAccountSettingsUpdateIfNeeded 调用。旧账户升级仍需真机样本验证，Catalyst 保留未单独编译。
  - [x] 两端资源包核对 v49、v50、v51，macOS 测试逐个加载并验证顺序。BuildTools/test-playback.py 共 151 项通过。UIKit 的 PlatformDevice 设备信息与布局默认值在主线程读取。
  - [x] PlatformNowPlaying → MacNowPlayingCenter → MediaPlayerNowPlayingCenter。默认过滤内部图片字段、保留公开封面、抑制重复位置更新。仅 macOS 本地兼容编译可用 -Xswiftc -DFMUSIC_LEGACY_MEDIA_REMOTE，注册成功后元数据只推送一次，失败走公开接口。兼容配置 ArtworkLoadingTests 8 项通过，未驱动系统面板。两端二进制含公开 MediaPlayer，未检出私有路径和设置符号。公开打包脚本增加拦截，未执行公证。
- [x] 复用矩阵核对与原生客户端接口约定（下列接口为规划）
  - [x] 页面 → 共享服务 → 存储。Api、Storage、Player 未发现直接依赖窗口或页面生命周期。CoreDataMigrator 与 ListeningBackup 负责迁移和备份，LocalLibraryIndexer、WebDAVLibraryIndexer 经 AudioTags、ArtistCredits 与 FileSourceLibraryWriter 入库。移动端授权交给文件选择器，逐设备恢复书签，不共享绝对路径。
  - [x] OnlineLyricsService 和时间轴供各端渲染。ArtworkImageLoader 的外观与 PlatformImage 按平台处理。PlayQueueHandler、ListeningList 与缓存提供业务状态。UIKitMediaSession 负责中断及路由，桌面沿用 AppKit 适配。QuickActionsHandler、ShareSongAction 保持 UIKit 条件隔离。
  - [x] 按账号共享队列和播放器，每个窗口独立保存路由、筛选、选中实体 ID 和滚动位置。iPhone 紧凑栈、iPad 分栏与窄窗共用列表查询、详情 ID 和播放命令。切换宽度保留选择，多窗口只由播放服务记一次历史。
- [ ] 后续独立验收
  - [ ] macOS 对照公开版与兼容版，连续播放有图和无图曲目、暂停、拖动、切歌，记录标题、封面过渡、媒体键、进度和退出清空。尚无实机证据证明必须依赖兼容通道。
  - [ ] iPhone / iPad 以本地 FLAC、WebDAV AAC、已下载和未下载歌曲验证断网、权限撤回、文件移动、低空间、锁屏后台、电话中断及蓝牙断开。验证 iPad 窄窗恢复和跨窗口队列。旧客户端仍有编译警告，本批未交付新移动端界面。


### 第 8 批 · Build 31 验收交接

**结论：本地测试可用，暂缓公开发布。** 当前按官网直接分发评估，不代表已完成 App Store 审核准备。Build 30 运行期间未替换原路径。新应用位于 `build/Release/Build-31/fmusic.app`，先退出旧版再启动。两版默认共用账号和曲库。

- [x] 可复现性与交付物
  - [x] Xcode 27.2、arm64 主机，使用 BuildTools/release-source.py 枚举现有源码与未忽略的新文件，排除已删除文件、个人数据和构建目录，生成 SOURCE.sha256。隔离目录使用本机依赖仓库缓存与锁文件，重新编译 FmusicKit 和 macOS Release。未验证全新网络下载。新增备份测试后重跑全套，应用源码不变。
  - [x] 检查忽略规则、测试资源例外、个人根路径和 URL 凭据模式。命中的认证 URL 位于 AccountVaultTests 合成样本。Git 仍有 74 个未跟踪文件，含模型、测试和打包工具。快照不等于提交，不能仅导出 HEAD。CI 增加清单和挂载核验，YAML 本地解析通过，未触发远端运行。
  - [x] 随镜像附 GPL、AudioStreaming、Ifrit、ID3TagEditor、Ogg、Vorbis 许可文本。README 增加根目录命令、同步与隐私、升级恢复、移动端说明。测试 DMG 只读挂载，复制到临时目录再验证严格签名、WaveformIcon、v49–51 模型与两种架构。未发现私有媒体入口。SHA256 为 `54cc559597b83c980c5b529b5e141a61a86384d315a1d2d2511994cc3188e5ac`。
  - [x] 构建出现 4 条 fmusicKit.o 链接目标歧义、1 条 AppIntents 元数据跳过警告。hdiutil 创建与挂载命令有弃用提示。新版系统后续需复测链接和磁盘工具兼容性。
- [x] 自动化证据（共享包测试与静音样本，非整机 UI 指标）
  - [x] 153 项零失败，约 57 秒。覆盖回环 WebDAV、离线、损坏样本、拖动、封面、歌词、迁移及账号保护。v49 备份目录不可用时原库仍可读，成功迁移可读取备份，v50 合唱迁移验证双向关联。JSON 校验字段白名单、损坏输入、版本 0/2、错账号和重复合并。
  - [x] WAV、MP3、FLAC、AAC 每 70 ms 请求切换一次，分 10 组核对最终曲目、播放状态和进度。全量中 100 次耗时 7.39 秒，额外三轮各 100 次为 7.52、7.49、7.49 秒。未模拟每次 GUI 点击或验证音质。
  - [x] 一万首临时 SQLite 三轮取全部 ID 25.2–25.7 ms，命中单条 19.9–20.5 ms，无结果 8.6–8.7 ms。100 张 384 px 缩略图约 0.30 秒，保留 56 张。回环无扫描与同时扫描首次进度约 44/42 ms，均无停顿，不外推公网表现。
- [ ] 公开发布前阻塞项
  - [ ] 取得 Developer ID Application 身份，开启 Hardened Runtime，复核权限、签名、时间戳，授权后公证、装订、Gatekeeper 与隔离下载验收。当前仅 ad-hoc，无上传。参见 [Apple Developer ID](https://developer.apple.com/developer-id/)。
  - [ ] 确认提交范围和对应源码包，复查联网服务条款、封面歌词再分发、隐私说明、局域网与目录授权。使用干净检出复测 CI。无远端提交。
  - [ ] 真实设备新用户空库首次启动、旧库副本完整升级对账、取消导入、钥匙串重启与退出、控制中心与断网重连。当前已有用户实例运行，未并行打开共享曲库。arm64 运行测试进程，未启动候选 App，Intel 仅验证构建。
  - [ ] 最低支持版本与当前系统分别验收，实机开关侧栏 100 次、万首滚动、连续播放 8 小时，记录 Instruments 内存与 CPU、崩溃和卡顿，复查前七批未勾选项。不得将短时静音测试等同于长期稳定性。
