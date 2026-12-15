# LFN（Love for NAI）官方启动器｜工程交付与验收总表

**历史审查基线，非当前操作清单。** 下文第 1–3 节保留集成前的回放记录与需求，四份补丁已经集成，请勿再次应用或反向撤回。现工作树已还原 SQLite（46,792,704 字节）、校验依赖、用 Flutter 3.47.5 生成四语并恢复模型输出。发布与签名约束以[发布工程](<LFN-release-engineering.md>)和当前 Actions 配置为准。本文、测试及各补丁均仅供本地使用。

## 1. 按职责取用

| 要解决的问题 | 交付物 | 使用方式 |
|---|---|---|
| 账号怎么隔离，哪些服务应复用，哪些协议要分开？ | [主报告：账号、全局服务、画廊与水印预设](<LFN-Launcher-integration-review.md>) | 从现有调用方、协议矩阵及架构图确定边界，再按分期拆任务。 |
| 原件怎样保真，卡顿从哪里量，分块与投稿怎样接？ | [专项：影像、性能、分块与社区](<LFN-Launcher-performance-and-image-workflows.md>) | 包含源码定位、SQL、几何样例、请求结构、作业恢复和交互验收。 |
| 怎么构建并发布六个安装包？ | [发布工程：现状对照、配置与演练](<LFN-release-engineering.md>) | 区分原工作流、拟议差异、离线验证及正式分发前提。 |
| 怎样在本机复查算法和索引？ | [离线回放脚本](<lfn-offline-evidence.mjs>) | Node 24 读取已审阅的参考源码和专项 SQL，仅使用内存数据库，不请求线上服务。 |

在 Launcher 根目录保留 `docs/` 相对结构。源码链接针对检查时的工作树，默认旁边有 `love-for-nai/` 和 `Aaalice_NAI_Launcher/`；压缩包不包含三个工程或用户数据。Launcher [版本与 SDK](<../pubspec.yaml#L1-L8>) 为 `4.4.1+48`，当前分支尚无初始提交；参考仓 `6ecccd1` 有未提交变动，不能仅凭该提交号复原当时的全部文件。切换基线后先重新核对锚点和差异。

### 四个可分别审阅的变更集

| 顺序 | 补丁 | 已编写内容 | 仍需实施或复核 |
|---|---|---|---|
| 1 | [Agent 设置排序](<agent-model-settings-order.patch>) | 2 文件，+31/−10。将有模型时出现的上下文输入与帮助整体前移，扩充原有多尺寸测试。 | 只调顺序；[供应商分组](<../lib/presentation/screens/settings/sections/agent_settings_section.dart#L139-L225>)仍要另行移除。 |
| 2 | [影像与模型基础](<lfn-image-workflows-foundation.patch>) | 24 文件，+729/−69。账号模型目录、绑定控件、签件字节核验、V2 规划、目录判空、附件解码及两处菜单回调，含 5 个新增测试文件、10 个用例。 | 旧构造函数仍可用；目录、验签、去参和投稿均需可信调用方。没有回调时不显示相应新动作。页面、HTTP、数据库迁移与 Agent 工具仍按专项实施。 |
| 3 | [三语 README 与应用介绍](<lfn-official-brand.patch>) | 23 文件，+260/−146。三语说明将路线图和可用功能分开；更新应用描述、四语标题、启动页、关于、托盘和桌面名称。Windows 原生和 Flutter 标题同步，附单实例契约测试。 | 核实本地化生成、长文案、二次启动、托盘唤回和原数据兼容。保留应用 ID、互斥体、数据目录及版本号。 |
| 4 | [六产物发布工程](<lfn-release-matrix.patch>) | 8 文件，+200/−83。保留现有三平台构建，补充标签校验、应用与打包展示名、签名和 ABI 检查、发布审批及上传清单。 | 更新源决策、应用身份、签名材料、真实构建及三平台安装验收先于公开分发。 |

“独立”指每份差异可在检查时基线上单独做 `git apply --check`。不代表免生成、免测试、可单独上线。影像和品牌共享四个 ARB，先应用所选补丁，之后统一生成本地化；不要在两份差异之间生成。

## 2. 实施依赖与放行条件

```mermaid
flowchart LR
  A[账号身份、授权与会话世代] --> M[绑定模型和费用]
  A --> G[访客与本人画廊隔离]
  A --> V[官方原件准入和原子交付]
  V --> W[去参副本和用户叠层]
  V --> P[投稿和展示]
  G --> P --> S[榜单与工作台]
  M --> J[通用付费任务协调器]
  V --> J --> T[分块页和 Agent 工具]
  B[历史与图库基线、Agent 帧分析] --> R[设备验收]
  W --> R
  S --> R
  T --> R
  R --> F[签名、安装升级与发布门槛]
```

**优先级 0：官方水印。** [官方载荷](<../../love-for-nai/src/lib/image-watermark-container.ts#L1-L24>)是容器签名，并非一定有可见图标。客户端的完整文件摘要只证明字节未变，不代表服务端认证。按[原件交付方案](<LFN-Launcher-performance-and-image-workflows.md#L16-L57>)做如下验收：

- [ ] **一项一验**：生成、队列、Agent、图库、历史和恢复都先暂存每个实际文件；校验签发、归属、用途、会话及版本，记录长度、MIME 和全文件 SHA-256。未验图片不冒充原件展示或交付。
- [ ] **展示与输出分离**：完整等比取景，不裁角、不让标志遮挡。用户水印为独立图层；保护区域未知时保护全图。保存、相册、复制、分享、拖放和桥接只走保真通道，读回一致后才提交。仅能接收像素或二次编码的出口保持关闭。
- [ ] **去参是另一件作品文件**：不覆盖原件、不复用旧载荷、不静默上传；核实服务端清理、重新签发及来源链。验签失败、断流、换号、篡改一个字节、错用缩略图和中途取消的错误放行数均为 0。
- [ ] **先补证据再收费**：[公开校验](<../../love-for-nai/src/app/api/images/verify-watermark/route.ts#L17-L49>)上限 25 MiB，[去参接口](<../../love-for-nai/src/app/api/images/metadata-strip/route.ts#L22-L59>)上限 32 MiB 且有像素限制。两者不等价。对超限文件、派生父子关系及可见标记区域，缺相应证明就停在待核；已知无法交付时不先付款。

### 逐项验收清单

| 验收点 | 应看到的结果 | 证据与实施入口 |
|---|---|---|
| □ 注册、登录、添加与切换 | 沿用原登录页；验证注册策略、验证码、二次验证、同站多账号与跨站同名。A→B→A 旧响应失效，503 保留原会话，401 仅处理本账号。 | [主报告 §2](<LFN-Launcher-integration-review.md#L51-L83>) |
| □ 全局服务 | 生成、队列、历史、钱包、统计、助手与桥接使用同一账号范围；Web、Draw、原 NovelAI 独立鉴权。分开结算 AFF、套餐与 Anlas，结果不明不换通道重发。 | [主报告 §3](<LFN-Launcher-integration-review.md#L84-L145>) |
| □ 模型与设置 | 只显示当前账号、任务和绑定所允许的精确变体。平台切换只走「切换账号 / 账号管理」。生成、分块、聊天及助手均无供应商选择或分组；无能力时禁用。设置顺序为**更换模型 → 上下文窗口 (token) 及帮助 → 管理服务商 → 阅读 / 密度**。 | [过滤与提交校验](<LFN-Launcher-performance-and-image-workflows.md#L166-L191>)、[设置](<LFN-Launcher-integration-review.md#L228-L240>) |
| □ 在线画廊 | 在原来源下拉增加 **LFN 画廊 (Love for NAI)**；同一路由、瀑布流、分页、预览、详情和收藏。保留字符串 ID、权限遮罩、私有缓存隔离及两行工具栏职责。 | [主报告 §4](<LFN-Launcher-integration-review.md#L146-L194>) |
| □ 用户水印 | 命名预设支持多文字、多标志、排序、复用、撤销、重名、资源缺失和 V1 回退；原官方签件全程独立。 | [主报告 §5](<LFN-Launcher-integration-review.md#L195-L227>) |
| □ 两处右上角菜单 | 查看器与在线详情按**复制图像 → 创建无元数据副本 → 上传到 LFN 画廊**排列。打开时冻结媒体，提交时复核；视频、无原图、切号或失效回调不误操作。去参与投稿互不自动触发。 | [清理](<LFN-Launcher-performance-and-image-workflows.md#L58-L71>)、[菜单与表单](<LFN-Launcher-performance-and-image-workflows.md#L350-L402>) |
| □ 投稿与活动 | 本人历史引用和本地文件两条路径；送审不标为已公开，超时先查本人作品。仅 LFN 画廊显示当期活动排行榜，名次、奖位、冻结和下架分别处理。 | [活动榜](<LFN-Launcher-performance-and-image-workflows.md#L403-L419>) |
| □ 创作者工作台 | 手机「更多」及桌面侧栏进入 `/creator-studio`；**我的发布 / 活动投稿 / 数据分析**。收益按账本统计，未知数据显示缺失而非零；撤回、重投、修改公开方式分别确认。 | [数据口径与状态转换](<LFN-Launcher-performance-and-image-workflows.md#L420-L452>) |
| □ 独立分块页 | 「更多」及侧栏进入 `/tiled-upscale`，复用主生图两套桌面布局和手机控件，草稿独立。选择、拖放、粘贴、2–6×、1024² 与单侧上下文 0–32 如实呈现。V2 的 832×1216 @6 为 **48** 块，非 63。 | [导航、控件、几何](<LFN-Launcher-performance-and-image-workflows.md#L192-L236>) |
| □ 作业与 `tiled_upscale` | 页面和原生工具共用审批、同键受理、进度、明确取消与恢复。价格未知停止付费；下载完整签件而非预览，持久交付后再 ACK；失败只重试对应阶段，不重复付费。 | [任务协议与工具](<LFN-Launcher-performance-and-image-workflows.md#L237-L349>) |
| □ 大图库与历史 | 0/1k/10k/100k 图 × 0/50 历史，首次建库、冷热启动分组，各 ≥20 次，记录首帧、首交互、首历史、首屏、扫描完成的 P50/P95 与 IO。已建库首屏无全目录遍历；同阶段旧耗时/新耗时 ≥100 才可称该指标百倍。 | [关键路径与索引](<LFN-Launcher-performance-and-image-workflows.md#L72-L125>) |
| □ Agent 多图 | 1/2/4/8 图、重复与倒序、不同方向和 DPR，分别量焦点、发送、滚动和清晰时间；对照 60/120 Hz 的 16.67/8.33 ms。区分逻辑布局、解码像素与缩略图来源，不预设按序号压缩。 | [复现实验](<LFN-Launcher-performance-and-image-workflows.md#L126-L165>) |
| □ 全部界面 | 仅用 Launcher 原生组件、布局、字号和交互，不照搬 LFN Web。遍历 16 个 AppStyle 及支持的明暗模式，简繁英日、字体 1–3×、密度、减弱动效、键鼠触控、横竖屏及 IME；宽度 320/600/700/840/1180/1600，含 QuickTagCloud 回归。 | [主题与灰度](<LFN-Launcher-performance-and-image-workflows.md#L453-L468>)、[画廊约束](<../AGENTS.md#L144-L154>) |

## 3. 验证结果与复现

**补丁验证**：四份补丁分别通过 `git apply --check --verbose --whitespace=error`，并在临时 Git 工作树逐份试装、回退。合计 **53 个不同路径（原有 44、新增 9），+1,220/−308**；重叠只在四语 ARB。遍历全部 **24 种应用顺序**，每次合并结果逐文件 SHA-256 相同，反向撤回后与原始字节及文件存在性完全一致。原工作树对应路径保持不变。

**组合检查**：简、繁、英、日 ARB 各 5,377 键（4,773 条非元数据消息），无重复键或缺键。静态核对设置顺序、三语使用说明、Windows 启动和就绪窗口统一使用 `Love for NAI`、四套 Android 名称及 CI 产物路径。在最小副本用 `-ListOnly` 发现下列 14 个测试文件，未执行测试。四份文档含 7 张 Mermaid 图、25 张表；已核查 651 处本地链接（含 610 处行号引用）的文件存在性、行号范围、表格列数与 PowerShell 语法。未进行图形渲染验收。

**离线复现**：解压包根目录的 `SHA256SUMS.txt` 列出九份交付物的 SHA-256。回放在导入前比对两份参考源码的 SHA-256；遇到 `Baseline changed` 先复核代码和换行，勿直接改预期。官方 Flutter 依赖来源脚本通过，244 个 hosted 包使用 `https://pub.dev`。本机 Git LFS 可用，但[内置数据库](<../assets/databases/tag_catalog.db>)目前只有 **133 字节 LFS 指针**，不是 SQLite。其声明与[锁定清单](<../assets/databases/manifest.json#L4-L13>)一致，真实库应为 **46,792,704 字节**。仅在实施副本通过 LFS 或[现有预备脚本](<../scripts/prepare_bundled_database.ps1#L31-L97>)取得并校验。

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true  # PowerShell 7.4+
node docs/lfn-offline-evidence.mjs ../love-for-nai
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/verify_flutter_sources.ps1
```

| 回放项目 | 本次结果 | 不能据此推断 |
|---|---|---|
| Node 24.16.0 调用参考端 TS | 1,445 种布局、36,654 个块通过覆盖、边界、坐标与金样校验；256 组 RGBA 严格清理符合预期。 | Dart 等价性、服务端签名有效性、真实图像无缝程度。 |
| SQLite 3.53.0 内存库运行专项 SQL | 100,000 行、同时间戳、软删、重叠根、60 行翻页；A/B/C 为 96,775 / 32,258 / 0，逐项一致，使用覆盖索引与主键，无临时排序树。 | 实际磁盘 IO、迁移可靠性、冷启收益或百倍提速。 |

**未执行**：本机 PATH 未发现 Flutter / Dart，缺项目包配置，故尚未运行本地化生成、分析、Flutter 测试、截图、性能实测、三平台构建、真实签名、在线任务或 GitHub Actions。脚本回放和补丁适用性检查不替代这些验收。

### 应用、生成、测试与回退

在**可丢弃的完整 Launcher 副本**运行，先备份基线，保留现有未跟踪文件。当前没有可依赖的初始提交，不用 `reset --hard` 或清理整个仓库。第一段只检查；根据所选差异调整数组。

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$patches = @(
  'docs/agent-model-settings-order.patch',
  'docs/lfn-image-workflows-foundation.patch',
  'docs/lfn-official-brand.patch',
  'docs/lfn-release-matrix.patch'
)
foreach ($p in $patches) {
  git apply --check --verbose --whitespace=error $p
  git apply --stat $p
}
```

只在实施副本继续。按[项目工具要求](<../AGENTS.md#L41-L57>)准备 Flutter 3.47.5、Git LFS 和平台工具。以下数据库预备命令会在必要时访问锁定的数据发行源。

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
foreach ($p in $patches) {
  git apply --check --whitespace=error $p
  git apply --whitespace=error $p
}
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/prepare_bundled_database.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/verify_flutter_sources.ps1
flutter pub get --enforce-lockfile
flutter gen-l10n
# 生成输入变更或生成文件缺失时：dart run build_runner build --delete-conflicting-outputs
$paths = @('lib/core/lfn/active_model_catalog.dart','lib/core/lfn/signed_artifact.dart',
  'lib/core/lfn/tile_layout_v2.dart','lib/presentation/screens/settings/sections/agent_settings_section.dart',
  'lib/presentation/screens/generation/widgets/generation_param_sections.dart',
  'lib/presentation/widgets/common/image_output_actions.dart') -join ','
$tests = @('test/core/lfn/active_model_catalog_test.dart','test/core/lfn/signed_artifact_test.dart',
  'test/core/lfn/tile_layout_v2_test.dart','test/presentation/lfn/bound_model_section_test.dart',
  'test/presentation/lfn/image_output_actions_test.dart',
  'test/presentation/screens/settings/agent_settings_section_test.dart',
  'test/presentation/screens/settings/settings_screen_test.dart',
  'test/l10n/traditional_chinese_localizations_test.dart',
  'test/presentation/screens/settings/sections/about_settings_section_test.dart',
  'test/presentation/screens/splash/splash_screen_responsive_test.dart',
  'test/presentation/widgets/common/desktop_window_frame_test.dart',
  'test/windows_runner_single_instance_test.dart',
  'test/windows/runner/window_frame_contract_test.dart',
  'test/windows/runner/task_runner_window_lookup_contract_test.dart') -join ','
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/test_affected.ps1 -Path $paths -Include $tests
flutter analyze
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/run_flutter_tests.ps1
```

局部默认 120 秒、全量最多 600 秒，见[测试规范](<../AGENTS.md#L156-L162>)。检查生成的 `detail_exportCleanCopy`、`detail_publishLfn` 及品牌介绍 getter，复核生成差异。若单独试用补丁，仅选已存在的对应测试。

**反向检查只针对刚应用且尚未生成、未继续编辑的副本**。已生成、取库或二次编辑后，优先丢弃实施副本并从备份重建；反向应用不是数据库或 Release 回滚。发布后的回退按[模块回退点](<LFN-Launcher-integration-review.md#L241-L252>)逐项关闭入口，保留签件、历史和已受理任务的恢复能力。

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
for ($i = $patches.Count - 1; $i -ge 0; $i--) {
  git apply --check -R $patches[$i]
  git apply -R $patches[$i]
}
```

## 4. 发布决策单

[参考工作流](<../../Aaalice_NAI_Launcher/.github/workflows/release.yml#L555-L564>)构建单个通用 APK；[Launcher 当前工作流](<../.github/workflows/release.yml#L548-L638>)已拆三 ABI。发布补丁的价值是统一品牌、固定输入并核对产物，不是从零引入六包构建。当前工作流仍未跟踪，只有纳入经审阅的版本并在正式仓库启用 Actions 后才会运行。

- **触发**：推送合法 `v*` 标签，或默认分支手动输入已存在的 `tag`。例如 `4.4.1+48` 对应 `v4.4.1`；文件名的 `<version>` 保留 `+48`。标签锁定完整提交，发布前再次检查未移动。具体配置、环境闸门及失败演练见[发布说明](<LFN-release-engineering.md>)。
- **发布审批**：预建受保护的 `lfn-release` 环境。仅 `publish` 持有写权限，发布前要求环境变量 `LFN_RELEASE_READY=true`；默认关闭，禁止在组织或仓库层设置同名变量。未放行仍可能构建、签名和保存 Actions artifacts，但不会创建 Release。预先限制标签、签名权限和可信 runner。桌面 OAuth 仅用可公开的客户端登记值。见[逐项配置](<LFN-release-engineering.md#L38-L47>)和[离线演练](<LFN-release-engineering.md#L63-L73>)。
- **Android 版本**：[Gradle 配置](<../android/app/build.gradle#L35-L40>)读取 Flutter 版本。[Flutter 3.47.5 插件](<https://raw.githubusercontent.com/flutter/flutter/3.47.5/packages/flutter_tools/gradle/src/main/kotlin/FlutterPlugin.kt>)拆包默认可能叠加 ABI 偏移；保留[关闭该偏移的属性](<https://raw.githubusercontent.com/flutter/flutter/3.47.5/packages/flutter_tools/gradle/src/main/kotlin/FlutterPluginUtils.kt>) `force-version-code-ignoring-abi=true`，并从每份 APK 实读版本、ABI 和证书。历史包如有偏移，先核实升级版本单调递增。
- **分发身份**：[应用更新默认仓库](<../lib/core/services/update_check_service.dart#L218-L221>)及[调用](<../lib/core/services/update_check_service.dart#L318-L329>)已指向 `fuilyha56-wq/L.F.Novel.launcher`；正式分发前核实该仓库部署及更新清单。数据库与共现数据的独立来源另行管理，不全局替换。核对 Windows 安装身份、macOS Bundle ID、Android 包名与签名沿用或隔离策略。

| 平台 | 应验收的安装包（顺序不代表 GitHub 页面排序） |
|---|---|
| Windows x64 | `LFN_Windows_x64_<version>_Portable.zip`、`LFN_Windows_x64_<version>_Setup.exe` |
| macOS | `LFN_macOS_<version>_Portable.zip`，包内 `Love for NAI.app` |
| Android | 首选 `LFN_Android_<version>_arm64-v8a.apk`，另有 `LFN_Android_<version>_armeabi-v7a.apk`、`LFN_Android_<version>_x86_64.apk` |

仅另附更新器所需的 `release_manifest.json`（含各包大小、SHA-256 及更新说明）；页面正文和校验文本不作为附件上传。Windows 允许未配置证书的构建，macOS 当前为 ad-hoc 签名，均不代表受信任的公开发行；Android 必须以正式密钥逐包核验。只有安装、升级、原数据保护、来源更新及上述业务门槛均达标后，才把对应功能标为已发布。
