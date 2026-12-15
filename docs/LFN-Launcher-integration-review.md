# LFN（Love for NAI）官方启动器：源码审查与分期实施方案

**范围**：仅改造 Flutter Launcher。先看[交付总表与实施顺序](<LFN-delivery.md>)，再对照阅读：[五项专项与官方水印交付门槛](<LFN-Launcher-performance-and-image-workflows.md>)、[智能体排序补丁](<agent-model-settings-order.patch>)、[影像基础补丁](<lfn-image-workflows-foundation.patch>)。补丁均独立存放，产品接线仍属待实施设计。参考仓仅用于核对行为。链接以两仓在同一父目录为前提。Launcher 当前工作树无初始提交，参考仓基线 `6ecccd1` 有工作区变动；行号对应检查时的工作树。

**官方启动器第一条验收规则：LFN 原件一字节也不改，签名失败的输出零放行。** 生成、操作、队列、历史、画廊、Agent、桥接、展示、保存与分享都继承这条规则，早于任何本地水印、隐私设置和性能优化。原件是解开传输封装后的完整图像文件，不是预览帧。副本必须有服务端对新文件的有效签名，且满足该操作要求的来源归属。保持原图、重新签发派生图、保留原生成归属是三件不同的事。

## 1. 先定产品边界

| 场景 | 建议落点 | 关键验收 |
|---|---|---|
| 登录 / 注册 / 添加账号 | 原登录方式选择器增加 LFN，三者共用表单状态机 | 同站点两账号、同名跨站点互不覆盖，添加失败原会话可用 |
| 生成与服务 | 默认 LFN 站内会话；可显式配置 Draw 原生通道 | 一次提交只选择一种协议；结果未知不换通道补发；AFF 与 Anlas 分账 |
| 在线画廊 | 既有来源下拉增加 **LFN 画廊 (Love for NAI)** | 同一个路由、工具栏、网格、详情和收藏；无新导航、无平行页面 |
| 社区 | 详情菜单投稿、LFN 来源下的当期活动榜、更多里的创作者工作台 | 待审与公开分离、保留排名空位、收入有明确币种与区间 |
| 分块 | 更多里的独立分块超分、Agent 共用同一任务 | 不挤占图生图界面；加载、编辑、恢复不修改主生图草稿 |
| 水印 | 原编辑器增加命名预设与任意同类多层 | 两个文本 + 两个标志独立编辑、分组、撤销、交叉复用资源 |
| 智能体设置 | **更换模型 → 上下文窗口 (token) → 管理服务商 → 阅读偏好 / 密度** | 上下文帮助文字随字段整体移动；未配置模型保留原空态 |

```mermaid
flowchart LR
  UI[登录 / 账号 / 生成 / 队列 / 画廊 / Agent] --> S[会话协调器与能力表]
  S --> A[官方与第三方兼容通道]
  S --> B[LFN Web 会话 /api]
  S --> C[LFN Draw /ai 或 /v1]
  S --> D[LFN 访客画廊]
  B --> E[统一命令事件 / 费用 / 结果保存]
  C --> E
  A --> E
  B --> F[既有画廊适配器与媒体调度]
  D --> F
  E --> H[按来源分流：LFN 签名与原件校验]
  F --> H
  H --> G[只读原件 / 受控派生 / 可见区展示]
  H --> I[校验失败：隔离待核，不进入成品或外发]
```

### 建议分层与不变量

- `data/models/auth`：新增 `AccountBackend { novelAi, compatible, lfn }`，另存 `credentialKind`、规范化站点、可空 `remoteUserId` 和能力标记，不把认证方式当站点。保留本地 UUID。`lfnWeb` 与 `lfnDraw` 是同一站点账号下可独立失效的凭据槽，不是两个互斥用户类型。
- `core/network`：从受信站点根 URI 派生 `webOrigin`、`nativeBase`、`v1Base`，区分协议、主机、小写归一及默认端口。仅接受预期的 HTTPS 站点；不把用户信息、查询串、片段混入根地址。`/nai`、`/native` 是原生前缀，不拼成 `/nai/api` 或 `/v1/v1`。见[基址测试](<../../love-for-nai/tests/public-api-base-paths.test.ts#L12-L33>)。保留现有第三方自定义主/图像地址，别用子串猜测、静默迁移。
- `data/services`：新增 `AccountSessionCoordinator`，向 Riverpod 发布不可变 `SessionScope(backend, origin, accountId, remoteUserId, epoch)`。按账号、站点及通道构建独立客户端；访客无凭据。凭据只在发送到匹配源的网络边界加入；重定向跨源不携带，禁入日志、URL、Hive、队列、云同步、Agent/MCP/Krita 消息。密钥存储故障只允许明确标识的内存会话。
- `presentation/providers`：能力交集 = 服务端可见模型 ∩ 当前身份/渠道权限 ∩ Launcher 已支持的参数和解码。切号刷新模型、价格、钱包、引用缓存、画廊和助手。进行中操作持有不可变作用域；旧响应不覆盖新账号；进程重启后按归属重新验证，不把旧 epoch 当成跨进程认证依据。

### 1.1 贯穿所有模块的 LFN 原件契约

- **接收**：[生成](<../../love-for-nai/src/lib/image-generation.ts#L260-L275>)与[操作](<../../love-for-nai/src/lib/image-operation.ts#L464-L480>)要求服务端签名。JSON/Base64、ZIP、分帧等仅还原传输，按样本绑定 `scope + origin + jobId/requestId + slot + artifactKind + fullSha256 + length + mime + verdict`。签名绑定[去载体后全部文件字节](<../../love-for-nai/src/lib/image-watermark.ts#L300-L316>)，不是只签像素。原件不经过[局部合成](<../lib/data/datasources/remote/nai_generation_response_processor.dart#L260-L311>)或[批次后处理覆盖](<../lib/presentation/providers/generation/image_generation_coordinator.dart#L228-L280>)。验证码、凭据、签名私钥均不落业务记录。
- **入库与展示**：收流写私有临时文件并计算完整 SHA-256；有效验签、读回同哈希再原子提交。历史、图库、Agent 引用该原件，标注、固定词、可编辑层另存。展示按 DPR 等比解码原件至内存、边缘完整，禁裁角遮挡、仅终帧可保存；服务端缩略图只作占位，绝不替代原件。`no-store` 私有画廊仅按当前权限在用展示；显式保存另走导出。
- **出口**：自动/手动保存、另存、系统相册、复制、拖出、分享、外部工具全经同一出口。原图输出字节相等；需要去参时用[站内清理与重签](<../../love-for-nai/src/app/api/images/metadata-strip/route.ts#L22-L59>)或[分块清理下载](<../../love-for-nai/src/app/api/images/tiled-upscale/result/route.ts#L93-L110>)；下游若只收会转码的位图，改用原文件附件，缺保真能力时禁用该出口。隐私要求去参而服务不可用时，禁止退回含提示词的原图。
- **证明与能力**：[公开验签](<../../love-for-nai/src/app/api/images/verify-watermark/route.ts#L17-L49>)要求 `valid && shaMatch`，最大 25 MiB，验签须重新上传，仅对明确允许向原站发送的图执行。大文件待服务端提供可验证的同一文件摘要凭据；仅响应头、文件中有标记或本地哈希相同都不是独立验签。既有已验原件可在本机按完整 SHA 复核后离线直存。新结果待核时保全文件与任务，不重复付费。

## 2. 登录、注册与添加账号

### 2.1 为什么单加第三方地址不够

[登录模式](<../lib/presentation/providers/auth_mode_provider.dart#L7-L28>)只有 credentials / token / thirdParty，[账号模型](<../lib/data/models/auth/saved_account.dart#L8-L65>)只有 credentials / token。现有 [AccountManager.addAccount](<../lib/data/services/account_manager_provider.dart#L155-L226>) 用 `email == identifier` 覆盖匹配记录；[Token 卡](<../lib/presentation/widgets/auth/token_login_card.dart#L261-L292>)使用时间生成标识，[第三方卡](<../lib/presentation/widgets/auth/third_party_api_login_card.dart#L258-L274>)使用站点地址。直接照搬会合并同站点的两个 LFN 账号。

[第三方登录](<../lib/data/services/auth_provider.dart#L680-L759>)验证兼容订阅，按 10 年写入本地过期时间；[旧恢复逻辑](<../lib/data/services/auth_provider.dart#L296-L546>)匹配全局 Token 再回退。官方口令派生、[JWT 刷新](<../lib/data/services/token_refresh_service.dart#L38-L220>)、[Dio 拦截器](<../lib/core/network/dio_client.dart#L73-L223>)只服务原路径。LFN 的 Cookie、NewAPI 系统令牌、Draw 图像密钥和 NovelAI 的 `pst-` / JWT 分开处理。

### 2.2 表单及状态转换

在 [AuthModeSwitcher](<../lib/presentation/widgets/auth/auth_mode_switcher.dart#L22-L79>) 加 `AuthMode.lfn`，保留现有官方密码开关；[LoginFormContainer](<../lib/presentation/widgets/auth/login_form_container.dart#L26-L87>)新增带稳定 Key 的 `LfnAuthForm(intent: signIn | add)`，沿用 AnimatedSize / AnimatedSwitcher。窄屏改用既有横向选择控件，避免四等分挤压。表单内部切登录/注册，仅渲染策略启用的方式。站点切换使旧请求和临时挑战失效；校验错误留在当前步骤。

| 状态 | 已核实的站内契约 | Launcher 行为 |
|---|---|---|
| 读取策略 | [GET /api/auth/policy](<../../love-for-nai/src/app/api/auth/policy/route.ts#L7-L28>) → `{policy,provider}`；[规则](<../../love-for-nai/src/lib/auth-policy.ts#L2-L43>) | 独立计算密码登录、系统令牌和注册入口；注册上游不可用不影响已有登录。注册同时检查总开关、密码注册和 email / invite 子开关 |
| 验证邮箱 | [PUT /api/auth/register](<../../love-for-nai/src/app/api/auth/register/route.ts#L256-L326>) `{method,email,inviteCode?}` | 按要求发码、倒计时，429 尊重 Retry-After。邮箱方式、邮箱验证或域名限制要求邮箱；遵循[别名及域名限制](<../../love-for-nai/src/lib/auth-policy.ts#L74-L97>) |
| 注册 | [POST 同路径](<../../love-for-nai/src/app/api/auth/register/route.ts#L328-L392>) `{method,username,password,email?,verificationCode?,inviteCode?,inviteLandingPath?,remember}` | 用户名 3–32（local）或 3–20（newapi），字母数字及 `_-.`；密码 8–64。invite 方式或 requireInviteCode 要求邀请码。按[返回值](<../../love-for-nai/src/app/api/auth/register/route.ts#L651-L664>)处理：注册成功而 `signedIn:false` → 提示成功、转登录，绝不重新注册；推荐奖励单独提示 |
| 密码登录 | [POST /api/auth/login](<../../love-for-nai/src/app/api/auth/login/route.ts#L20-L97>) `{username,password,remember}` | 识别 `twoFactorRequired:true`。本表单不用 NovelAI 派生算法；不保存明文密码 |
| 二步验证 | [POST /api/auth/2fa](<../../love-for-nai/src/app/api/auth/2fa/route.ts#L15-L74>) `{code}` | 同一次登录尝试的临时 Cookie 容器，验证码或恢复码 6–32 位字母、数字、短横线；错误可重填，过期重登。409 会话上限与 429 分开显示 |
| 系统令牌 | [POST /api/auth/token](<../../love-for-nai/src/app/api/auth/token/route.ts#L25-L73>) `{token,remember}` | 仅启用该方式的 NewAPI；交换站内会话后清空输入。此处不是 Draw 密钥输入框 |
| 确认身份 | [GET /api/me](<../../love-for-nai/src/app/api/me/route.ts#L16-L90>) | 200 也可能 `authenticated:false`；失效只处理对应会话。`authenticated:true, upstreamUnavailable:true` 在 200/503 均可能出现：保留旧身份，暂停新扣费，按提示重试；首次添加须核实 user.id 后再提交 |
| 退出 | [POST /api/auth/logout](<../../love-for-nai/src/app/api/auth/logout/route.ts#L43-L60>) | 远端退出、移除本机记录、撤销 API Key 是三个操作。网络失败明确标记远端未确认，仍可清理本机 |

[会话时长](<../../love-for-nai/src/lib/session.ts#L123-L128>)普通 7 天，remember 30 天；[待验证 Cookie](<../../love-for-nai/src/lib/session.ts#L274-L315>) 300 秒。按实际 Set-Cookie 更新或删除 `lfn_session`，`lfn_2fa` 仅在内存；按响应逐条解析，考虑 Max-Age、Expires、Path、Secure。`remember` 控制服务端时长，Launcher 的 [auto_login](<../lib/presentation/providers/auth_mode_provider.dart#L45-L80>) 控制启动恢复，另行决定是否保存到本机。外部 [v1/register](<../../love-for-nai/src/app/v1/register/route.ts#L12-L20>) 的注册成功不是登录成功。

### 2.3 原子切换、兼容与可选密钥

1. 使用 `switchById(id)` 取代 UI 先读 Token 的模式。改接[登录页](<../lib/presentation/screens/auth/login_screen.dart#L264-L279>)、[侧栏账号按钮](<../lib/presentation/widgets/navigation/nav_rail_account_button.dart#L325-L335>)、[资料面板](<../lib/presentation/widgets/settings/account_profile_sheet.dart#L224-L231>)。原 [switchAccount](<../lib/data/services/auth_provider.dart#L767-L804>) 作为兼容分支；资料、账号类型图标和默认账号标记也按 backend 区分。
2. 候选会话在独立客户端完成校验，以 `(backend, normalizedOrigin, remoteUserId)` 归并已验证的 LFN 记录；不同源、不同 ID 分开。同账户补充 Web / Draw 时先比对远端 ID。旧记录缺远端 ID 时保留 UUID，禁止凭昵称猜测合并。添加只入库，明确选中后才激活；登录则验证并激活。
3. [安全存储](<../lib/core/storage/secure_storage_service.dart#L126-L220>)扩展按 UUID、credentialKind、revision 存储。跨 Hive / 安全存储用候选版本 + 可恢复提交指针：先写凭据、再写非敏感目录，最后切 active ID；串行化提交并核对请求序号。失败清理候选版本并恢复原账号、端点、自动登录选项，成功再回收旧版本。旧 `saved_accounts` / `account_api_endpoints` 保留可回滚快照。
4. 切号成功增加 epoch，取消非计费请求；已发计费任务记为原用户待核对。旧账号迟到的 401 不清空新账号。启动只恢复明确选中的账号；停用自动登录时不轮试其他站点。仅官方 credentials 分支走 accessKey 刷新。
5. Draw 模式先用 [GET /v1/account](<../../love-for-nai/src/app/v1/account/route.ts#L21-L49>) 验证账户和权限。签发是独立显式动作：[POST /v1/keys](<../../love-for-nai/src/app/v1/keys/route.ts#L16-L89>) 要求[近期 NewAPI 会话及来源条件](<../../love-for-nai/src/lib/external-account-session.ts#L19-L45>)、可用 draw 组及 8–100 位幂等编号；201 返回 `{key,group,expiresAt}`。409 `key_already_issued` 转站点管理，不换编号自动重发。原生端未满足条件时走站点既有管理入口，登录流程不自动签发。

## 3. 生成、钱包、队列和全局服务

### 3.1 协议不能只靠换 Base URL

[现有生成服务](<../lib/data/datasources/remote/nai_image_generation_api_service.dart#L89-L321>)、[传输层](<../lib/data/datasources/remote/nai_generation_transport.dart#L120-L169>)和[解码器](<../lib/data/datasources/remote/nai_generation_response_processor.dart#L79-L93>)围绕原生 ZIP / 长度前缀 MessagePack。建议保留准备和落盘，中间替换后端；以下仅为接口草案。

```dart
abstract interface class GenerationBackend {
  Future<CapabilitySet> capabilities(SessionScope scope);
  Future<CostQuote> quote(ScopedCommand command);
  Stream<GenerationEvent> execute(ScopedCommand command, GenerationRunHandle run);
  Future<JobSnapshot> inspect(JobRef job);
  Future<void> cancel(JobRef job);
}
// ScopedCommand = GenerationCommand + scope + transport + requestId + fingerprint
// JobRef = owner + transport + jobId + cursor，绝不带 Cookie 或 API Key。
```

| 选择时机 | API 与数据格式 | 适配重点 |
|---|---|---|
| Web 会话，普通文生图 | [POST /api/images/generate](<../../love-for-nai/src/app/api/images/generate/route.ts#L9-L20>)；[扁平入参](<../../love-for-nai/src/lib/image-generation.ts#L45-L73>) `model,prompt,width,height,negative_prompt,…` | [结果](<../../love-for-nai/src/lib/image-generation.ts#L262-L299>) `image,images,usage,aff,payment,paymentSource`；优先 images，兼容单图，按实际完成数记账。引用图等复杂能力走 operate |
| Web 会话，复合操作 | [POST /api/images/operate](<../../love-for-nai/src/app/api/images/operate/route.ts#L9-L20>)；[操作分发](<../../love-for-nai/src/lib/image-operation.ts#L349-L443>) | generate / img2img / inpainting / edits / outpainting / vibe-transfer / character-reference / precise-reference、导演工具、放大等按能力映射。单独处理 mask、参考图、批次、流、historyIds 和 requestId；禁止静默丢掉不支持的参数 |
| Draw 原生 | [POST /ai/generate-image](<../../love-for-nai/src/app/ai/generate-image/route.ts#L23-L68>)、[流式](<../../love-for-nai/src/app/ai/generate-image-stream/route.ts#L20-L65>)；[输入](<../../love-for-nai/src/lib/native-generation-input.ts#L27-L45>) | 原生 `input,model,action,parameters`；依 Content-Type 区分 ZIP、MessagePack 与错误 JSON。`/ai/upscale`、`encode-vibe`、`augment-image`、`annotate-image`、`generate-image/suggest-tags` 分开验证；[官方上传缓存](<../lib/data/datasources/remote/nai_image_upload_cache.dart#L57-L59>)不跨站复用 |
| Draw 外部 JSON | `/v1/images/generations`、`/v1/images/edits` 或 `/v1/nai/generate-image` | 前者 `data[].b64_json`，原生 JSON 变体 `images[]`；按预选协议送一次。见[原生 JSON 入口](<../../love-for-nai/src/app/v1/nai/generate-image/route.ts>)。不要把图像 Markdown 聊天端点注册成文本模型 |

**执行链**：在[请求准备](<../lib/presentation/providers/generation/generation_request_preparation_service.dart#L107-L177>)完成随机词、角色、参考图准备前就捕获 scope，在[命令和事件](<../lib/presentation/providers/generation/generation_command.dart#L11-L92>)贯穿传输和[历史/图库落盘](<../lib/presentation/providers/generation/generation_result_lifecycle_service.dart#L93-L167>)。同步覆盖[普通生成](<../lib/presentation/providers/image_generation_provider.dart#L515>)、[流式](<../lib/presentation/providers/generation/stream_generation_notifier.dart#L127>)、[批量](<../lib/presentation/providers/generation/batch_generation_notifier.dart#L321>)、[队列快照](<../lib/presentation/providers/queued_generation_request.dart>)、[队列执行](<../lib/presentation/providers/queue_execution_provider.dart#L508>)、[复刻](<../lib/presentation/providers/replication_queue_provider.dart>)和 [Krita](<../lib/presentation/providers/krita/krita_bridge_notifier.dart#L165-L192>)。无归属的旧队列待确认，不自动用当前账号支付；ComfyUI 和本地桥接保留本地边界。

### 3.2 断网、取消与防重复扣费

- [既有协调器](<../lib/presentation/providers/generation/image_generation_coordinator.dart#L355-L510>)可在空流、部分错误后转非流式并重试。LFN 要先区分未提交、服务端明确未受理、已受理、结果未知。**收到任何结果、超时或连接中断后不换协议、不重新生成缺失样本。** 把重试策略放进各 backend，不让外层统一重试包住计费 POST。
- Web 提交带 [X-LFN-Expected-Owner](<../../love-for-nai/src/lib/request.ts#L6-L9>) = 远端用户 ID；后台用 `X-LFN-Background: 1`、稳定 `Idempotency-Key`（8–128 位字母数字、下划线或短横线）。[受理逻辑](<../../love-for-nai/src/lib/image-job-request.ts#L8-L40>)支持单个请求或 `{base,requests,concurrency}` → 202。按[任务校验](<../../love-for-nai/src/lib/image-jobs.ts#L440-L472>)约束批量与并发，限制在 1–30 及账号容量以内，同键仅复用完全相同请求；冲突 409 进入核对。需要观察者的流程沿用[窗口标识](<../../love-for-nai/src/lib/tab-recovery.ts#L1-L10>)，不要把它当用户 ID。
- `GET /api/images/jobs?job=…&after=…` → [events/cursor](<../../love-for-nai/src/lib/image-jobs.ts#L509-L516>)。按 `(job,item,event.id)` 去重，解析 `meta/result/preview/final/done/error`；图片可能是同源结果路径。先保存可恢复结果再推进持久 cursor。按[客户端参考](<../../love-for-nai/src/lib/client-image-jobs.ts#L229-L297>)处理分项失败。仅所有应保留的结果持久化成功且任务终态后 [POST `{ack:true}`](<../../love-for-nai/src/app/api/images/jobs/route.ts#L9-L47>)；DELETE 是请求取消，离开页面不等于取消或退款。
- Draw 原生加幂等键，保存 `X-LFN-Image-Job-Id`。见[回执封装](<../../love-for-nai/src/lib/native-image-receipt.ts#L4-L25>)和 [GET /v1/images/jobs/{id}](<../../love-for-nai/src/app/v1/images/jobs/[id]/route.ts#L7-L18>)：**回执不是可重放的图片**。状态未知展示请求编号与核对入口，不承诺可恢复原图。

### 3.3 钱包与模型

- 登录侧使用 [GET /api/wallet](<../../love-for-nai/src/app/api/wallet/route.ts#L17-L58>) 的 `aff,imagePackage,dailyBilling,packageFreeAllowance,newUserImageLimits,capabilities`；NewAPI 余额可空。`/api/me.user.balance` 不代表 AFF。Draw 使用 `credits.{currency,balance,packageBalance,totalBalance}`；[兼容订阅](<../../love-for-nai/src/lib/nai-account-summary.ts#L21-L52>)只是映射的 tier 0 / 整数额度，不是官方 Anlas 或会员权益。
- [站内模型](<../../love-for-nai/src/app/api/models/route.ts#L9-L28>)、[按模型价格](<../../love-for-nai/src/app/api/pricing/route.ts#L11-L36>)、[公开计费规则](<../../love-for-nai/src/app/api/public/credit-pricing/route.ts#L7-L21>)、`/api/image-capacity` 与钱包联合决定站内估算。Draw 用 `/v1/models` + [模型能力](<../../love-for-nai/src/app/v1/models/[model]/capabilities/route.ts#L8-L23>)限制操作、尺寸、宽高比、maxBatch、种子、负面词、精确参考。显式映射别名，未知模型保留字符串 ID。
- Draw 的 [POST /quote](<../../love-for-nai/src/app/quote/route.ts#L28-L64>) 仅覆盖部分 NAI 操作。`CostQuote(currency, amount?, estimate, freeSamples, reason?, expiresAt?)` 区分报价、实扣、免费、未知；422 / 503 不是免费，`aff:null` 也不表示 0。按原精度存金额。变更模型、数量、账号、支付方式或价格后重算。对未知费用的自动任务要求明确处理，不走零价分支。
- 联动[订阅状态](<../lib/presentation/providers/subscription_provider.dart#L32-L57>)、[计费](<../lib/presentation/providers/subscription_billing.dart>)、[价格预览](<../lib/presentation/providers/cost_estimate_provider.dart>)、[历史统计](<../lib/data/services/anlas_statistics_service.dart>)、[Agent 预算](<../lib/presentation/agent_chat/services/agent_prepared_anlas_estimator.dart#L15-L40>)和 [MCP 审批](<../lib/presentation/mcp/providers/mcp_server_notifier.dart#L359-L377>)。分币种记账，按 requestId 防重，出图后刷新钱包，保留官方计算器。

#### 3.3.1 模型区只选模型，切平台只走账号管理

**唯一切换位置**：[账号面板](<../lib/presentation/widgets/settings/account_profile_sheet.dart#L741-L754>) → [切换动作](<../lib/presentation/widgets/settings/account_profile_sheet.dart#L218-L239>) → 会话事务。账号配置保存图像通道与可选的各任务服务绑定，Web/Draw 也不在模型行切换。主生成、分块超分、Agent、提示词助手均只显示当前账号绑定服务支持的模型名。没有供应商页签、下拉、二级分组、切换图标或跨服务检索。切换失败保持原账号；成功后先清除旧下拉和估价，再按新 scope 加载。无绑定、无权限或没有可用模型时，原位禁用，提示去账号管理；不在该区域另加入口。

- [ModelSection](<../lib/presentation/screens/generation/widgets/generation_param_sections.dart#L42-L85>) 已有下拉；[ModelOptionControls](<../lib/presentation/screens/generation/widgets/model_option_controls.dart#L19-L75>) 是模型模式和 Effort，均非供应商。保留既有模式交互，仅在当前模型具备多档时呈现；不把档位用作平台选择。禁止用 [visibleModels(current:)](<../lib/core/constants/api_constants.dart#L145-L161>) 直接生成账号目录，它会把已失效选项加回来。先求授权的实际模型和操作能力交集，再把 Effort 变体折叠；切到仅 Medium 的账号时不能发 High。旧图导入无匹配时保留原文作信息，不列入下拉。选择记忆按站点、账号、任务分区，回调与提交二次校验 epoch 和目录版本。
- [助手任务路由](<../lib/presentation/screens/settings/sections/prompt_assistant_settings_section.dart#L290-L347>)移除 `providerValue/providerItems/onProviderChanged`、对应下拉和间距，及调用方隐式切换；保留模型和推理参数。按当前账号已绑定的文本服务与任务过滤，图像模型 ID 不能拿来推导聊天模型。无绑定时不从任意启用服务取第一个。
- [Agent 设置](<../lib/presentation/screens/settings/sections/agent_settings_section.dart#L139-L225>)与[对话选择器](<../lib/presentation/agent_chat/widgets/agent_chat_model_picker.dart#L724-L781>)改用同一过滤后的聊天目录。删除供应商分组、提供方搜索词、来源前缀与旧账号待匹配的可选行；内部仍按账号隔离 `(providerId,model)`，待匹配只读展示。模型配置管理仍是设置里的独立跳转，位于上下文窗口之后；只管理配置，不切换生效账号。§6 的排序补丁只负责位置，目录接线是后续独立变更。
- [Agent 生图参数](<../lib/presentation/agent_chat/services/generation_settings_service.dart#L34-L88>)、[导入](<../lib/presentation/services/generation_prompt_transfer_service.dart#L147-L204>)、复刻、队列与工具提交都复查相同目录，禁止用静态全量列表绕开限制。验收：两账号同名不同模型、同站双账号、快速 A→B→A 旧响应、超分权限为空、弹窗中途切号、失效模型、切号失败及离线重开。详见[专项页及补丁接线](<LFN-Launcher-performance-and-image-workflows.md>)。

### 3.4 其他服务按依赖顺序接入

| 现有入口 | 参考能力 | 处理原则 |
|---|---|---|
| [账号设置](<../lib/presentation/screens/settings/sections/account_settings_section.dart#L30-L72>) | `/api/me`、`/api/usage`、`/api/aff/{ledger,check-in,referral}`、`/api/notifications`、`/api/redeem`、`/api/image-packages/purchase`、`/api/keys` | 只读先行；签到、兑换、购买、发钥、撤销均为明确动作；订单按编号核对，绝不在刷新时重发 |
| [补全目录](<../lib/core/autocomplete/tag_catalog_repository.dart>)、[标签库](<../lib/presentation/providers/tag_library_provider.dart>) | `/api/tags?q=…&mode=autocomplete`、[法典](<../../love-for-nai/src/app/api/codex/route.ts>)、`/v1/suggest-tags` | 可选远端源、取消旧请求，离线保留本地目录。UC、质量、随机预设、Vibe 和精确参考仍由本地管理；[网页引用库](<../../love-for-nai/src/lib/client-reference-library.ts#L39>)是浏览器存储，不假设存在私有同步 API |
| 队列、参考素材 | `/api/images/references/encode`、[batch-inference](<../../love-for-nai/src/lib/batch-inference-api.ts#L50-L120>) | 编码按模型、站点和内容哈希隔离；批推理每项单图，有独立结果协议，不与普通 jobs 混用 |
| 个人生成历史 | [GET /api/history](<../../love-for-nai/src/app/api/history/route.ts#L6-L26>)、`/api/history/{id}/image?variant=thumbnail` | 私有记录不充当画廊；用户选择后才导入本地。删除远端需独立确认，删除本地不级联 |
| [提示词助手](<../lib/presentation/prompt_assistant/services/prompt_assistant_api_client.dart#L50-L98>)、[适配器注册](<../lib/presentation/prompt_assistant/services/provider_adapters/provider_adapter_registry.dart>) | [助手模型](<../../love-for-nai/src/app/api/assistant/models/route.ts#L9-L24>)、[inline-chat](<../../love-for-nai/src/app/api/assistant/inline-chat/route.ts#L116-L169>) | fix / explain / polish / translate / custom；选区上限 8000，前后文各 2000，自定义指令 1000。POST 返回 jobId，GET / DELETE 带 `?job=`；结果预览后才替换选区 |
| [Agent](<../lib/presentation/agent_chat/services/agent_api_client.dart#L20-L27>) | `/api/assistant/tags`、`conversations`、[goals](<../../love-for-nai/src/app/api/assistant/goals/route.ts#L11-L43>)、`usage` | 站内任务适配与通用聊天分离。取消 tags 必须带 job，避免[删除对话](<../../love-for-nai/src/lib/assistant-tag-service.ts#L744-L822>)。目标批准绑定 `requestId,expectedGenerations,image?`；不自动替用户批准。`/v1/chat/completions` 返回图像 Markdown |
| 扩展创作 | [故事生成](<../../love-for-nai/src/app/api/stories/[id]/generate/route.ts#L18-L69>)、sections/context/branches/candidates/adventure、`/api/comic/{generate,nodes,operate,storyboard}` | 独立能力阶段；异步候选与已接受正文分开，避免挤进通用生成表单。站点供应商配置与 Launcher 本机集成分开，不上传既有本机密钥 |

## 4. 在线画廊只增加一个来源

### 4.1 保持入口和布局不变

[现有路由](<../lib/presentation/router/app_router_config.dart#L188-L190>) → [OnlineGalleryScreen](<../lib/presentation/screens/online_gallery/online_gallery_screen.dart#L476-L484>) → [内容](<../lib/presentation/screens/online_gallery/online_gallery_content.dart#L299>) → [原瀑布流网格](<../lib/presentation/screens/online_gallery/online_gallery_grid.dart#L142-L214>) → [原卡片](<../lib/presentation/widgets/danbooru_post_card.dart#L669-L700>) → [原详情](<../lib/presentation/widgets/online_gallery/gallery_detail_dialog_view.dart#L109>)。不新增页面、分支、导航项或第二套缩略图布局。五个旧源和用户默认源不变。

1. 在[来源枚举](<../lib/data/models/online_gallery/gallery_source.dart#L3-L21>)末尾增加 `lfn('lfn', 'LFN 画廊 (Love for NAI)')`。在[能力表](<../lib/data/models/online_gallery/gallery_source.dart#L241-L303>)声明搜索、普通查询、详情、单图、本地收藏；无远程收藏/写入、黑名单同步、日期、模糊、提示词检索、周期排名、多媒体。专用等级控件落地前关闭通用四级透传。`baseUrl` / `itemPageUrl` 经实例解析器生成，作品页 `/gallery/{编码后的字符串 ID}`。
2. 在[来源控件](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar_source_controls.dart#L161-L230>)搜索和本地收藏列表各加 `GallerySourceId.lfn: context.l10n.onlineGallery_sourceLfn`，热门列表不加。沿用[原下拉](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar.dart#L307-L366>)与 `online-gallery-source-selector`，完整菜单及提示为 **LFN 画廊 (Love for NAI)**，[紧凑标签](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar_feature.dart#L166-L186>)用 LFN。[账号分支](<../lib/presentation/screens/online_gallery/widgets/online_gallery_toolbar/online_gallery_toolbar_auth.dart#L122-L144>)明确访客 / 当前站内身份，避免落入 Danbooru。
3. [首行分组约束](<../AGENTS.md#L144-L154>)不变：左来源/模式/分级，中间伸缩搜索，右共享操作；空间不足横滚，手机用既有分层筛选。若以后加 LFN 排序，只放第二行。`likes/downloads/uses` 不是周期榜，先 `newest`；随机要实现分页期间稳定种子后才开放。
4. 在 [GallerySourceAdapter](<../lib/data/datasources/remote/online_gallery/gallery_source_adapter.dart#L193-L239>) 派生 `LfnGallerySourceAdapter`，实现 `sourceId`、`search(GallerySearchRequest,{CancelToken? cancelToken})`、`detail(GalleryItem,{CancelToken? cancelToken})`。在[依赖表](<../lib/presentation/providers/online_gallery_dependencies.dart#L77-L125>)注册，复用[仓库](<../lib/data/repositories/online_gallery_repository.dart#L20-L59>)。沿[切源命令](<../lib/presentation/providers/online_gallery_command_service.dart#L132-L170>)取消旧请求、保留输入草稿、切换收藏源、清空不支持的模式。

### 4.2 从 LFN 契约映射到现有分页器

- [GET /api/gallery](<../../love-for-nai/src/app/api/gallery/route.ts#L21-L53>) 支持访客和站内会话，返回 `{items,tags,total,page,pageSize,pageCount,policy}`。默认 `page=1&pageSize=60&sort=newest`。普通 `q` 在标题、作者、所有者、标签中做分词 AND 子串匹配，不搜提示词。精确标签用重复 `tag` 或逗号 `tags`，服务端最多 10 个，Launcher 保留全局 6 个普通标签上限。普通搜索没有独立精确标签输入时只用 `q`，不加第二套工具栏；§4.4 的活动榜沿用现有来源筛选槽位。
- [标签规划](<../lib/core/online_gallery/gallery_tag_query.dart#L225-L266>)的 `serverQuery` 包含被下推的条件。LFN 关闭负项下推和 booru 元标签；[本地复核](<../lib/data/services/online_gallery/online_gallery_search_service.dart#L134-L171>)不能把 q 的正向标题命中再按完整 tag 严格过滤。显式分离一般搜索词与精确标签，负项、屏蔽词按实际标签在本机过滤，不为每张卡预取详情。
- [分页器](<../lib/presentation/providers/online_gallery_pagination_service.dart#L208-L257>)按原始页标识去重并维护页边界。[服务端](<../../love-for-nai/src/lib/gallery.ts#L417-L455>)限制 pageSize 为 1–100，会把过大页码钳回末页；空集为 page=1、pageCount=0。用返回页计算下一页，回退或重复页终止，过滤掉整页时按既有限额补页。`rawItemCount` 和 `rawPageIdentity` 从过滤前 ID 有序序列取得，不能把请求页码塞进 identity。

```dart
// 建议置于适配器解析成功且校验完响应之后。requestedPage 从字符串 cursor 读取。
final forward = dto.page == requestedPage && dto.items.isNotEmpty;
final more = forward && dto.page < dto.pageCount;
return GalleryPage(
  items: forward ? rows : const <GalleryItem>[], cursor: '${dto.page}',
  nextCursor: more ? '${dto.page + 1}' : null, hasMore: more, total: dto.total,
  rawItemCount: dto.items.length,
  rawPageIdentity: jsonEncode(dto.items.map((e) => e.id).toList()),
);
```

| 上游字段或路径 | 映射与边界 |
|---|---|
| [列表](<../../love-for-nai/src/lib/gallery.ts#L361-L391>)的字符串 id、title、authorName、ownerName、tags、likes、downloads、uses、createdAt、source、rating、publicationVersion | [GalleryItem](<../lib/data/models/online_gallery/gallery_item.dart#L136-L196>) 的 `sourceId: lfn, site:'lfn', workId:id`；旧数字字段才用 `int.tryParse(id) ?? 0`。所有身份使用 `lfn:<workId>` 并按实例划分。作者缺失回退 ownerName。无尺寸时按现有未知尺寸策略占位，解码取真实比例 |
| thumbnailUrl / imageUrl | [GalleryMedia](<../lib/data/models/online_gallery/gallery_item.dart#L9-L98>) 单图 cover，分别解析为同站缩略图和大图 URL，保留 `variant=thumbnail&v=…`。缩略图 WebP，大图按实际 MIME；详情缺缩略图保留列表值 |
| [GET /api/gallery/{id}](<../../love-for-nai/src/app/api/gallery/[id]/route.ts#L14-L33>) → `{item}` | 映射[GalleryDetail](<../lib/data/models/online_gallery/gallery_item.dart#L521-L570>) 和[信息面板](<../lib/presentation/widgets/online_gallery/gallery_detail_info_panel.dart#L29-L132>)。列表中空 prompt 和 `{}` 是刻意省略；[外部 gallery 摘要](<../../love-for-nai/src/lib/external-gallery-item.ts#L4-L12>)也缺参数，均不替代站内详情 |
| promptMode / parametersLocked / characterPrompts | 遵守[公开范围](<../../love-for-nai/src/lib/gallery-publication.ts#L142-L236>)：full 且解锁才映射完整可用参数；partial 只展示明确公开部分；锁定、hidden、none 禁用相应复制/复刻/Agent 读取，不从图片或旧缓存反推。扩展[投影服务](<../lib/presentation/services/gallery_prompt_projection_service.dart#L24-L53>)、[Agent 查图](<../lib/presentation/agent_chat/services/online_gallery_item_lookup.dart#L26-L49>)及原来只识别 AI TAG 的参数分支 |
| general / r13 / r17 / r18 / r18g | 保留原始五级，按[站点策略](<../../love-for-nai/src/lib/gallery-policy-model.ts#L3-L31>)与本地偏好取交集，`showRestricted`、`showR18G` 分开。[受限卡片遮罩](<../../love-for-nai/src/lib/gallery-card.ts#L16-L33>)也应用于悬浮预览；未知级别默认隐藏。勿直接传 `g/s/q/e`，勿替用户写回站点偏好 |

### 4.3 需要一起修复的三个缓存边界

1. **身份**：[状态键](<../lib/presentation/providers/online_gallery_state.dart#L594-L626>)中其他来源默认 public，收藏键另行拼接。三处收藏键统一抽 helper，LFN 运行时键含 origin、账号/guest、epoch、策略版本，详情、图片还包括作品发布版本和变体。[生命周期](<../lib/presentation/providers/online_gallery_lifecycle_service.dart#L147-L178>)订阅会话变化，切号、登出、切站或收紧策略时取消在途、释放图片和详情、清空可见选择、重新拉取。恢复仅保存浏览意图，不保存远端页内容。
2. **图片**：[服务端图片](<../../love-for-nai/src/app/api/gallery/[id]/image/route.ts#L7-L24>)的[缩略图分支](<../../love-for-nai/src/lib/gallery.ts#L711-L731>)返回 WebP，不能据此认定已签；列表只作暂态预览，无法保证画面完整时用占位。大图另验签，LFN [卡片](<../lib/presentation/widgets/danbooru_post_card.dart#L693>)与[图片表面](<../lib/presentation/widgets/common/image_card_surface.dart#L273-L290>)只在该来源用 `BoxFit.contain`，装饰裁外框不裁图，操作移到留白处。遵守 [private, no-store / Vary: Cookie](<../../love-for-nai/src/lib/gallery-policy.ts#L11>)。现有[图片请求](<../lib/core/cache/gallery_image_request.dart#L98-L188>)须显式传来源；[可取消加载器](<../lib/core/cache/cancellable_gallery_image_loader.dart#L42-L107>)成功后会写 7 天磁盘，单改[缓存管理器](<../lib/core/cache/online_gallery_image_cache_manager.dart#L35-L85>)请求头不够。增加 `volatile` 读取策略，沿用调度、解码分档、在途合并和取消，跳过共享磁盘读写，仅保留在用解码帧，结束释放。检查卡片 fallback/hover、[详情原图](<../lib/presentation/screens/online_gallery/online_gallery_detail_launcher.dart#L166-L204>)、[多选下载](<../lib/presentation/screens/online_gallery/online_gallery_selection_actions.dart#L452>)、队列和 Agent 路径；用户明确保存副本与自动缓存分开。
3. **收藏**：[收藏记录](<../lib/data/models/online_gallery/online_gallery_favorite_record.dart#L95-L207>)会序列化详情，[收藏详情服务](<../lib/presentation/providers/online_gallery_detail_favorite_service.dart#L52-L75>)可直接复用。LFN 改为仅持久化站点、账号隔离引用、作品 ID 和收藏时间，重开必须取当前可见详情，撤稿/失权显示不可用并允许移除；[详情协调器](<../lib/core/cache/online_gallery_detail_coordinator.dart#L49-L60>)也要分域。点赞、使用、下载计数、评论、举报是独立站内写操作，本地收藏、滚动预取不触发。[云同步约束](<../AGENTS.md#L110-L118>)禁止同步图片、会话、浏览历史和远端副本。

### 4.4 LFN 来源下的活动与独立作者工具

- **当期活动排行榜**只在 LFN 搜索态出现在现有第二行 / 手机筛选面板，不新增图库页面或全局热门类型。读取[活动列表](<../../love-for-nai/src/app/api/activities/route.ts#L2-L10>)及[分期分榜](<../../love-for-nai/src/app/api/activities/[id]/route.ts#L3-L21>)，保留 `rank` 与 `rewardRank` 的区别。浏览时不计使用、下载或点赞。
- **复制图像 → 创建无元数据副本 → 上传到 LFN 画廊**。两个新增动作相邻但各自绑定当前原件；去参副本不是投稿默认输入。沿用[原生表单](<../lib/presentation/adaptive/adaptive_presenter.dart#L31-L65>)，支持[本人历史 ID 和本地文件](<../../love-for-nai/src/app/api/gallery/route.ts#L54-L104>)。没有当前 LFN 会话时转账号管理，返回再确认，不自动投稿。
- **更多**与桌面侧栏追加 `/tiled-upscale` 和 `/creator-studio` 两个业务分支，分别承载独立分块草稿与 **LFN 创作者工作台**；它们不是新画廊。工作台根据[本人投稿](<../../love-for-nai/src/app/api/gallery/mine/route.ts#L7-L34>)及[个人账本](<../../love-for-nai/src/app/api/aff/ledger/route.ts#L6-L10>)计算，缺失的收藏人数、分润和 Anlas 绝不从点赞、AFF 或本地收藏推断。见[专项报告 §6–9](<LFN-Launcher-performance-and-image-workflows.md>)。

## 5. 命名多层水印预设

**分层强约束**：LFN 原件是只读底图，不出现在可编辑层列表中，不允许删除、裁剪、替换签名、降低底图不透明度或被后期处理覆盖。用户层仅在上方按预设顺序叠加。没有启用层就直接取已验原件，跳过画布。若有可见官方标识，用可信保护区域约束每层变换后的最终覆盖边界（含阴影、旋转、描边和组变换），碰撞时提示移动；看到隐藏签名不等于知道可见标识的位置。当前[签名字段](<../../love-for-nai/src/lib/image-watermark.ts#L10-L28>)未给出标识坐标，位置未知且可能有可见标识时按整图保护，允许旁侧单独预览图层，不靠猜测右下角。

**编辑与发布分开**：原件和预设快照永久分离。只有已有可信声明无可见标识或有保护区域、命中校验通过时才可预览顶层合成。若明确允许编辑作品这一独立归属，登录后按[编辑导出](<../../love-for-nai/src/app/api/images/editor-export/route.ts#L15-L66>)上传合成副本，`X-LFN-Export-Source: editor`，≤128 MiB，再验签；服务会标记 `lfn-image-editor`，这不是原生成签名，也不证明继承生成来源。官方严格继承模式默认不开平面化出口，保留原件与编辑工程，待服务端具备绑定原签名与派生摘要的能力再开放。绝不将原文件旧签名块粘回新图。

### 5.1 模型与交互

[现有 V1](<../lib/data/models/watermark/watermark_settings.dart#L245-L343>)是一个 textStyle 和一个 logoStyle，四套方向布局各有两个固定位置。[编辑器](<../lib/presentation/screens/watermark/watermark_editor_screen.dart#L77-L158>)单个草稿标志，按类型选择图层；[保存](<../lib/presentation/screens/watermark/watermark_editor_screen.dart#L400-L465>)会删旧资源。因此仅把 V1 放进具名列表仍无法支持两个同类图层。建议新增以下逻辑结构：

```text
WatermarkLibraryV2 { schemaVersion:2, revision, activeId, defaultId, presets[] }
Preset { id, name, autoPlacement, rememberLayoutsByOrientation, layers[], groups[], layouts }
Layer { id, kind:text|logo, enabled, style, assetId? }
Group { id, memberIds[], arrangement:horizontal|vertical, gapRatio, anchorLayerId }
Layouts { universal, portrait, square, landscape } → Map<layerId, Placement>
Placement { anchor, sizeRatio, marginRatio, offsetXRatio, offsetYRatio, zIndex }
AssetIndex[assetId] → { contentHash, managedRelativePath, width, height }   // 设备本地
```

- [隐私设置](<../lib/presentation/screens/settings/sections/privacy_settings_section.dart#L315-L383>)保留全局启用、保留元数据和分享规则。原处加当前预设选择和管理，方向记忆指向当前预设。`activeId` 为日常已应用版本，`defaultId` 为新建/重置来源，`draft` 是即时预览副本。切预设有未保存修改时提供保存、放弃、取消，导出副本不隐式覆盖默认预设。删除当前/默认时选有效替代，最后一份可重置但不悬空。
- [原编辑入口](<../lib/presentation/screens/watermark/watermark_editor_launcher.dart#L14-L64>)保留 defaultsOnly 与单图副本；[原布局](<../lib/presentation/screens/watermark/watermark_editor_screen.dart#L699-L852>)宽屏预览 + 390 控制区、窄屏预览在上。控制区增加命名、新建、另存、重命名、复制、删除、应用、设默认；下方图层列表支持添加同类、可见性、拖拽排序及按钮等价操作、复制、分组、删除。名称去空白、防空名和重名；复制预设重建层/组 ID 并重映射四套布局，资源可共享。
- [控制器](<../lib/presentation/screens/watermark/watermark_editor_controls.dart#L67-L102>)、[预览命中](<../lib/presentation/screens/watermark/watermark_editor_preview.dart#L318>)、拖动和撤销改按 layerId。拖动一次记录一条撤销，切换方向不重置其他方向。组成员唯一，不允许环；独立层无组。组合位置与绘制顺序分离，稳定排序 `(zIndex,列表位置)`，逆序命中最上层。

### 5.2 渲染、迁移与释放

1. [场景计算](<../lib/core/watermark/watermark_scene.dart#L104-L268>)从 `_measure(text,logo)` 改遍历 enabled 层；`boundsFor(kind)` 改 `boundsById`，tone / filter 按层、亮度按 assetId 缓存。[现有组布局](<../lib/core/watermark/watermark_scene.dart#L335-L398>)沿用测量与间距规则，以组 anchorLayerId 代替固定 textPlacement。首版保留 V1 整体镜像评分。共享同一 scene plan 给预览与全分辨率输出。
2. [渲染请求](<../lib/core/watermark/watermark_render_service.dart#L107-L265>)把单 `logoBytes` 换为按 assetId 解析的不可变快照。同一资源每次渲染只解码一次，限制累计 RGBA 峰值，解码、分析、绘制、编码各阶段可取消，finally 释放 codec、image、picture 和资源租约。缺失启用层提示定位修复，避免生成缺标志的副本。
3. [Logo 服务](<../lib/core/watermark/watermark_logo_service.dart#L22-L148>)保留静态 PNG/JPEG/WebP、32 MiB、8192 边长、32MP 检查与托管目录保护。用内容摘要不可变存放，临时文件校验后提交。引用集合包括所有预设（含禁用层）、草稿、撤销/重做、正在导出的快照和迁移回滚点。替换不立即删旧图；成功提交后才回收零引用托管文件，失败仅清理本次临时文件。
4. [旧键](<../lib/core/constants/storage_keys.dart#L50-L51>) `watermark_config_v1` / `watermark_logo_path_v1` 保留。首次读取无 V2 时构建“默认”预设，将两类样式、启用状态、四方向位置和组合方式逐一映射。复制旧资源而不移动，缺图保留可修复状态；旧数据损坏保留原件并提示。校验写入独立 `watermark_library_v2` 后读取比对，再切换版本。迁移可重复，已存在 V2 不被旧客户端回流覆盖。
5. [设置 Provider](<../lib/presentation/providers/watermark_settings_provider.dart#L47-L114>)提供旧读者兼容投影；[复制/拖拽](<../lib/presentation/providers/copy_drag_watermark_provider.dart#L11-L60>)缓存键纳入渲染快照、资产摘要、来源版本、归属和实际策略。仅明确非 LFN 旧流程继续 `preserveMetadata: !stripMetadata`。LFN、来源未决及发现官方标记的外部文件先经过 §1.1，禁用旧 sanitizer、自动合成和任意回退。隐私开关只能选择已签原件或已签去参副本，不控制官方签名。
6. [同步白名单](<../lib/data/cloud_sync/app_cloud_sync_adapters.dart#L196-L206>)原来只含 V1 配置，无本机路径。V2 首版本地优先；后续单独选择同步可移植预设和可选素材，未取到资源显示待绑定。恢复后[刷新 Provider](<../lib/presentation/providers/cloud_sync/cloud_sync_runtime_refresh.dart#L49>)。旧客户端继续取 V1，禁止把 schema 2 填回旧键或将多层静默压平成两层。

## 6. 智能体设置与视觉一致性

**独立最小补丁**：[排序与 Widget 回归](<agent-model-settings-order.patch#L1-L75>)。当前 [模型卡](<../lib/presentation/screens/settings/sections/agent_settings_section.dart#L209-L259>)先渲染按钮再渲染窗口。将 `if (selected.isConfigured) ContextWindowField(...)` 整块移到选择器后、`Align(TextButton.icon(...))` 前。保留无模型提示、[字段内的帮助与重置](<../lib/presentation/screens/settings/sections/agent/context_window_field.dart#L103-L138>)、[跳转回调](<../lib/presentation/screens/settings/settings_screen.dart#L120-L125>)、providerId + model 独立覆盖值；不改阅读卡、提示词面板、数据模型或翻译。

测试以 [setModelReference](<../lib/presentation/agent_settings/providers/agent_settings_provider.dart#L224-L245>) 设置样例，使用 `getRect` 比较模型、窗口、服务商按钮、阅读字号的边界。保留[阅读和密度交互](<../test/presentation/screens/settings/agent_settings_section_test.dart#L227-L296>)与[横竖多尺寸循环](<../test/presentation/screens/settings/agent_settings_section_test.dart#L437-L454>)。附加验收：清空模型窗口消失、切不同模型覆盖值隔离、目录未知提示、点击服务商到集成页，返回不丢输入。

**所有功能沿用 Launcher，不移植网页皮肤。**

- [设计规范](<../DESIGN.md#L126-L139>)、[设置页间距](<../lib/presentation/screens/settings/widgets/settings_page_layout.dart#L79-L93>)、[SettingsCard](<../lib/presentation/screens/settings/widgets/settings_card.dart#L47-L76>)。复用 FloatingLabelInput、ThemedCheckbox、ThemedButton、ThemedDropdown、ThemedInputDialog、ThemedConfirmDialog、水平分段与滑杆；既有图片浮层用 ImageOverlayControlStyle。无新 UI 库、独立品牌色、固定白字或平行主题。
- [ThemeComposer](<../lib/presentation/themes/core/theme_composer.dart#L12-L80>)提供颜色与文字，`Theme.of(context).appTheme` 取[圆角、动效、曲线](<../lib/presentation/themes/theme_extension.dart#L10-L42>)，间距走[DesignTokens](<../lib/presentation/themes/design_tokens.dart#L14-L30>)，分层用[section/control/overlay](<../lib/presentation/themes/core/layered_surface_style.dart#L34-L63>)与输入色面；保留选中、禁用、错误、焦点、减弱动态与用户字体。
- [WindowSizeClass](<../lib/presentation/adaptive/window_size_class.dart#L10-L27>) 按可用宽度 600 / 840 / 1180 分档，局部 LayoutBuilder；[showForm](<../lib/presentation/adaptive/adaptive_presenter.dart#L31-L65>) 按 compact 切底板，否则居中；[showPicker / showPanel](<../lib/presentation/adaptive/adaptive_presenter.dart#L154-L228>) 前者在低于 expanded 时委托后者，后者仅 compact 使用底板。单滚动所有者、触控至少 44、鼠标键盘等价可达、输入法和 SafeArea 不遮操作。切宽度保留选择、焦点与草稿。
- 遍历 [AppStyle.values](<../lib/presentation/themes/app_theme.dart#L25-L44>) 全部 16 款及 light / dark，按 `stylesForBrightness` 处理可用组合和回退；另测 system 跟随、浅深独立设置、已有紧凑/舒适密度，不假设 32 套互异资源。沿用[主题测试](<../test/presentation/themes/theme_system_test.dart#L10-L55>)关闭字体联网，普通文字对比度至少 4.5:1。四语资源：[简中](<../lib/l10n/app_zh.arb>)、[繁中](<../lib/l10n/app_zh_Hant.arb>)、[英文](<../lib/l10n/app_en.arb>)、[日文](<../lib/l10n/app_ja.arb>)键一致。

## 7. 分期、验收与回滚

| 交付批次 | 测试门槛 | 独立回滚点 |
|---|---|---|
| A 排序与共享组件 | 原有导航、七组尺寸、3× 字体、IME、短横屏无溢出 | 反向应用独立补丁 |
| B 会话与账号 | mock 策略矩阵、发码、signedIn=false、2FA 过期、同站双账号、跨站同名、并行切换、存储失败、503 保留、401 隔离 | 关闭 LFN 模式，保留旧账号与独立新目录 |
| C 画廊访客 → 登录态 | [来源 UI](<../test/presentation/screens/online_gallery/online_gallery_source_auth_test.dart#L517>)覆盖 700/840/1180/1600 与 QuickTagCloud；[适配器](<../test/data/datasources/remote/online_gallery/gallery_source_adapter_test.dart>)测字符串 ID、空集、末页钳回、重复页、筛空补页；[详情](<../test/presentation/widgets/online_gallery/gallery_detail_dialog_test.dart>)测锁、撤稿、切号、跨源重定向、磁盘零写入 | 移除来源开关，恢复选择器默认值，收藏引用留存 |
| D 钱包及单图 → 批量 → Agent/桥接 | 假后端验证 AFF≠Anlas、未知≠免费、同键冲突、断流只提交一次、回执无图片、分项落盘与取消；老三种认证和本地工作流回归 | 停止新请求；未完成任务只留查状态、保存、取消入口，不自动切后端 |
| D0 官方签名（早于 C、D、E、F、G 发布） | 每种格式从接收、历史恢复、转存到相册读回 SHA 相等；篡改、未验、预览误用、错账号、缺少签名出口一律零放行。测试保护区碰撞、超大图待核、隐私清理失败无明文外发 | 禁用受影响输出，保留已验原件和任务，旧代码不得绕过此层 |
| E 本地用户水印 | [渲染](<../test/core/watermark/watermark_render_service_test.dart>)和[编辑器](<../test/presentation/screens/watermark/watermark_editor_screen_test.dart>)覆盖 V1 像素等价、重名、多层同类、图层排序、四方向、撤销引用、共享标志、缺图、取消与[复制隐私](<../test/presentation/providers/copy_drag_watermark_provider_test.dart>) | 关闭 V2 读取，回到旧配置与原资源，保留 V2 便于恢复 |
| F 发布、活动与工作台 | 逐条确认送审、空榜与下架占位、身份隔离、收益缺失不编造、重审不继承旧成绩 | 隐藏对应写操作或入口，保留本人稿件状态查询 |
| G 分块页与工具 | 模型、草稿隔离、同键受理、受控付费、取消恢复、原件保真、超限隔离 | 停新单、保留任务恢复和验签，不降级到旧超分 |

以下命令在 Launcher 根运行。前两条只检查补丁，测试要先在实施工作树应用；反向操作仅针对已应用该补丁且未再改动对应片段的工作树。

```powershell
git apply --check --verbose --whitespace=error docs/agent-model-settings-order.patch
git apply --stat docs/agent-model-settings-order.patch
# 选择实施排序时：git apply docs/agent-model-settings-order.patch
# 选择撤回排序时：git apply -R docs/agent-model-settings-order.patch
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/verify_flutter_sources.ps1
flutter pub get --enforce-lockfile
# ARB 有改动时：flutter gen-l10n
# 生成输入变更或生成文件缺失时：dart run build_runner build --delete-conflicting-outputs
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/test_affected.ps1 -Path "lib/presentation/screens/settings/sections/agent_settings_section.dart" -Include "test/presentation/screens/settings/agent_settings_section_test.dart,test/presentation/screens/settings/settings_screen_test.dart"
flutter analyze
pwsh -NoProfile -ExecutionPolicy Bypass -File scripts/run_flutter_tests.ps1
```

**本次验证边界**：排序补丁通过工作树 `git apply --check`、临时副本应用与反向检查；两文件 31 行新增、10 行删除。未应用到生产 Dart。PATH 未找到 Flutter/Dart，缺少项目包配置（有部分本地化生成文件），未运行 Widget、构建、运行时截图或在线计费操作。后续使用 [项目环境要求](<../AGENTS.md#L41-L57>) 的 Flutter 3.47.5 和受时限[测试入口](<../AGENTS.md#L156-L162>)执行验收。
