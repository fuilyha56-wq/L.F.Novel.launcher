# LFN（Love for NAI）官方启动器｜影像、性能、分块超分与创作社区

**结论**：先解决原件身份和交付验证，再开放写操作。大图库真正要从首屏移走的是全树枚举和重复读取，不是已经按需构建的网格。Agent 多图要分开修复主线程工作和缩略图质量。分块超分由服务端执行、客户端观察；页面与 Agent 不各写一套任务引擎。

配套：[账号、服务、画廊、多预设水印及设置](<LFN-Launcher-integration-review.md>) · [影像基础补丁](<lfn-image-workflows-foundation.patch>) · [设置顺序补丁](<agent-model-settings-order.patch>)。行号针对检查时的工作树；参考仓与 Launcher 放在同一父目录。文中 **现状** 为源码证据，**接线** 为待实施变更，**补丁** 仅指链接的差异文件。没有直接应用到产品工程。图中新类型是设计名；示例中的端口由后续业务层实现。

| 问题 | 首批可独立审查的差异 | 尚需接线或实测 |
|---|---|---|
| 官方水印、创建无元数据副本 | [原件准入和回读](<lfn-image-workflows-foundation.patch#L73-L155>)、[四语文案](<lfn-image-workflows-foundation.patch#L273-L324>)、[两个详情面的菜单](<lfn-image-workflows-foundation.patch#L628-L876>) | 可信验签适配器、受控文件出口、清理和投稿服务 |
| 大量历史和本地图库 | [迁移目录判空提前结束](<lfn-image-workflows-foundation.patch#L255-L272>) | 分页索引、首批恢复、后台一致性、设备基线 |
| 多图卡顿和模糊 | [读一次、限定解码、保持完整取景](<lfn-image-workflows-foundation.patch#L325-L445>) | 批量输入、异步编码、帧归因、缩略图升级和滚动锚点 |
| 纯模型选择 | [作用域目录](<lfn-image-workflows-foundation.patch#L1-L72>)、[可绑定的原生 ModelSection](<lfn-image-workflows-foundation.patch#L446-L627>) | 账号绑定与实际能力、三个选择器、所有提交口二次校验 |
| 分块超分 | [V2 常量空间规划器](<lfn-image-workflows-foundation.patch#L156-L254>) | 更多独立页、上传与恢复、原生工具、计费及超大原件验签 |
| 社区 | 菜单回调及[顺序测试](<lfn-image-workflows-foundation.patch#L1159>) | 投稿表单、现有画廊的活动榜、独立工作台与指标 |

## 1. 官方原件交付：把文件身份贯穿始终

### 1.1 为什么保留像素还不够

[生成](<../../love-for-nai/src/lib/image-generation.ts#L260-L275>)、[操作](<../../love-for-nai/src/lib/image-operation.ts#L464-L480>)和[响应处理](<../../love-for-nai/src/lib/image-response-watermark.ts#L55-L127>)有服务端签名路径。检查的是**每一张实际返回的文件**，不是通道名或 HTTP 200。[容器识别](<../../love-for-nai/src/lib/image-watermark-container.ts#L1-L24>)与[封装](<../../love-for-nai/src/lib/image-watermark-container.ts#L111-L145>)使用 `LFN-Watermark\0`，承载于 PNG tEXt、JPEG APP15、WebP LFNW。它是来源证明，未必是可见角标。[验签](<../../love-for-nai/src/lib/image-watermark.ts#L300-L316>)和[重签](<../../love-for-nai/src/lib/image-watermark.ts#L341-L405>)覆盖移除官方载荷后的 `container.unsigned`；改普通文本块、重新压缩、裁切或复制旧载荷都可能使哈希失效。保留文件扩展名也没有证明力。

```mermaid
flowchart TD
  IN[生成 / 队列 / 任务 / 历史 / 画廊] --> PART[按账号和响应项隔离的私有暂存]
  PART --> V{格式、长度、签名、用途、归属均通过?}
  V -- 否或未知 --> Q[隔离待核；无展示、导出、投稿或成功回执]
  V -- 是 --> A[不可变原件句柄 + 全文件 SHA256 + 保护信息]
  A --> P[只读完整预览 + 独立用户叠层]
  A --> H[历史、收藏和资源引用；不重编码]
  A --> B[原样复制至未公开目标]
  A --> C[需要去参或变换时：可信服务端派生]
  C --> PART
  B --> K{读回逐字节一致且会话仍有效?}
  K -- 是 --> D[原子提交、登记、确认交付]
  K -- 否 --> Q
```

**双重校验**：服务端验签回答“是否是真正签过的文件”；Launcher 对整个已签文件计算 SHA-256 和长度，回答“从接收到交付有没有改变”。两种摘要对象不同，不直接比较彼此。原件保存时保留其 MIME、原始字节和独立侧车；侧车保存 `artifactId / ownerScope / kind / sha256 / length / mime / sourceRef / verificationVersion`，不是签名的替代品。账号世代用于当前租约；重启后按持久账号归属重新绑定并复核，不把旧世代直接采信。

- [公共验证 POST /api/images/verify-watermark](<../../love-for-nai/src/app/api/images/verify-watermark/route.ts#L17-L49>)：按实际 MIME 上传二进制 PNG/JPEG/WebP，≤25 MiB，要求 `valid == true && shaMatch == true`。公共返回不含完整归属、父图摘要或可见标记坐标。验证需回传图像，明确告知并只发到当前可信签发站；离线、未同意、错域、超限或结论不明确则隔离。不得把外部文件静默交给第三方站点。
- [SignedArtifact](<lfn-image-workflows-foundation.patch#L79-L155>) 的 `VerifiedTransfer` 由可信适配器在**上传进行时**记录同一流的摘要和长度，并绑定请求、用途和会话；这不是服务端 JSON 字段。`admit` 核私有暂存，`checkCopy` 核未公开目标。示例回调可构造，生产必须收口到仓库内部，测试用假结论不进入业务。账号切换与最终提交共用短互斥，持有独占文件租约，避免验证后换文件。
- **明确发布阻塞**：>25 MiB（尤其分块结果）、要求原生成归属的派生、可见标记的保护区域，目前通用返回证据不足。需要站方给出绑定实际文件摘要、签发者、父子关系、用途及保护范围的可验回执，或等价验证能力。没有证明就不开放相应输出；预估必然超限的付费路径应在付款前阻断。`X-LFN-Watermark: embedded`、完整 IEND、文件名或本地图标单独均不足。
- **展示**：已验原件默认 `BoxFit.contain`，全框等比，背景、圆角、选框、排名、按钮和标志在图像矩形外；不把圆角裁到四角像素。未知可见标记位置时保护全部像素，用户叠层仅在框外或预览旁展示。缩放仅改变视口，提供一键完整取景，不把视口截图当导出。未验缩略图只允许作有明确来源区分的导航占位，严格原件模式使用占位骨架直至验真；不能把 WebP 缩略图当成官方原件。

### 1.2 Launcher 的实际截断点与补丁落点

| 证据 | 接线要求 |
|---|---|
| [解包及本地 composeImage](<../lib/data/datasources/remote/nai_generation_response_processor.dart#L134-L177>)、[后处理](<../lib/data/datasources/remote/nai_generation_response_processor.dart#L260-L311>)；[协调器](<../lib/presentation/providers/generation/image_generation_coordinator.dart#L228-L280>)与[结果替换](<../lib/presentation/providers/generation/image_generation_coordinator.dart#L405-L440>) | 在任何合成前分流；已签结果按项返回 `ArtifactRef`。不把修补、蒙版、色彩处理或批量后处理结果替换进原件数组。处理请求由服务端给出最终签件，否则只保留源。 |
| [命令](<../lib/presentation/providers/generation/generation_command.dart#L121-L141>)、[单图](<../lib/presentation/providers/image_generation_provider.dart#L732-L769>)、[保存](<../lib/presentation/providers/image_generation_provider.dart#L989-L1014>)、[生成服务](<../lib/presentation/providers/generation/image_generation_service.dart#L194-L213>)、[批量](<../lib/presentation/providers/generation/batch_generation_notifier.dart#L169-L179>) | 从通道路由时携带不可降级的 `artifactPolicy`，不可由偏好、工具参数或旧的默认 false 清空。批次每项保留 `jobId / outputIndex / artifactId`，失败项不冒充成功。 |
| [结果生命周期](<../lib/presentation/providers/generation/generation_result_lifecycle_service.dart#L126-L161>)、[历史序列化](<../lib/presentation/services/generation_history_storage_service.dart#L227-L270>)、[页面保存](<../lib/presentation/screens/generation/services/generation_save_service.dart#L51-L99>)、[结果另存](<../lib/presentation/screens/generation/services/generation_result_saver.dart#L33-L49>) | 签件强制 `embedNaiMetadata:false`、`preserveOriginalBytesOnSave:true`。参数放侧车；历史改存引用，先持久化文件再提交索引，崩溃时按摘要对账。布尔值只是兼容标志，不取代句柄。 |
| [本地详情](<../lib/presentation/widgets/common/image_detail/image_detail_data.dart#L174-L187>)、[文件重开](<../lib/presentation/widgets/common/image_detail/file_image_detail_data.dart#L212>)及[通用 PNG 假设](<../lib/core/utils/image_save_utils.dart#L448-L489>)、[重写路径](<../lib/core/utils/image_save_utils.dart#L548-L618>) | 经路径重开也恢复来源；丢侧车或检测到官方载体时先复验，避免降级到普通 PNG。不得通过改后缀转换类型、回写元数据、带 EXIF 另存或解码后分享。 |
| [文件导出](<../lib/core/services/file_export_service.dart#L86-L121>)、[相册接口](<../lib/core/services/android_media_store_service.dart#L49-L62>)、[Android 写入](<../android/app/src/main/kotlin/com/aaalice/nai_launcher/AndroidFileExportChannel.kt#L267-L316>) | 复用 `saveFileFromPath` / `saveImageFromPath` 的选择与命名，增加原子提交扩展：桌面同卷独占临时文件→读回→防覆盖提交；Android MediaStore 在清除 `IS_PENDING` 前读回，失败删暂存。SAF 提供方若无法保证未公开和读回则不开放该签件出口。 |
| [详情分享](<../lib/presentation/widgets/common/image_detail/image_detail_viewer.dart#L1012-L1079>)、[图像拖放](<../lib/presentation/utils/card_image_drag_factory.dart#L66>)、[资源拖放](<../lib/presentation/utils/card_resource_drag_factory.dart#L135>)、[水印编辑器](<../lib/presentation/screens/watermark/watermark_editor_screen.dart#L529>)、[工具超分](<../lib/presentation/agent_chat/services/image_upscale_service.dart#L152>) | 复制、拖放、桥接、Krita、马赛克与工具导出走同一策略。仅承诺可控交付边界；只有剪贴板位图或会二次转码的渠道停用，改用可核验的完整文件交付。隐私开关要求去参时，禁止退回带参数的原件。 |

[编辑器导出](<../../love-for-nai/src/app/api/images/editor-export/route.ts#L15-L66>)是登录态、≤128 MiB、`X-LFN-Export-Source: editor` 的编辑结果签发，标签 `lfn-image-editor` 不等于原始生成归属。多预设水印保留[主报告 §5](<LFN-Launcher-integration-review.md>)中的版本化图层、资源引用、撤销和迁移；LFN 原件只保存叠层描述，禁止本地压平后直接交付。图像变换若还须保护可见标记，必须另有位置/变换规则和后验验证；只给新文件签名不够。

## 2. 创建无元数据副本：去生成信息，保留官方来源

**入口顺序**：`复制图像 → 创建无元数据副本 → 上传到 LFN 画廊`。三个动作都绑定菜单打开时的同一媒体，投稿不自动使用去参副本。原生菜单接线与投稿条件见 §7。副本文案明确“移除生成参数、EXIF、隐藏参数；保留 LFN 官方来源证明”，因此不是删除全部容器记录。

| 步骤 | 当前合同与实现 |
|---|---|
| 获取 | [桌面](<../../love-for-nai/src/app/image-download-menu.tsx#L158-L222>)、[移动](<../../love-for-nai/src/mobile/image-download-menu.tsx#L88-L153>)、[请求](<../../love-for-nai/src/lib/client-image-export.ts#L9-L42>)只是契约依据。Launcher 绑定当前已验原件或明确选择的普通原图，检查真实格式、像素与账户。受限作品无原件权限则不下载。 |
| 清理 | 站内会话 `POST /api/images/metadata-strip`，原始二进制非 multipart，PNG/JPEG/WebP，≤32 MiB 且 ≤16,777,216 像素；[服务端](<../../love-for-nai/src/app/api/images/metadata-strip/route.ts#L22-L59>)可按本人历史摘要找签发源，严格模式 `eraseAllPixelData:true`。未签输入可能获新 `lfn-metadata-export`，不得标作最初生成证明。 |
| 像素 | [处理管线](<../../love-for-nai/src/lib/image-processing.ts#L17-L50>)先取原始方向 sRGB 数据，[隐写](<../../love-for-nai/src/lib/nai-stealth-metadata.ts#L1-L42>)含按列的 `stealth_pnginfo/comp` 与 `stealth_rgbinfo/comp`。严格模式遍历全部像素，RGB 各 `& 0xfe`，存在 alpha 则 `\| 1`；再复现 EXIF 2–8 方向，移除一般文本、EXIF/XMP 等，PNG 压缩 9，JPEG/WebP 质量 95。后两者有损，不按编码后每个低位相等验收。 |
| 续签及保存 | 对签件先验原签，再[续签](<../../love-for-nai/src/lib/image-watermark.ts#L354-L372>)保留归属、`sourceSha256` 与 `metadataStripped:true`。核 MIME、`X-LFN-Image-Metadata:stripped`、`X-LFN-Watermark:embedded`、完整性和 §1 证明；对去参结果独立验签。以 `原名.clean.实际扩展名` 防重名保存，禁止覆盖源文件；普通元数据扫描排除官方载荷。 |
| 大图与失败 | 分块归档从 [result](<../../love-for-nai/src/app/api/images/tiled-upscale/result/route.ts#L93-L123>) 增加 `cleanMetadata=1` 走[条带管线](<../../love-for-nai/src/lib/image-tile-upscale-result.ts#L218-L245>)。不分片调用普通清理再拼接。401 回账号管理，413/415 解释限制，422 终止，429 遵守 `Retry-After`（当前 2 秒）并可取消。取消只清暂存，失败无原件回退。 |

现有[分享清理](<../lib/core/utils/image_share_sanitizer.dart#L537-L597>)、[PNG 路径](<../lib/core/utils/image_share_sanitizer.dart#L756-L797>)与[本地编解码](<../packages/nai_png_codec/src/nai_png_codec.c#L49-L109>)并非上述官方链，不能拿只清 alpha 或删文本块的逻辑代替。非 LFN 本地模式可独立扩充 RGB/alpha 与[方向处理](<../lib/core/utils/exif_orientation.dart#L9-L52>)，保留离线特性，明确普通文件与官方派生的差异。任何来源不明但疑似签件的文件先进入 §1。

## 3. 大图库与历史启动：用可交互时间替代“扫描完成时间”

### 3.1 分离四条关键路径

| 实际路径 | 根因和变更 |
|---|---|
| [main](<../lib/main.dart#L561-L653>) → [首屏引导](<../lib/presentation/screens/splash/app_bootstrap.dart#L76-L175>) → [预热](<../lib/presentation/providers/warmup_provider.dart#L182-L252>) → [调度](<../lib/core/services/warmup_task_scheduler.dart#L211-L236>) | `Duration.zero` 在此不是超时兜底。区分 `runApp` 前、窗口可见、首帧、可响应导航。只保留必要配置和数据迁移互斥；非必要任务按惰性工厂延后，不能把已开始运行的 Future 塞入空闲队列。移动端既有图片缓存约 64 MiB，盲目放大不能解 IO 阻塞。 |
| [初始化](<../lib/presentation/providers/startup_initialization_provider.dart#L160-L280>)、[认证](<../lib/data/services/auth_provider.dart#L337-L420>)、[重登](<../lib/data/services/auth_provider.dart#L426-L535>)、[连接池](<../lib/core/database/connection_pool.dart#L50-L92>)、[持有者](<../lib/core/database/connection_pool_holder.dart#L162-L203>) | LazyBox 不等于首次消费免费。现有大范围等待、网络校验约 5 秒及重试、桌面 20/移动 4 条连接串行 WAL 与探活分别埋点。先只读外壳，认证未完成禁付费和私有数据；数据库先保证迁移和单写者，再比较初始 2–4 条与按需增长。迁移新目录只需判断非空，[原实作](<../lib/core/services/data_migration_service.dart#L125-L132>)用列表，补丁改流式 `isEmpty`。 |
| [历史存储](<../lib/presentation/services/generation_history_storage_service.dart#L42-L131>) → [ImageGeneration](<../lib/presentation/providers/image_generation_provider.dart#L201-L251>) → [恢复等待](<../lib/presentation/providers/image_generation_provider.dart#L429-L439>) | `order.take(50)` 顺序读编码原件，并非首帧解码 50 次。[列表](<../lib/presentation/screens/generation/widgets/history_panel/history_panel_list.dart#L114-L140>)已有 builder。改为轻量清单、首个有效项优先、首批 4–8 项，原件点击才取。去重、坏条目跳过和删除墓碑与新增生成共用修订号；禁止后台回填覆盖刚生成或删除的项。 |
| [图库入口](<../lib/presentation/providers/local_gallery_provider.dart#L259-L318>) → [服务](<../lib/data/services/gallery/local_gallery_service_impl.dart#L86-L112>) → [扫描协调](<../lib/data/services/gallery/gallery_scan_coordinator.dart#L68-L78>) → [查询](<../lib/data/services/gallery/local_gallery_query.dart#L56-L79>) → [目录仓库](<../lib/data/services/gallery/local_gallery_repository.dart#L23-L135>) | 即使 `refresh(scan:false)` 仍可能由查询走递归、32 并发 stat、全排序、丢弃后再读属性。分页前已付全量 IO 和 O(N log N) 排序；这条链按实际访问/监听触发，不断言每次冷启动都进入。[SQL OFFSET](<../lib/core/database/datasources/gallery_image_repository.dart#L399-L458>)不是这条主路径，单改 LIMIT 没用。 |

另查[分类库](<../lib/data/repositories/gallery_category_repository.dart#L569-L625>)重复遍历、[过滤](<../lib/data/services/gallery/gallery_filter_service.dart#L505-L546>)和[分组](<../lib/presentation/providers/local_gallery_provider.dart#L1032-L1055>)全量物化。[历史收藏](<../lib/presentation/screens/generation/widgets/history_panel.dart#L433-L479>)经[Provider](<../lib/presentation/providers/local_gallery_provider.dart#L1189-L1197>)到[线性查找](<../lib/data/services/gallery/local_gallery_query.dart#L82-L89>)，改按当前页路径批量查[数据源](<../lib/core/database/datasources/gallery_data_source.dart#L133-L248>)；收藏不局限已加载页。保留[网格虚拟化](<../lib/presentation/widgets/gallery/gallery_grid.dart#L111-L143>)和[已有缩略图缓存](<../lib/core/cache/local_gallery_thumbnail_provider.dart#L67-L155>)。

### 3.2 索引接线与一致性

```mermaid
flowchart LR
  OS[进程启动] --> CORE[必要配置和迁移互斥] --> UI[可响应导航]
  UI --> H[历史清单及首个有效结果]
  UI --> R{当前根索引就绪?}
  R -- 是 --> SEEK[稳定游标首屏]
  R -- 否 --> PARTIAL[部分结果和建库状态]
  UI --> GATE[交互空闲闸门]
  GATE --> SCAN[单根单航次增量扫描]
  SCAN --> TX[短事务批量更新成员与记录]
  TX --> SEEK
  TX --> META[限并发元数据 / 缩略图]
```

[表结构](<../lib/core/database/datasources/gallery_schema.dart#L43-L118>)只有唯一 `file_path`，没有根目录成员关系。新增[表常量及维护列表](<../lib/core/database/datasources/gallery_tables.dart#L1-L27>)、版本迁移和可恢复回填。一个文件可以属于多个重叠根；不要使用裸路径 `LIKE 'prefix%'`。以下是已离线检查的 SQL 核心，首屏须生成**不含游标谓词**的另一条语句，不用 `? IS NULL OR ...`。

```sql
CREATE TABLE IF NOT EXISTS gallery_root_entries (
  root_key TEXT NOT NULL,
  image_id INTEGER NOT NULL REFERENCES gallery_images(id) ON DELETE CASCADE,
  modified_at INTEGER NOT NULL,
  PRIMARY KEY(root_key, image_id)
);
CREATE INDEX IF NOT EXISTS gallery_seek
  ON gallery_root_entries(root_key, modified_at DESC, image_id DESC);
SELECT i.id, e.modified_at, i.file_path
FROM gallery_root_entries AS e JOIN gallery_images AS i ON i.id=e.image_id
WHERE e.root_key=? AND i.is_deleted=0
  AND (e.modified_at, e.image_id)<(?,?)
ORDER BY e.modified_at DESC, e.image_id DESC LIMIT ?;
```

1. `root_key` 由规范目录、卷/权限范围和扫描规则版本构成；使用宿主路径语义，避免统一小写损伤区分大小写的卷。另存 `state/buildEpoch/lastComplete`；未就绪不把空页当空图库。已就绪首屏只读 SQLite，目录复核不阻塞滚动。
2. [扫描](<../lib/data/services/gallery/gallery_stream_scanner.dart#L387-L449>)复用同一次 stat，按路径 upsert 原表，文件修改同步更新所有根成员时间；移动、软删、恢复和重建共享同一[短事务](<../lib/core/database/single_message_transaction.dart#L10-L35>)。检查每连接外键开关；关闭时显式删成员。按根记录本轮 seen，只有成功完整遍历才移除缺失成员，权限失败、盘脱机、取消或 epoch 改变不执行推断删除。无其他根或保留引用后才作全局清理。
3. 路径、收藏、Tag 与时间条件在 `LIMIT` 前推入 SQL；其他排序提供相应稳定二元游标及索引，计数/分类异步聚合。游标包含根、排序、过滤签名与版本；分页中有改动则标记有更新、去重，按可见 ID 重新定位，避免突然跳顶。首页、全量扫描和元数据就绪各自计时。
4. [InteractiveWorkGate](<../lib/core/services/interactive_work_gate.dart#L61-L126>) 只在 `runWhenIdle(action: ...)` 内创建后台工作；按根去重，分批让出 IO，用户提交、IME 与滚动优先。[元数据 worker](<../lib/data/services/metadata/metadata_worker_pool.dart#L13-L26>)与缩略图共享预算，不为每页启动新池。迁移失败回退显式手动扫描，不在启动路径偷偷恢复全量遍历。

**百倍目标**：分别记录 `process→firstFrame / windowVisible / firstAcceptedInput / firstHistory / firstGalleryPage / scanComplete`。同设备、相同根与排序、同冷热状态、同 Profile/Release 模式，0/1k/10k/100k 图 × 0/50 历史，首次建库/已建库、在线/慢网/离线，至少 20 次，报告中位数、P95、CPU、RSS 峰值、GC、stat 次数、SQL 计划和读取字节。建议已建库冷启交互中位数 ≤2 秒、P95 ≤3 秒，首屏 IO 随页长而非文件数增长；首次建库允许渐进呈现。只有同一指标的 `旧耗时 / 新耗时 ≥100` 才称该指标百倍；首屏与完整扫描不得混比。当前没有设备耗时结果。

## 4. Agent 多图：把焦点、发送、滚动和画质拆成四个实验

### 4.1 主线程与序列化

[拾取协调器](<../lib/presentation/agent_chat/widgets/agent_chat_panel_coordinator.dart#L141-L255>) 使用 `withData:true`，多图逐张通知，末尾才统一请求焦点。不是每张都 `requestFocus`。检查[单图 20 MiB 规则](<../lib/presentation/agent_chat/services/agent_chat_inline_image_policy.dart#L7-L31>)、[添加和移除](<../lib/presentation/agent_chat/widgets/agent_chat_panel_controller.dart#L194-L220>)、[输入控制](<../lib/presentation/agent_chat/widgets/agent_chat_input_controller.dart#L23-L27>)、[整面板监听](<../lib/presentation/agent_chat/widgets/agent_chat_panel.dart#L73-L180>)和[草稿](<../lib/presentation/agent_chat/services/agent_chat_draft_controller.dart#L113-L139>)。输入法改变布局、重复分配和图片解码叠在同一帧，具体占比需 Profile 取样。

- 新增 `addPendingImages(batch, capturedRevision)`：先按路径/流做单图及总量预算，限并发探测尺寸和格式，按原选择顺序汇总；将 `[imageN]` 一次插入光标选区，保持 composing、分隔符与撤销语义，合并计数/草稿通知；只有仍停留在原会话且没有新焦点目标时请求一次焦点。失败逐项列原因，取消不清草稿。避免每次 builder 反复取 `List.unmodifiable`，本补丁先在[附件条](<../lib/presentation/agent_chat/widgets/agent_chat_composer.dart#L824-L856>)读一次。
- [正文构造](<../lib/presentation/agent_chat/widgets/agent_chat_panel_controller.dart#L266-L311>)每遇同一图片 token 都可能同步 `base64Encode`，还会在结尾补上未引用的图。先冻结 `(session,epoch,draftRevision,text,attachments)`，锁一次发送，按唯一附件准备，再复用结果恢复 token 的顺序、重复次数和未引用项；错号保持原文本。`onAccepted` 后才清同一 revision，编码失败、取消或新编辑保留用户内容。

```dart
// 待接入发送准备阶段。顶层回调只收可发送的数据，不捕获 WidgetRef 或控制器。
List<String> encodeChatImages(List<Uint8List> data) =>
    data.map(base64Encode).toList(growable: false);

Future<List<String>> encodeBatch(List<Uint8List> uniqueImages) =>
    ComputeGate().runCompute(encodeChatImages, uniqueImages,
        debugLabel: 'agent-chat-encode');
```

[ComputeGate](<../lib/core/utils/isolate_pool.dart#L39-L79>)限制并发但不是常驻池；批次按字节而不是按张数限制。base64 体积约 4/3，再叠加原图、JSON、isolate 拷贝与解码缓存；大图使用有界批次/可转移数据，超时后旧计算也可能仍运行。不要同时持有全部预览、原图副本与整段 JSON。

[协议](<../lib/presentation/prompt_assistant/models/agent_protocol.dart#L180-L196>)与[通用图片源](<../lib/core/agent/llm_types.dart#L79-L102>)之后再检查 [Chat Completions](<../lib/presentation/prompt_assistant/services/provider_adapters/openai_chat_completions_adapter.dart#L406-L460>)、[Responses](<../lib/presentation/prompt_assistant/services/provider_adapters/openai_responses_adapter.dart#L301-L316>)、[Anthropic](<../lib/presentation/prompt_assistant/services/provider_adapters/anthropic_messages_adapter.dart#L295-L308>)、[Gemini](<../lib/presentation/prompt_assistant/services/provider_adapters/gemini_generate_content_adapter.dart#L326-L333>)是否又 decode→encode；已校验的 base64 按适配器协议直接复用。测[会话提交](<../lib/presentation/agent_chat/services/agent_chat_session_controller.dart#L506-L529>)及[JSONL 序列化](<../lib/core/agent/harness/session/jsonl/session_jsonl_storage.dart#L665-L672>)、[落盘](<../lib/core/agent/harness/session/jsonl/session_jsonl_line_storage.dart#L54-L57>)，保留 Pi Harness 事件、消息顺序及兼容读取，不另建聊天运行时。

### 4.2 关闭滚动放大器，不破坏跟随

[历史窗口](<../lib/presentation/agent_chat/widgets/agent_chat_history.dart#L58-L125>)是反向 SliverList，初始 6 回合、每次 +8。[宽度稳定](<../lib/presentation/agent_chat/widgets/agent_chat_history.dart#L177-L204>)或回合/历史/会话变化可触发[临时全窗口测量](<../lib/presentation/agent_chat/widgets/agent_chat_history.dart#L319-L429>)，预取从 900 放大到 100000 逻辑像素；仅键盘高度变动不等于该路径必触发。测量时若每个子项同步还原图片会把隐藏成本集中到新帧。

接线：分离输入、附件、历史、流式末条和按钮的 `select`/局部监听；固定尺寸占位，测量帧只量布局，图片进入可视区域及有限预取带后再解码。缓存高度键含会话、消息修订、可用宽度与字体尺度；宽度稳定再测。只给独立高成本静态媒体加 `RepaintBoundary`，不对每个 token 加层。保留原滚动所有者、`initialScrollOffset`、暂停漂移补偿和[回归测试](<../test/presentation/agent_chat/widgets/agent_chat_scroll_follow_test.dart#L242-L307>)；向上阅读时以可见消息 ID + 局部偏移为锚，不通过每帧 `jumpTo` 强行跟底。

### 4.3 “第二张变小变糊”的可证伪诊断

| 假设 | 证据、验证及修复 |
|---|---|
| 按第 N 张压缩 | [消息布局](<../lib/presentation/agent_chat/widgets/agent_chat_messages.dart#L435-L519>)同一 Wrap、间距 6；[消息图](<../lib/presentation/agent_chat/widgets/agent_chat_messages.dart#L712-L765>)与[尺寸](<../lib/presentation/agent_chat/widgets/agent_chat_panel_controller.dart#L376-L407>)按 `min(200/w,180/h)` 及父宽等比约束。尺寸读失败 160×120，URL 180×140；[Android 拾取](<../lib/core/platform/image_file_picker.dart#L3-L15>)未开启自动压缩。暂未发现按序号降低质量。对同文件 A/A/A、A/B/C、C/B/A 记录匿名摘要、EXIF 正向尺寸、实际布局、源类型、解码像素，先分辨是跟位置还是跟资源走。 |
| 小控件也整图解码 | [待发附件](<../lib/presentation/agent_chat/widgets/agent_chat_resource_widgets.dart#L85-L106>)仅 42/34dp；4096² RGBA 单图 64 MiB。本补丁复用 [DecodedMemoryImage](<../lib/presentation/widgets/common/decoded_memory_image.dart#L41-L127>)与 [BoxFitResizeImage](<../lib/core/cache/box_fit_resize_image.dart#L62-L127>)，按最终约束 × DPR 向上分桶，单边上限 4096，不放大低分源。200dp、DPR=3 需求至少 600px，向上分桶可能为 640；不增加气泡尺寸。按数据标识刷新，`contain`、中等过滤、关闭旧帧残留、卸载驱逐临时项。 |
| 展示数据先天不足 | [工具读图契约](<../lib/presentation/agent_chat/services/generation_image_read_contract.dart#L42-L91>)和[缩略图生成](<../lib/core/utils/display_thumbnail_utils.dart#L10-L69>)可给 256px JPEG q78；[资源预览](<../lib/presentation/agent_chat/widgets/agent_chat_tool_resource_preview.dart#L76-L172>)有缩略图就可能不再取高分图。用内置图先占位；计算源是否覆盖 contain 后的物理需求，不足再经授权 `resource_ref` 解析同一原件，校验 revision 后替换，同尺寸无跳变。不要扩大 256px 缩略图，也不要把原件 base64 塞回模型上下文。 |
| 一种来源压掉其他图片 | [媒体选择](<../lib/presentation/agent_chat/widgets/agent_chat_tool_result_media.dart#L64-L87>)对整组做优先级；存在文件会抑制其他引用。按资源 ID + 输出槽位合并等价表示，保留不同资源及显式重复引用，优先有效本地文件→受控引用→获准 URL→内联缩略图。[文件组件](<../lib/presentation/agent_chat/widgets/agent_chat_tool_result_file_image.dart#L172-L209>)与[缓存](<../lib/core/cache/local_file_image.dart#L66-L107>)的 key 带文件版本、尺寸桶和账户；不按数组下标缓存。 |

[同步解码缓存](<../lib/presentation/agent_chat/widgets/agent_chat_panel_controller.dart#L376-L390>)改为单次异步准备、合并相同 in-flight、按字节 LRU、短期失败缓存和会话清理。Widget 卸载驱逐不是强引用 Map 清理的替代品。按 1/2/4/8 张混合方向、损坏文件、重复 token、编辑/撤销、滚动时输入、切会话、DPR 1/2/3 做 Profile，分别报告 UI 与 raster 的 P50/P95/P99、超预算率、首图/末图清晰时间与 RSS 峰值。60/120Hz 帧预算分别约 16.67/8.33 ms；只有实测后才对流畅度下结论。

## 5. 模型区只选模型：账号是唯一切换入口

[切换账号 / 账号管理](<../lib/presentation/widgets/settings/account_profile_sheet.dart#L218-L239>)及其[账号项](<../lib/presentation/widgets/settings/account_profile_sheet.dart#L741-L754>)才改变平台。选择模型时不出现供应商下拉、分组、平台图标、来源开关或跨来源搜索；“管理服务商”是上下文栏之后的配置跳转，保存配置不切当前账号。没有绑定就显示空态及账号入口，不猜第一个启用服务商。

1. 账号协调器提交切换后生成 `ModelScope(accountId, origin, bindingId, operation, epoch, revision)`；绑定来自该账号对该任务的配置，不来自当前图的元数据。`available` 为本次响应中精确绑定和任务可用的变体；`supportedIds` 为客户端实现、服务端能力及账号策略的交集。只接受显式映射的 `wireId`，同一变体存在歧义时终止。缓存和请求取消沿用此键；A→B→A 也须不同 epoch。
2. [静态列表](<../lib/core/constants/api_constants.dart#L111-L200>)会把不在列表的旧模型插回；只能留给原有非绑定流程。先过滤变体，再折叠展示系列；只准 Medium 时仍发送 Medium，单档隐藏 Effort。动漫/兽系和 Effort 是模型能力而非供应商切换，[选项控件](<../lib/presentation/screens/generation/widgets/model_option_controls.dart#L14-L78>)仅在两端可用时提供相应切换。缺能力、加载失败或上次模型失效时不填旧值，`selectedId=null`，提交禁用，用户明确选择。
3. 使用[绑定构造函数](<lfn-image-workflows-foundation.patch#L446-L551>)时即使加载也传空目录；老构造函数读取主生成状态，保留兼容，但不用于账号绑定页。接入生成和分块的共用分节，回调再次核当前目录，提交前再核一次。以下是待接线片段，`currentCatalog()` 必须即时读取，而非闭包里捕获旧目录。

```dart
ModelSection.bound(binding: (
  catalog: current,
  selectedId: draft.variantId,
  options: supportedOptions, // 单档 effort=null；回调也必须核验目标变体
  select: (scope, id) {
    final active = currentCatalog();
    if (active.resolve(scope, id) != null) draft.selectExact(scope, id);
  },
));
// 在当前账户命令租约内再次检查，不能把展示组名当请求模型。
final wireId = currentCatalog().resolve(frozen.scope, frozen.variantId);
if (wireId == null) throw StateError('stale-or-unsupported-model');
```

4. [Agent 设置](<../lib/presentation/screens/settings/sections/agent_settings_section.dart#L139-L225>)去掉全供应商循环、`ModelPickerGroup`、供应商前缀与可选的 pending 旧行；内部仍以 `(providerId,model)` 标识上下文覆盖值。[聊天选择器](<../lib/presentation/agent_chat/widgets/agent_chat_model_picker.dart#L724-L781>)在列表构造前过滤，连同三个入口与 fallback 文本一起处理，弹窗中途换号取消。应用[排序补丁](<agent-model-settings-order.patch#L1-L37>)后顺序为 **更换模型 → 上下文窗口 (token) 和帮助 → 管理服务商 → 阅读设置 / 密度**；不移除管理入口。
5. [提示词助手路由数据](<../lib/presentation/screens/settings/sections/prompt_assistant_settings_section.dart#L113-L217>)只保留单绑定任务模型；删除[切来源回调](<../lib/presentation/screens/settings/sections/prompt_assistant_settings_section.dart#L242-L268>)、`providerItems/providerValue/onProviderChanged` 与[供应商下拉](<../lib/presentation/screens/settings/sections/prompt_assistant_settings_section.dart#L290-L347>)，保留思考能力配置。`providerId` 仅由绑定注入。[Agent 改参数](<../lib/presentation/agent_chat/services/generation_settings_service.dart#L121-L239>)、[提示词转移](<../lib/presentation/services/generation_prompt_transfer_service.dart#L147-L204>)、[复刻](<../lib/presentation/services/image_workflow_launcher.dart#L426>)、[元数据导入](<../lib/presentation/utils/metadata_import_coordinator.dart#L122>)、排队恢复、工具与发送器一律走同一校验，不由 UI 过滤代替业务约束。

## 6. 独立分块超分：原生页面和工具共用服务

### 6.1 导航、布局与独立草稿

不向[图生图面板](<../lib/presentation/screens/generation/widgets/img2img_panel.dart#L92-L111>)塞新模式，不覆盖[现有超分区](<../lib/presentation/screens/generation/widgets/img2img_upscale_section.dart#L100-L191>)或 [NovelAI / ComfyUI](<../lib/presentation/providers/generation/image_upscale_coordinator.dart#L64-L137>) 的 `seedVr2Tiled`。它们和 LFN 的服务器逐块图生图不是同一条链。

| 接线顺序 | 修改位置与约束 |
|---|---|
| 追加两个分支 | [AppBranch](<../lib/presentation/router/app_branch.dart#L4-L27>) 末尾按顺序追加 `tiledUpscale, creatorStudio`，保留现有 9 个索引；[路由名](<../lib/presentation/router/app_routes.dart#L4-L37>) `/tiled-upscale` 与 `/creator-studio`；[导航键](<../lib/presentation/router/app_router_config.dart#L31-L42>)和[StatefulShellBranch](<../lib/presentation/router/app_router_config.dart#L248-L258>)同序追加，各自持有 navigator key。 |
| 手机 | [四主项与更多](<../lib/presentation/router/app_branch.dart#L41-L57>)保持 4+1，[原入口](<../lib/presentation/router/mobile_shell.dart#L101-L158>)不改。更多中[队列后、读取元数据前](<../lib/presentation/router/mobile_more_panel.dart#L112-L140>)放 `mobile-more-tiled-upscale`，资料库/账号组放 `mobile-more-creator-studio`；用现有 `_MobileMoreDestination`、Badge、[先关闭再选分支](<../lib/presentation/router/mobile_more_panel.dart#L301-L308>)。 |
| 桌面 | [MainNavRail](<../lib/presentation/widgets/navigation/main_nav_rail.dart#L28-L38>)的 `_railBranches` 追加两项，[选中态](<../lib/presentation/widgets/navigation/main_nav_rail.dart#L124-L203>)比较 `branch.index == currentIndex` 而非视觉下标。短窗口可滚动。[壳](<../lib/presentation/router/app_shell.dart#L265-L300>)沿用 visited/IndexedStack；离开暂停动画、预览和工作台轮询，非取消服务端任务。 |
| 桌面两套生成排版 | 以[主屏分流](<../lib/presentation/screens/generation/generation_screen.dart#L29-L87>)和[断点](<../lib/presentation/screens/generation/generation_screen.dart#L156-L159>)为唯一选择。经典复用[桌面布局](<../lib/presentation/screens/generation/desktop_layout.dart#L168-L190>)、[左栏](<../lib/presentation/screens/generation/widgets/left_panel.dart#L41>)、[主区](<../lib/presentation/screens/generation/widgets/main_workspace.dart#L161-L178>)。Launcher 自有官网式布局复用[布局](<../lib/presentation/screens/generation/web_style_layout.dart#L152>)和[一体滚动 / 抽屉](<../lib/presentation/screens/generation/widgets/web_left_panel.dart#L210-L365>)，不是移植 LFN Web。 |
| 手机工作区 | [布局](<../lib/presentation/screens/generation/mobile_layout.dart#L92-L182>) → [壳](<../lib/presentation/screens/generation/mobile_generation_shell.dart#L30-L74>) → [工作区](<../lib/presentation/screens/generation/mobile_generation_workspace.dart#L47-L165>)，复用折叠、Offstage 保活、横屏 6:5（宽度至少 640×文本缩放且满足原宽高比/高度条件）、[90% 且 ≤520 的抽屉及返回动作](<../lib/presentation/screens/generation/mobile_generation_chrome.dart#L42-L137>)和[最大化状态](<../lib/presentation/screens/generation/mobile_generation_controller.dart#L92-L115>)。 |

**共享的是控件和布局代码，不是草稿。** 抽出 `GenerationWorkbenchSlots(source, parameters, prompt, preview, footer)` 与 `DraftPort`，主生图适配既有 notifier，分块使用 `(account, draftId)` 隔离的 `TiledDraft`。页面生命周期各自持有稳定的 `PromptInputController`、Key、正负切换通知器、焦点、滚动与折叠状态。切布局迁移同一草稿，切账号封存并失效旧回调；仅显式“从主生图复制”读一次快照，不回写。

- [参数面板](<../lib/presentation/screens/generation/widgets/parameter_panel.dart#L28-L126>)、[采样器、噪声计划、步数、CFG](<../lib/presentation/screens/generation/widgets/generation_param_sections.dart#L155-L397>)和[种子等分节](<../lib/presentation/screens/generation/widgets/generation_param_sections.dart#L402-L540>)采用 §5 相同的绑定构造方式，保留标题、行高、滑杆、数字输入、滚轮、重置及 ExpansionTile。用能力描述替代硬编码范围；输出尺寸由倍率决定，样本固定 1，不显示无效控件。
- [提示词控件](<../lib/presentation/screens/generation/widgets/prompt_input.dart#L22-L115>)即使传入 controller 仍读全局并消费 pending。把[协调器](<../lib/presentation/screens/generation/widgets/prompt_input_coordinator.dart#L36-L63>)的读取、监听、粘贴和提交命令一起改成端口；[工具栏](<../lib/presentation/screens/generation/widgets/prompt_input_toolbar.dart#L46-L78>)、[正负切换](<../lib/presentation/screens/generation/widgets/prompt_type_switch.dart#L35-L53>)、[编辑器](<../lib/presentation/screens/generation/widgets/prompt_input_editor.dart#L142-L143>)、[底栏](<../lib/presentation/screens/generation/widgets/prompt_input_footer.dart#L43-L135>)及[助手](<../lib/presentation/screens/generation/widgets/prompt_input_assistant.dart#L15-L40>)共用原件，快捷键和焦点只作用于活跃分支。
- 源图沿用[图生图选择区](<../lib/presentation/screens/generation/widgets/img2img_source_section.dart#L34-L86>)样式与[ImagePickerCard](<../lib/presentation/widgets/common/image_picker_card/image_picker_card.dart#L412-L492>)；扩展[选择器](<../lib/presentation/widgets/common/image_picker_card/_internal/picker_handler.dart#L143>)为文件/流模式，拖放和粘贴也走同一个受控入口。显示方向修正后的宽高、倍率、输出尺寸、块数、费用和整图预览。进度卡只重建进度、阶段文字与取消键，不能使编辑器丢焦。
- [分段控件](<../lib/presentation/screens/generation/widgets/generation_segmented_toggle.dart#L7-L63>)倍率 2/3/4/5/6，默认 2；[强度滑杆](<../lib/presentation/screens/generation/widgets/img2img_adjustment_section.dart#L295-L355>) 0–1、20 等分，默认 0.1。CFG 0–10，步长 0.1，默认 5；步数 1–50 默认 28，Limit ≤28，Medium 固定 14 并约束 sampler 等；默认 `k_euler_ancestral/native`，种子留空随机。`nai-v5-full` 仅在当前绑定允许时作为建议。**块尺寸 1024²、单侧上下文 0–32 是只读说明**，不伪装成可调重叠百分比。并发默认 2、范围 1–30，再按实际容量收紧，零容量禁提交。

参数对照：[桌面请求](<../../love-for-nai/src/app/image/editor/editor.tsx#L1634-L1697>)、[控件范围](<../../love-for-nai/src/app/image/editor/editor.tsx#L2190-L2218>)、[移动请求](<../../love-for-nai/src/mobile/image/editor/editor.tsx#L1501-L1672>)、[模型映射](<../../love-for-nai/src/lib/inpaint-model.ts#L23-L42>)与[请求约束](<../../love-for-nai/src/lib/image-request.ts#L98-L160>)。按普通 img2img 能力过滤，不误选 inpaint。

### 6.2 V2 几何与拼接

[实现而非旧断言](<../../love-for-nai/src/lib/image-tile-upscale.ts#L74-L174>)：在输出坐标域分割半开区间。每轴原长 `S`、倍率 `k`、目标 `L=S*k`，`p=max(min(k,S),ceil(L/1024))`。第 i 段按商余数均分，余数给前几块。`a=i*floor(L/p)+min(i,L%p)`，`c=floor(L/p)+(i<L%p?1:0)`，`b=a+c`。行优先 `row=index~/columns, col=index%columns`，只为可见块现算，不分配全图 tile 数组。

```text
spare = 1024-c; left=min(a,32); right=min(L-b,32)
after  = min(right, spare-min(left,floor(spare/2)))
before = min(left, spare-after)
start=a-before; end=b+after
sourceStart=floor(start/k); sourceLength=ceil(end/k)-sourceStart
sampleOffset=start-sourceStart*k; inputLength=end-start
inputStart=floor((1024-inputLength)/2); cropStart=inputStart+before
```

[源图裁切与采样](<../../love-for-nai/src/lib/tiled-upscale-source.ts#L367-L388>)先取整数源框、等比放大、精确裁掉偏移、再用[边缘复制补齐](<../../love-for-nai/src/lib/tiled-upscale-source.ts#L414-L434>)。每块 [1024²、n=n_samples=1、同一模型提示词、seed=(seed+index)%2**32](<../../love-for-nai/src/lib/image-tiled-job.ts#L74-L118>)，随机时省略 seed；若允许负数，Dart 用 `remainder` 对齐 JS。服务端[校验静态结果并仅保存核心](<../../love-for-nai/src/lib/image-tile-upscale-result.ts#L160-L181>)，逐行拼接[磁盘 RGBA 条带](<../../love-for-nai/src/lib/image-tile-upscale-result.ts#L218-L273>)，流式编码并[签发 PNG](<../../love-for-nai/src/lib/image-tile-upscale-result.ts#L287-L311>)。重叠用于上下文，不做羽化混合。客户端不另拼一张未签图。

| 样例 | 预期 |
|---|---|
| 832×1216 @2，索引 3 | 3 行×2 列，行 1 列 1；源 `(400,389,432,438)`，采样偏移 `(0,1)`，输入 `(80,74,864,875)`，裁切起点 `(112,106)`，目标核心 `(832,811,832,811)`。 |
| 832×1216 @6 | 8 行×6 列，共 48；[旧测试](<../../love-for-nai/tests/image-tile-upscale.test.ts#L39-L48>)的 63 块和历史上限不适用于当前 V2。 |
| 1024² @2 / 1025² @2 / 4096² @6 | 4 / 9 / 576 块；最后一例输出 24576²，整图 RGBA 约 2.25 GiB，客户端必须走文件流。V1 归档沿用原版规划，不能按 V2 重解释。 |

### 6.3 真正的任务协议与费用边界

```mermaid
sequenceDiagram
  participant U as Launcher 页面或 Agent
  participant C as TiledUpscaleCoordinator
  participant S as LFN Source
  participant J as LFN Jobs
  participant F as 私有文件与历史
  U->>C: 绑定账号、源、草稿和审批
  C->>S: POST bytes,digest
  opt 新源 201
    C->>S: PUT id,offset 每片至多 4 MiB
    C->>S: POST id 准备
  end
  C->>C: 核正向尺寸、目录、容量、费用和审批摘要
  C->>J: POST jobs 同一幂等键受理
  J-->>C: 202 jobId / reused
  loop 直到终态或停止观察
    C->>J: GET job,after
    J-->>C: cursor + 聚合事件
    C-->>U: 等待、完成、失败、重试和冷却
  end
  alt done
    C->>J: GET fullImage 或归档 result
    C->>F: 暂存、验签、回读、登记历史
    F-->>C: 已耐久交付
    C->>J: POST ack=true
  else 主动取消
    C->>J: DELETE job
    C->>J: 查询终态，处理取消和完成竞态
  end
```

**① 源图**：当前 LFN 会话访问 [源路由](<../../love-for-nai/src/app/api/images/tiled-upscale/source/route.ts#L17-L82>) `/api/images/tiled-upscale/source`。流式 SHA-256 小写，`POST {bytes,digest?}`；200 命中返回 `{id,width,height,preview}`，201 新建 `{id}`。仅新建执行 `PUT ?id=…&offset=…` 二进制 ≤4 MiB，严格按返回 `{offset}` 推进；409 停止并核对，不凭已发送字节盲跳。`POST ?id=…` 准备完成后重新计算几何与估价。按需预览 `GET ?id=…&scale=…&index=…&layoutVersion=2`，漏传这里默认旧版 1；`DELETE ?id=…` 只清理不再被引用的源，不等于取消任务。

[限制](<../../love-for-nai/src/lib/tiled-upscale-source.ts#L11-L19>)、[配额与偏移](<../../love-for-nai/src/lib/tiled-upscale-source.ts#L169-L243>)、[转换](<../../love-for-nai/src/lib/tiled-upscale-source.ts#L295-L365>)：每账号 16 源、6 GiB，保留 512 MiB，空闲源 24 小时清理；服务器自动旋转、sRGB、256² 瓦片 BigTIFF，转换有超时和渐进式/WebP 限制。这些是部署实现，不是客户端可承诺的上传量。流式读取，源变化、磁盘不足、方向导致计划变更均在提交前重新确认。

**② 受理**：[POST /api/images/tiled-upscale/jobs](<../../love-for-nai/src/app/api/images/tiled-upscale/jobs/route.ts#L8-L18>) JSON ≤256 KiB。[后台提交](<../../love-for-nai/src/lib/client-image-jobs.ts#L75-L109>)带 `Idempotency-Key`、`X-LFN-Background: 1`、`X-LFN-Expected-Owner` 以及[两个 UUIDv4](<../../love-for-nai/src/lib/tab-recovery.ts#L1-L10>) `x-lfn-tab-id` / `x-lfn-observer-id`。同一观察实例保持身份一致；认证材料不进日志、队列或 Agent。发送前先保存本地任务指纹及幂等键。下面 `providerId` 仅为当前绑定示例，不进入选择区域或工具参数；外层 `scale` 是倍率，内层 `scale` 是 CFG。

```json
{
  "sourceId": "<已准备的源ID>", "scale": 2, "layoutVersion": 2, "concurrency": 2,
  "parameters": {
    "operation": "img2img", "editor_composite": true,
    "providerId": "newapi", "model": "nai-v5-full",
    "prompt": "high quality, detailed image, preserve the source composition, subject identity, colors, and local geometry; continue details naturally across the crop edges",
    "negative_prompt": "", "steps": 28, "scale": 5, "n": 1,
    "sampler": "k_euler_ancestral", "noise_schedule": "native",
    "strength": 0.1, "response_format": "b64_json"
  }
}
```

正向为空用默认前缀，否则用用户去空白后的文本；保真后缀只在冻结请求时拼一次。`202 {jobId,status,items,reused,...}` 是受理，不是完成。受理响应丢失按参考实现最多三次、单次 45 秒，必须**同键同体**；若状态仍未知则查询对账，禁止换键、换通道补发。[服务端](<../../love-for-nai/src/lib/image-tiled-job.ts#L16-L73>)一个外部 job 管全部子块；[受理去重](<../../love-for-nai/src/lib/image-jobs.ts#L426-L492>)同键不同指纹 409。内部[临时错误退避](<../../love-for-nai/src/lib/image-tiled-retry.ts#L16-L46>)包括 408/425/429 和 5xx（不含 507），共享冷却，按 `max(Retry-After,1/2/4/8/16/30秒)` 等待；服务端存储重试复用已经付费的结果。Launcher 不另起逐块重试器。

**③ 观察与取消**：[GET /api/images/jobs?job=ID&after=cursor](<../../love-for-nai/src/app/api/images/jobs/route.ts#L9-L47>) 是 JSON 快照，不是持续 SSE 直连。参考[事件消费](<../../love-for-nai/src/lib/client-image-jobs.ts#L229-L297>)和[编辑器观察](<../../love-for-nai/src/lib/client-editor-image-tasks.ts#L68-L118>)，正常约 800ms、暂错约 1500ms，单航次、限速优先。按事件 id 去重，处理后提交 cursor。`queued/running/done/error/cancelled/interrupted`；`meta` 给 total、尺寸、tiledResultId，`preview` 给 completed/total/waiting/failed/retrying/retryAfterSeconds。仅显示真实计数和只读几何示意，没有逐块完成坐标，不能按行顺序染色冒充实时结果。停止观察只关本地订阅，明确取消才 `DELETE ?job=ID`；重查终态，已扣费部分不承诺退还。

**④ 下载与恢复**：[done](<../../love-for-nai/src/lib/image-tiled-job.ts#L130-L145>) 的 `images/image/preview` 是缩略图，`fullImage` 才是[任务原图](<../../love-for-nai/src/app/api/images/jobs/[jobId]/images/[imageId]/route.ts#L8-L16>)；同站核路由后取回。或 `HEAD/GET /api/images/tiled-upscale/result?id=…`，去参时附 `cleanMetadata=1`。流至私有 `.part`，校验 PNG 结构、预期尺寸、终块、字节计数及 §1 证明，完成原子提交和历史事务后才 `POST /api/images/jobs?job=ID {"ack":true}`。保存失败保留可恢复状态；只重试下载或 ACK，不重做图。[现有内存结果](<../lib/presentation/providers/generation/generation_models.dart#L108-L157>)及[派生接收](<../lib/presentation/providers/generation/derivative_image_adopter.dart#L18-L42>)增加文件句柄变体，模型、历史和桥接只流转引用。

[恢复窗口](<../../love-for-nai/src/lib/image-jobs.ts#L54-L113>)自创建约 180 秒，不是源文件 24 小时；同一活动 observer 可以超过窗口接收，终态后还有约 30 秒交付期，不向重启的进程承诺同等待遇。重开先发现本人同 tab 可见任务，404 标为过期或不可恢复。显式继续仅针对可读、未 ACK、非 done 的终态及存在的归档；用新键与 `resumeJobId`，保持原源和参数指纹，[租约分叉归档](<../../love-for-nai/src/lib/image-jobs.ts#L572-L588>)并跳过已完成块，同一任务只接一个后继。恢复发现已完成时走交付，不再生成。

**⑤ 费用**：参考[编辑器估价](<../../love-for-nai/src/app/image/editor/editor.tsx#L623-L641>)、[价格逻辑](<../../love-for-nai/src/lib/client-editor-pricing.ts#L32-L104>)、[套餐抵扣](<../../love-for-nai/src/lib/package-free-allowance.ts#L17-L30>)和[实际计费](<../../love-for-nai/src/lib/image-operation.ts#L539-L596>)。按每块 1024² 的 img2img 参数计算，剩余数量只扣同指纹已确认归档的块；权益按次消耗，不能把首块免费简单外推。`/api/image-capacity` 依模型和步数选 v5/v45 等实际档（关注 >28 的 `_and_anlas`）；[quote](<../../love-for-nai/src/app/quote/route.ts#L28-L64>)不是整个分块任务的锁价接口。区分 AFF、套餐、上游额度和 Anlas；未知不是免费。展示预计区间和审批上限，不具备可信费用约束时停止付费执行。

### 6.4 Agent 原生工具 `tiled_upscale`

```mermaid
flowchart LR
  PAGE[更多 / 分块超分] --> C[同一 TiledUpscaleCoordinator]
  TOOL[Agent tiled_upscale] --> PERM[文件范围、操作权限、费用审批]
  PERM --> C
  C --> S[源文件服务与 V2 规划]
  C --> J[提交、观察、取消、恢复]
  J --> A[原件核验与历史]
  A --> R[只回 resource_ref、尺寸、结果摘要]
```

参考[现有工具箱](<../lib/presentation/agent_chat/services/image_upscale_toolbox.dart#L13-L67>)，新建独立 `TiledUpscaleToolbox`，沿用[DefinedAgentTool](<../lib/presentation/agent_chat/services/defined_agent_tool.dart#L5-L76>)。以下是注册片段；校验器仍要检查 `oneOf`、数值、模型及当前权限，不单靠模型提供的 JSON。

```dart
DefinedAgentTool(
  name: 'tiled_upscale', label: 'Tiled Upscale',
  description: 'Redraw one source in tiles. Requires explicit cost approval.',
  executionModeOverride: ToolExecutionMode.sequential,
  parameters: {
    'type': 'object', 'additionalProperties': false,
    'required': ['factor'],
    'oneOf': [for (final key in ['resource_ref','image_path','attachment_index'])
      {'required': [key]}],
    'properties': {
      'resource_ref': {'type':'string','minLength':1},
      'image_path': {'type':'string','minLength':1},
      'attachment_index': {'type':'integer','minimum':1},
      'factor': {'type':'integer','minimum':2,'maximum':6},
      'prompt': {'type':'string'}, 'negative_prompt': {'type':'string'},
      'model': {'type':'string'}, 'seed': {'type':'integer'},
      'steps': {'type':'integer','minimum':1,'maximum':50},
      'cfg': {'type':'number','minimum':0,'maximum':10},
      'strength': {'type':'number','minimum':0,'maximum':1},
      'sampler': {'type':'string'}, 'noise_schedule': {'type':'string'},
      'concurrency': {'type':'integer','minimum':1,'maximum':30},
      'save_path': {'type':'string','minLength':1},
    },
  },
  executeWithControl: _run,
)
```

1. [来源加载](<../lib/presentation/agent_chat/services/agent_image_source_loader.dart#L25-L65>)与[最近一轮附件](<../lib/presentation/agent_chat/services/agent_attached_image.dart#L6-L18>)三选一，附件从 1 开始，不回退到更早一轮。文件先校验范围再读，资源校验账号、类型和可用性。不要让 Agent 指定账户、密钥、服务商、幂等键、任意 URL 或跳过审批。恢复用本地持有的任务引用，不接受任意远端任务 ID。
2. [持有工具箱](<../lib/presentation/agent_chat/providers/agent_chat_notifier.dart#L59-L130>)，在[注册器依赖](<../lib/presentation/agent_chat/services/agent_tool_registry_builder.dart#L37-L112>)与[工具清单](<../lib/presentation/agent_chat/services/agent_tool_registry_builder.dart#L238-L296>)配置注入。工具串行不等于每块串行；由同一账号协调器仲裁页面与 Agent 重复提交。`_run(toolCallId,args,signal,onUpdate)` 传递撤销信号并清理监听，进度节流，终态只发一次。
3. [权限目录](<../lib/core/agent/permissions/tool_permission_catalog.dart#L178-L186>)注册图像写操作及潜在计费；扩展[估价](<../lib/presentation/agent_chat/services/agent_prepared_anlas_estimator.dart#L15-L40>)、[文件目标](<../lib/presentation/agent_chat/services/agent_prepared_file_targets.dart#L10-L21>)和[审批决策](<../lib/presentation/agent_chat/services/agent_tool_permission_controller.dart#L49-L172>)，**先执行 block/readOnly，再要求明确上传及费用审批，最后才允许执行**。现有 `estimatedAnlas` 不能容纳 AFF；另加 `CurrencyQuote`。审批绑定 toolCallId、账号世代、文件摘要、目标、模型修订、参数、余块、币种和上限；变化、过期、字段缺失时作废，不走隐式 allow。
4. [审批状态](<../lib/presentation/agent_chat/providers/agent_chat_state.dart#L325-L349>)、[审批 UI](<../lib/presentation/agent_chat/widgets/agent_chat_approval.dart#L81-L122>)、[状态条](<../lib/presentation/agent_chat/widgets/agent_chat_status.dart#L68>)、[工具展示](<../lib/presentation/agent_chat/widgets/agent_chat_tool_presentation_helpers.dart#L57-L88>)和[系统说明](<../lib/presentation/agent_chat/services/agent_system_prompt.dart#L94-L97>)同步加入。成功回 `resource_ref`、宽高、块数和交付状态；[媒体策略](<../lib/core/agent/agent_media_display_policy.dart#L4-L16>)加 `'tiled_upscale': AgentToolMediaPresentation.conversation`，否则媒体可能被隐藏。首版在[外部 MCP 工厂](<../lib/presentation/mcp/services/mcp_external_tool_registry_factory.dart#L28-L54>)的 `excludedToolNames` 排除该工具，直到外部通道也落实同等审批及原件交付。

## 7. 右上角两个新动作与原生投稿表单

### 7.1 两个详情面，一个媒体快照

- 通用图片查看器：[DetailTopBar](<../lib/presentation/widgets/common/image_detail/components/detail_top_bar.dart#L125-L217>)按宽度 <720 或文字放大 ≥1.3 等进入紧凑菜单，复用[现有溢出菜单](<../lib/presentation/widgets/common/image_detail/components/detail_top_bar.dart#L258-L366>)及[宽屏复制位置](<../lib/presentation/widgets/common/image_detail/components/detail_top_bar.dart#L518-L524>)。补丁在紧凑时插入同一组菜单项；宽屏有扩展动作时切成右上角 More，没有扩展动作保持原复制按钮。`PopupMenuItem.onTap` 单次分发，不再走第二次枚举回调。接下来从[查看器](<../lib/presentation/widgets/common/image_detail/image_detail_viewer.dart#L849-L925>)传入 `onSaveClean` 与 `onPublishLfn`，检查[本地画廊入口](<../lib/presentation/widgets/gallery/gallery_content_view.dart#L543-L614>)。本地 `showSaveButton=false` 不代表不可创建副本。
- 在线详情：[侧栏复制](<../lib/presentation/widgets/online_gallery/gallery_detail_action_rail.dart#L67-L126>)实际是复制提示词，原样保留。由[启动器](<../lib/presentation/screens/online_gallery/online_gallery_detail_launcher.dart#L603-L684>)给[对话框](<../lib/presentation/widgets/online_gallery/gallery_detail_dialog.dart#L151-L173>)注入 `imageOutputs: (media) => …`，在[右上角标题栏](<../lib/presentation/widgets/online_gallery/gallery_detail_dialog_view.dart#L222-L290>)插入同一 `ImageOutputActions`。`mediaType == 'image'`、[原图可用](<../lib/presentation/widgets/online_gallery/gallery_detail_models.dart#L203-L215>)、真实 downloadUrl 且非下载忙。外层还需核查看图授权、来源许可、静态格式、可投稿归属和签名策略。使用既有每源下载器及对应 headers；不拿 displayUrl、预览、动图首帧或视频顶替。不能投稿的他人作品不展示投稿动作。
- 卡片菜单若同步开放，复用[动作清单](<../lib/presentation/widgets/common/image_card_actions.dart#L108-L131>)、[本地卡](<../lib/presentation/widgets/gallery/local_image_card_3d.dart#L483-L514>)和[动作定义](<../lib/presentation/widgets/common/image_card_action.dart#L101-L121>)，新动作 `hover:false`，不挤占悬浮快捷键；逐项能力控制，不用 `canSave` 一刀切。补丁未替换卡片代码。
- 打开时冻结 `(scope,workId,mediaId,revision,artifactRef)`，弹出后再验，切图、关闭、切号、策略收紧则停止。不要在异步完成后才读 `currentImage`。协调器按媒体互斥并在 `finally` 释放，取消不报错，失败 `AppToast`，无效 context 不回调；排重不能只靠按钮隐藏。投稿入口可提示先登录 LFN；切换账号后由用户重新核对源并提交，绝不自动续投。

### 7.2 `POST /api/gallery` 的两种形态

[唯一提交路由](<../../love-for-nai/src/app/api/gallery/route.ts#L54-L105>)用站内会话，不发 Draw Bearer。没有独立 `/upload` 或 `/publish`。按来源选其一：

| 请求 | 字段与限制 |
|---|---|
| 本人 LFN 历史，JSON ≤256 KiB | 传服务端 `historyId`（不是本地历史序号、画廊 workId 或路径），`source:"lfn"`，`tags` 字符串数组，布尔值用 JSON 布尔型。[服务端归属检查](<../../love-for-nai/src/lib/gallery.ts#L307-L325>)回溯本人历史；失败不静默改本地上传。 |
| 本地 / 其他来源，multipart ≤42 MiB | `file` 二进制，`source=local` 或 `other`；如历史附校验图可传 `historyId` 代替 `file`，两者同时有值时历史优先且强制 lfn。`tags` 用英文或中文逗号连接，`partialCharacters` 为 JSON 字符串，布尔精确写 `true/false`（小写文本）。使用文件流，上传前检查文件版本，Content-Type 的 boundary 由客户端库生成。 |
| 可选校验原图 | 仅命中 `proofBoard` 才传 `originalFile`；单独征得上传原始生成信息的明确选择，默认不带。主图和校验图各自 PNG 或 JPEG、≤20 MiB、≤80,000,000 像素；校验原图须有可读 NAI 参数，服务器存私有文件。`metadata-validated` 不是审核通过。WebP 和超限签件不自动转码。 |

[基础校验](<../../love-for-nai/src/lib/gallery.ts#L229-L275>)：[标题](<../../love-for-nai/src/lib/gallery-submission-title.ts#L1-L9>)去除零宽和空白后非空且 ≤500，`authorName` 必填 ≤80，basename ≤255；标签去空、限制 40，预先提示[禁用标签及分级](<../../love-for-nai/src/lib/gallery-policy-model.ts#L3-L35>)。`rating` 必选 `general/r13/r17/r18/r18g`，后 3 种受限，R18G 单独受控。`upscaled` 来自真实处理链，不把预览缩放算成超分。

**公开方式要显式传**：默认 `exposeParameters=true`，表单不能靠省略来保护隐私。`promptMode=full|partial|hidden|none` 配套 `exposeParameters`，仅 full/partial 允许 `requireLikeForParameters`。`parametersLocked` 是[查看者响应](<../../love-for-nai/src/lib/gallery.ts#L328-L347>)，不是请求字段。无可读参数则按服务端 none。部分公开只勾选原文子集：`partialPrompt`、`partialNegativePrompt`、`partialCharacters:[{sourceIndex,prompt,negativePrompt}]`；[每字段 ≤20000、角色 ≤6、索引有效且不重复、至少一项非空](<../../love-for-nai/src/lib/gallery-publication.ts#L119-L237>)。不转发任意模型 DTO 或手写替代校验信息。

```json
{
  "historyId": "<本人历史ID>", "source": "lfn",
  "title": "雨后天台", "authorName": "<作者署名>", "tags": ["雨景", "城市"],
  "rating": "general", "promptMode": "hidden", "exposeParameters": false,
  "requireLikeForParameters": false, "upscaled": false
}
```

[图库存储](<../../love-for-nai/src/lib/gallery.ts#L256-L271>)对非 full、点赞锁或 proof 路径会重编码，调用的[默认清理](<../../love-for-nai/src/lib/image-processing.ts#L17-L50>)与 §2 严格去参不同；[导出像素上限](<../../love-for-nai/src/lib/image-export-limits.ts#L1-L4>)低于投稿接收上限。受此影响的输入需提前提示并阻断不满足要求的提交。下载[缩略图](<../../love-for-nai/src/app/api/gallery/[id]/image/route.ts#L7-L24>)不能代替原始投稿；[图库导出](<../../love-for-nai/src/lib/gallery.ts#L742-L764>)的通用签名也不证明继承了初次生成归属。未确认站方具备所需来源保留能力时，禁用对应签件写路径，保留本地原件。

### 7.3 表单结构与失败恢复

复用 [AdaptivePresenter.showForm](<../lib/presentation/adaptive/adaptive_presenter.dart#L31-L66>)，compact 为底板，其余居中默认宽 560。主体按完整缩略预览 → 标题和署名 → 分类、标签与活动命中解释 → 参数可见性和点赞锁 → 超分声明及可选校验图 → 最终公开预览 → 送审顺序排布。使用 [FloatingLabelInput](<../lib/presentation/widgets/common/floating_label_input.dart#L10>)、[SimpleTagChip](<../lib/presentation/widgets/tag_chip.dart#L13-L48>)（`autoTranslate:false`、`onDeleted`）、[ThemedCheckbox](<../lib/presentation/widgets/common/themed_checkbox.dart#L10-L55>)、[MenuActionLabel](<../lib/presentation/widgets/common/menu_action_label.dart#L6-L73>)。只保留一个主滚动控制器，焦点错误滚至首个无效项，提交中防重复。

```dart
// GallerySubmissionDraft / GallerySubmissionForm 为待实现的领域草稿与原生表单。
final draft = await AdaptivePresenter.showForm<GallerySubmissionDraft>(
  context: context, title: context.l10n.detail_publishLfn,
  headerScrollsWithContent: true,
  builder: (sheet, scrollController) => GallerySubmissionForm(
    media: captured, scrollController: scrollController,
  ),
);
if (draft == null || !context.mounted || !scope.isCurrent(captured)) return;
await coordinator.submitOnce(captured, draft);
```

`{item:{id,imageUrl,status:"pending",…}}` 表示送审成功；显示“已提交审核”，刷新本人作品，不插入公开榜。400 显示字段提示、401 转登录、403 重新读取策略、413 提示格式/大小、429 遵从退避、503 保留草稿。写请求发出后超时或断网显示“结果待确认”，先查本人投稿再允许手动重试，不自动重复非幂等 POST。草稿按账号保存在内存，不把私密原图参数写入日志或跨账号同步。

## 8. 当期活动排行榜：只嵌入 LFN 画廊

**入口**：原有在线来源下拉选择 **LFN 画廊 (Love for NAI)** 后，在[工具栏](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar.dart#L12-L112>)的[二级筛选](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar_feature.dart#L159-L225>)或[紧凑筛选面板](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar_dialogs.dart#L164>)显示“当期活动榜”。复用[来源控件](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar_source_controls.dart#L387-L421>)，不新增画廊路由，不向其他来源注入活动请求。普通浏览和活动模式各记分页、过滤及滚动锚；榜单时停用与排名冲突的本地排序。

| 请求 | 数据解释 |
|---|---|
| [GET /api/activities?page=1](<../../love-for-nai/src/app/api/activities/route.ts#L1-L10>) | `{total,page,pageCount,items}`；[每页 30、置顶和权重排序](<../../love-for-nai/src/lib/activity-leaderboards.ts#L532-L570>)，筛选 `phase == 进行中`，不可把第一条当当期。首屏没命中时继续有界翻页，多项允许切换。未开始、已暂停、待结算、已结算、已结束分开呈现，无活动时回普通列表。 |
| [GET /api/activities/{id}?page=1&period=…](<../../love-for-nai/src/app/api/activities/[id]/route.ts#L1-L22>) | [周期](<../../love-for-nai/src/lib/activity-leaderboards.ts#L572-L616>)参数用返回 `endsAt` ISO 进行 URL 编码，不是星期序号。省略选最新已开始期，404 失效后刷新列表。读 `campaign, ranking, closed, boards, periods?, week?, frozenAt?, settledAt?, weeklySettlements?`；没有排行时 `boards=[]`。 |
| [榜单数据](<../../love-for-nai/src/lib/activity-leaderboards.ts#L620-L685>) | 各 board 分别 `total,page,pageCount,rows`，每页 50，单次请求共享 `page`。按 `(scope,policyRevision,campaignId,period,boardId,page)` 管理状态；切版回第一页或恢复对应锚点。`rank` 是排名，`rewardRank` 是奖位，`reward` 不等于到账。冻结/结算显示快照时间、`awardStatus` 和 `consolation`，不可本地重算。 |
| [GET /api/gallery/submission-options](<../../love-for-nai/src/lib/gallery-submission-options.ts#L10-L23>) | `{activities,serverTime,nextChangeAt}`，按 `allowedSources / allowedRatings / requiredTags / requiredAnyTags / excludedTags` 和可选 `proofBoard` 提示投稿资格。按服务器时间刷新，普通活动按投稿及审核匹配，无 `/join`、`/vote`、`/current` 或单独 `/leaderboard`；[daily](<../../love-for-nai/src/app/api/activities/[id]/daily/route.ts#L17-L56>)只用于其独立日常任务。 |

[计分](<../../love-for-nai/src/lib/activity-leaderboards.ts#L162-L279>)基于符合条件的版本、去重有效互动、取消点赞回退、排除作者自己，常规榜不计下载；`score` 按点赞及导入权重计算到六位小数。[排序](<../../love-for-nai/src/lib/activity-ranking.ts#L15-L45>)为分数降、赞降、投稿时间升、ID 升，最低分和每作者奖位约束影响发奖而非展示名次；按[活动配置](<../../love-for-nai/src/lib/activity-config.ts#L38-L44>)展示统一榜或分榜，不写死单活动。`legacy:true` [旧周榜](<../../love-for-nai/src/lib/activity-leaderboards.ts#L687-L755>)有单独 UTC 周一周期和 likes/uses/downloads 口径，走独立解析器。

**卡片**：[内容区](<../lib/presentation/screens/online_gallery/online_gallery_content.dart#L459-L493>)向[现有 Sliver 网格和瀑布流](<../lib/presentation/screens/online_gallery/online_gallery_grid.dart#L170-L223>)传活动适配数据；`SliverPadding` 前插入 `SliverToBoxAdapter` 展示活动名称、截止时间、规则和档位。同步修正锚点/回顶计算。按 rank 原序展示，配独立榜位槽，借[现有 rank](<../lib/presentation/widgets/danbooru_post_card.dart#L752-L791>)扩展金银铜语义色、图标及数字，避免 `badgeLabel` 触发[分级折叠](<../lib/presentation/widgets/danbooru_post_card.dart#L616-L625>)。徽章放在签件像素之外，键盘和读屏可读名次、分数与奖励。`unavailable:true` 保留名次和匿名占位，不拿合成 ID 请求详情；受限等级先应用策略再取图片，不能因 API 返回排行就预取。其他行按字符串作品 ID 复用原预览、详情和收藏，缺字段按可见窗口惰性补全，禁止全榜 N+1。

参考[可见时刷新策略](<../../love-for-nai/src/app/gallery/activities/use-activity-rankings.ts#L96-L192>)，仅活跃分支且当前期进行中约 30 秒刷新一次；切来源、切账号、换期、进入后台时取消旧航次，过期响应丢弃。刷新保持可见作品锚点，有变化可提示后再更新。遵守 private/no-store，避免把私有列表和图片写进共享磁盘缓存。

## 9. LFN 创作者工作台：指标有来源，操作有状态

导航按 §6.1；独立路由而非画廊弹窗。参考 [Web 聚合口径](<../../love-for-nai/src/app/studio/studio-workspace.tsx#L73-L137>)，视觉复用 Launcher [SettingsCard](<../lib/presentation/screens/settings/widgets/settings_card.dart#L10-L76>)、[MetricCard](<../lib/presentation/screens/statistics/widgets/cards/metric_card.dart#L8-L47>)及[原生 TabBar / TabBarView](<../lib/presentation/screens/vibe_library/widgets/vibe_detail_viewer.dart#L796-L814>)。顶部账号和刷新时间 → 可换行指标卡 → **我的发布 / 活动投稿 / 数据分析**。小屏标签可横向滚动，内容卡片纵向，桌面按可用宽度排栏。保留各标签滚动位置，账户切换销毁全部私有快照。

```mermaid
flowchart LR
  ME[账号和策略] --> M[本人作品]
  ME --> EV[活动资格与榜单]
  ME --> WAL[钱包及 AFF 账本]
  M --> PUB[我的发布]
  M --> MATCH[按作品 ID 与版本关联]
  EV --> MATCH --> ENTRY[活动投稿]
  M --> ANALYTICS[数据分析]
  WAL --> ANALYTICS
  PUB --> ACT[撤回、重投、公开方式修改]
  ACT --> M
```

| 面板 | 可落实数据与操作 | 不得推导的内容 |
|---|---|---|
| 我的发布 | [GET /api/gallery/mine](<../../love-for-nai/src/app/api/gallery/mine/route.ts#L7-L17>) 登录后 `{items}`，当前无服务端分页。按 `id` 建表，局部筛选 `pending/approved/rejected/withdrawn`，虚拟列表按需取图。空 `imageUrl`、`thumbnailUrl`、提示词和参数可能是策略隐藏。 | 不以空图判定删除，不从旧缓存恢复限制内容。不虚构永久删除、标题标签编辑、可见性开关。 |
| 活动投稿 | §8 资格命中显示“可能符合条件”，与已审核榜单用真实作品 ID 和可用版本信息关联。分别显示审核、当前名次、分数、奖位、冻结和发放状态。 | 当前页未出现≠落选；标签命中≠已入榜；`reward` ≠ 实收。版次不明确时注明待确认。 |
| 数据分析 | 按[作品字段](<../../love-for-nai/src/lib/gallery.ts#L46-L83>)和[计数](<../../love-for-nai/src/lib/gallery.ts#L458-L479>)汇总投稿数、各状态、点赞、下载、使用。区分全部与已通过，`uses` 包含导入和引用，不是独立用户或纯引用次数。当前统计展示总量、分布和作品排行；趋势如按 `submittedAt` 归组需写“投稿时间分组”。 | 未发现收藏人数、浏览量、完整互动时间序列或独立 analytics 合同。显示“暂无此数据”，不以 0、点赞或本机收藏代填。不把累计点赞按投稿日期画成每日新增。 |
| 余额和收益 | [钱包](<../../love-for-nai/src/app/api/wallet/route.ts#L17-L69>)分开显示 `aff.balance/packageBalance/totalBalance`、`imagePackage` 与可选 `newApi.balance/used/group`；[账本](<../../love-for-nai/src/app/api/aff/ledger/route.ts#L6-L10>)的 `sourceTotals["creator-reward"]` 为累计奖励，最近记录按 `origin` 筛，不用 `type`。 | 套餐额度不重复相加；没有创作者 Anlas 余额、商业分润或提现接口。AFF 不换算成 Anlas。来源字段缺失与确认为 0 区分。 |

[交易入账](<../../love-for-nai/src/lib/aff.ts#L288-L302>)与[汇总](<../../love-for-nai/src/lib/aff.ts#L857-L918>)口径不同，流水只留[最近 100 条](<../../love-for-nai/src/lib/aff.ts#L136>)，没有分页；不能从最近流水还原历史总额。发奖存在[预算和上限](<../../love-for-nai/src/lib/creator-rewards.ts#L499-L535>)。`/api/usage` 是[消耗明细](<../../love-for-nai/src/app/api/usage/route.ts#L260-L285>)，默认 7 天、最长 90 天，每页 20，上游拉取受限，不是创作者收入。加载时各来源独立出错，失败卡局部重试；[身份接口](<../../love-for-nai/src/app/api/me/route.ts#L16-L31>)能区分暂时故障与未登录，503 不抹会话，401 重认证。

**写操作只做已实现的三种**：

1. [POST /api/gallery/mine](<../../love-for-nai/src/app/api/gallery/mine/route.ts#L20-L34>) `{id,action:"withdraw"}`：仅 `pending/approved → withdrawn`。用严格 enum，接口会把非 withdraw 值当成重投，未知值须在客户端拦截。
2. 同一路由 `{id,action:"resubmit",note?}`：仅 `rejected/withdrawn → pending`，备注 ≤500。[两个状态转换](<../../love-for-nai/src/lib/gallery.ts#L671-L700>)都按 owner 校验。提交等待时按作品 ID 互斥，完成后刷新本人作品及相关榜单。
3. [PATCH /api/gallery/{id}](<../../love-for-nai/src/app/api/gallery/[id]/route.ts#L36-L44>) 更新公开模式、部分内容、点赞锁与 `upscaled`，不把整张 GalleryItem 发回。发送前明确告知“重新审核，活动旧成绩不带入新榜单”；[实际写入](<../../love-for-nai/src/lib/gallery.ts#L626-L645>)重清图像、失效缩略图、新建 `publicationVersion`、重新进入 pending，已标超分不能借此撤标。成功清除旧缓存并重取，失败不伪造乐观状态。

## 10. 原生视觉、验收与灰度

严格跟随 [Launcher 布局规范](<../DESIGN.md#L126-L139>)、[设计约束](<../DESIGN.md#L322-L345>)和[工程准则](<../AGENTS.md#L110-L162>)。遍历 [AppStyle.values 的 16 项](<../lib/presentation/themes/app_theme.dart#L25-L44>)：`grungeCollage`、`boldRetro`、`fluidSaturated`、`materialYou`、`flatDesign`、`handDrawn`、`midnightEditorial`、`zenMinimalist`、`minimalGlass`、`neoDark`、`proAi`、`social`、`retroWave`、`brutalist`、`appleLight`、`system`。使用原 [ThemeExtension](<../lib/presentation/themes/theme_extension.dart#L10-L42>)、[层面](<../lib/presentation/themes/core/layered_surface_style.dart#L34-L63>)和[间距 4/8/12/16/24/32](<../lib/presentation/themes/design_tokens.dart#L14-L30>)。从 [600 / 840 / 1180 断点](<../lib/presentation/adaptive/window_size_class.dart#L10-L27>)双侧测试，局部宽度以组件约束为准；保留原浅深色支持、系统亮度、密度、减弱动效、高对比、键盘导航、焦点返回、触控目标及 SafeArea/IME。没有 WebView、独立 CSS 式色板或新设计系统。

| 门槛 | 最小验收用例 | 回滚原则 |
|---|---|---|
| D0 来源 | PNG/JPEG/WebP、批次混合、篡改 1 字节、签名丢失、误传缩略图、错账号、清理目的不符、回读不同、超限、断电；签件失败交付数必须为零 | 关输出入口，不关闭校验，不删除原件 |
| 详情与投稿 | 扩展[窄屏查看器测试](<../test/presentation/widgets/common/image_detail/components/detail_top_bar_responsive_test.dart#L12-L132>)与[在线详情测试](<../test/presentation/widgets/online_gallery/gallery_detail_dialog_test.dart#L455-L473>)：三项相邻、单次分发、滑到其他媒体、禁用视频、回调为空、取消、公开方式、限制、超时和版本冲突 | 传空回调，保留既有复制语义及受控出口 |
| 性能 | §3/4 样本、回放与基线；核重根、软删、不可读子树、迁移中断、草稿新编辑与帧时分位 | 关闭读新索引，保留影子表；逐项撤回预取参数 |
| 导航与主题 | 补[分支映射](<../test/presentation/router/app_branch_test.dart#L19-L68>)、[更多](<../test/presentation/router/mobile_more_panel_test.dart#L73>)和[壳体测试](<../test/presentation/router/main_shell_auth_prompt_test.dart#L369>)，覆盖大字体 1/1.3/2/3×，横竖屏、折叠、两种桌面布局、四语、16 主题及支持的明暗组合 | 关闭入口，保留旧分支索引、主生图草稿和已受理任务恢复 |
| 分块与 Agent | 409 偏移、429、507、请求丢响应、重复事件、余额变更、取消竞态、终态续作、完成后超时、双入口重复提交、费用审批作废、只读权限、MCP 隔离 | 停新任务，保留观察、下载和核验；不得自动重算 |
| 活动与工作台 | 多活动、空榜、冻结、下架、策略遮罩、跨页、作者奖位、三种写操作、未知指标、账户 A→B→A | 单独停写，不将旧榜和私有账本跨账号共享 |

**已做的离线检查**：[Node 24 回放脚本](<lfn-offline-evidence.mjs>)直接执行参考端的两个布局函数；宽高分别取 `1,2,6,17,255,511,512,513,777,832,1001,1023,1024,1025,1216,1920,4096`，倍率 2–6，共 **1,445 种布局，36,654 块**，连续覆盖、源框和裁切界限、`sourceStart*k+sampleOffset+cropStart-inputStart==coreStart` 通过。256 种 RGBA 同值样例严格清理分量通过。SQLite 3.53.0 内存库 100,000 行、同时间戳每 17 条、每 31 条软删，A 全集 / B 每 3 条 / C 空集，60 行翻页分别 **96,775 / 32,258 / 0**，与全量排序逐项相等，计划为 `gallery_seek` 覆盖索引 + 主键回表，无临时排序树。上述结果不代表 Flutter 运行、实际设备性能或服务端签名回执。

[补丁中的纯逻辑及 Widget 用例](<lfn-image-workflows-foundation.patch#L877-L1200>)需在带 SDK 的实施副本上完成本地化生成后运行。完整应用顺序、回滚、CI 和发布边界见[交付总表](<LFN-delivery.md>)。
