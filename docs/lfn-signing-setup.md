# LFN 签名环境准备（本地管理员工具）

[准备脚本](<../scripts/setup_signing_environment.ps1>)只针对 GitHub.com 的 `fuilyha56-wq/L.F.Novel.launcher`、默认分支 `main`。它不创建或推送标签，不触发构建、签包、发布或启用发布开关。本页只说明环境初始化，不替代项目的发布流程。

## 先确定模式

| 调用 | 网络与副作用 |
| --- | --- |
| 无参数、`-Mode Plan` 或 `-WhatIf` | 只输出计划和名称；不检查登录、读取证书、生成私钥、写文件或访问网络。单独传 `-GenerateAndroid` 也只是计划。 |
| `-Mode Audit -SigningReviewer <登录名>` | **联网只读**。使用已登录的 GitHub CLI 核对仓库、权限、保护、审批、开关、密钥名称和指纹变量是否存在。缺配置、策略冲突或读权限不足会中止；未配置的平台名称会列为缺失，审计成功不等于签名可用。 |
| `-Mode Apply -Authorize -SigningReviewer <登录名>` | **真实写入**。建立缺失的保护和环境，默认不处理任何平台密钥。仅对本次显式选中的平台生成或导入。两个开关均保持 `false`。 |

离线预览（PowerShell 7.5+）：

```powershell
$ErrorActionPreference = 'Stop'
./scripts/setup_signing_environment.ps1
./scripts/setup_signing_environment.ps1 -Mode Apply -Authorize -GenerateAndroid -WhatIf
```

## 实际配置的先决条件

- 先在 GitHub 核准操作账号、配置权限、审批人及来源仓库。使用可信任的 `gh`，需要仓库管理员身份和管理规则集、环境、变量、环境密钥的权限。API 不可用、审批策略不受支持或返回不完整时停止，不降级为仓库级密钥。只支持个人名下的目标仓库。
- `-SigningReviewer` 是已加入此仓库、至少具有读取权限的真人协作者登录名，不含 `@`，与配置操作人不同。可另传 `-ReleaseReviewer`；省略时两个环境共用这一位协作者，仍各自审批、禁止自审。唯一审批人不宜同时触发工作流，否则该次无人可批准。
- 密钥操作在 **Windows、PowerShell 7.5+、本地固定磁盘、支持 Windows ACL 的文件系统**上运行。Android 需可信 JDK 17+ 的 `keytool.exe`。先核对 `PATH`；使用无追踪、无录屏、无转录的干净控制台。不要从 CI、共享机、脚本参数或环境变量提交口令。
- 首次 Android 生成前确认应用还没有须延续的历史正式签名。已发行应用应按历史证书和官方迁移要求操作，重新生成会改变安装身份。准备好密码管理器，选择仓库外、非同步、非链接的私有文件位置，不要将任何签名材料移入仓库。
- 配置期间暂停其他管理员对同名资源的操作。GitHub 的环境 PUT 和 `gh secret set` 并非事务式的仅创建接口，即使提交前复查也存在并发窗口。发现冲突时先人工审查，切勿并行执行。

## 首次配置和增量初始化

**以下示例会联网，Apply 会真实修改配置。** 示例中的账号、文件路径须替换为实际值；不要把口令替换进命令。仅在明确决定执行后运行对应的一条。

```powershell
$ErrorActionPreference = 'Stop'
$setup = './scripts/setup_signing_environment.ps1'
$review = @{ SigningReviewer = 'REVIEWER-LOGIN' } # 可另加 ReleaseReviewer = 'SECOND-LOGIN'
& $setup -Mode Audit @review
```

```powershell
$ErrorActionPreference = 'Stop'
# 仅初始化保护与两个关闭的环境；如需同步准备 Android，可直接运行下一条。
& $setup -Mode Apply -Authorize @review
# 仅首次签名：一条命令初始化保护、生成 Android 私钥、固定公开指纹并写入四个环境密钥。
& $setup -Mode Apply -Authorize @review -GenerateAndroid -KeyDirectory 'D:/Private/LFN-Android'
```

- `-KeyDirectory` 的父目录必须已存在，目标目录必须全新；省略时为 `%LOCALAPPDATA%/LFN-signing`。脚本先建立仅当前用户可访问的目录，验证权限后才创建 `lfn-release.p12`。使用 PKCS#12、RSA 4096、SHA-256、有效期 10,950 天、JDK 默认别名 `mykey`。密钥与密钥库共用一个口令，输入两次，须为 20–128 位不含空格的可打印 ASCII。先在密码管理器中生成并保存强随机口令；脚本不写明文口令文件。
- Android 证书在内存中计算 **DER 证书本身的 SHA-256**，不是对 P12 文件求哈希。脚本向 `lfn-signing` **变量** `ANDROID_SIGNER_SHA256` 写入 64 位大写十六进制、无冒号的指纹，回读一致才上传密钥。复核控制台显示的公开指纹并独立留存。正式构建应同时核对密钥库证书、各 APK 证书和此变量。变量可由管理员修改，不能替代审批或历史证书档案。
- 后续可单独追加 Windows 或 macOS，无需再次传 `-GenerateAndroid`。也可一次指定多个未配置平台。证书必须是仓库外的本地文件，当前用户拥有且仅当前用户有允许访问的 ACL；不自动收紧或改写现有文件权限。每个 PFX/P12 至多 36 KiB（Base64 后至多 48 KiB），含一个有效期内的代码签名私钥。此入口不支持硬件不可导出私钥、云签名或自动申请 CA 证书。

```powershell
$ErrorActionPreference = 'Stop'
& $setup -Mode Apply -Authorize @review -WindowsCertificate 'D:/Private/Windows/code-signing.pfx'
& $setup -Mode Apply -Authorize @review -MacOSCertificate 'D:/Private/Apple/developer-id-application.p12'
```

macOS 需 Developer ID Application 证书、导出口令、Apple ID、10 位大写字母或数字的 Team ID，以及 Apple **App 专用密码**，不使用账号登录密码。脚本只做本地文件、私钥、有效期、代码签名 EKU 和 Apple 身份字段检查，不验证 CA 信任链、吊销状态、Apple 账号或公证服务。

## 环境和密钥契约

| 作用域 | 成组写入的名称 |
| --- | --- |
| `lfn-signing` / Android secrets | `ANDROID_KEYSTORE_BASE64`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`、`ANDROID_STORE_PASSWORD` |
| `lfn-signing` / Windows secrets | `WINDOWS_CERTIFICATE_BASE64`、`WINDOWS_CERTIFICATE_PASSWORD` |
| `lfn-signing` / macOS secrets | `MACOS_CERTIFICATE_BASE64`、`MACOS_CERTIFICATE_PASSWORD`、`MACOS_NOTARIZATION_APPLE_ID`、`MACOS_NOTARIZATION_TEAM_ID`、`MACOS_NOTARIZATION_PASSWORD` |
| `lfn-signing` / variables | `LFN_SIGNING_READY=false`，首次 Android 另设 `ANDROID_SIGNER_SHA256` |
| `lfn-release` / variables | `LFN_RELEASE_READY=false`，不复制平台密钥 |

- 机密信息交互隐藏输入。`keytool` 从仅该子进程的环境接收口令；`gh secret set --env lfn-signing` 从标准输入接收值，外部命令行不带秘密值，不回显子进程原始输出。PowerShell 托管字符串和子进程环境在运行期间仍可能驻留内存，使用专用可信终端并在操作后关闭。
- 新建环境仅允许分支 `main` 与标签 `v*`，要求指定账号审批并禁止自行审批。请求关闭管理员绕过；GitHub 若未返回该字段，脚本会在私钥生成或密钥上传前暂停。请在 Settings → Environments 中逐个核实 **Allow administrators to bypass configured protection rules 已关闭**，核实后输入 `VERIFIED`；其他输入会中止。核准所有可写入或调用这两个环境的工作流及对应提交，而非只查看触发者姓名。
- 从不 PUT 已存在的环境，也不覆盖已有分支保护。`main` 未受保护时只增加防删除、防非快进规则集；已有保护时原样保留，额外审查其 PR、检查和写入限制。`lfn-tag-creation` 限仓库管理员创建 `refs/tags/v*`；独立的 `lfn-tag-immutable` 禁止更新或删除，不配置绕过者。保留其他规则集；同名规则缺项、范围或绕过配置不一致时中止。其他既有规则可能进一步限制创建。
- 同平台已存在任何匹配的新旧密钥名、Android 首次指纹已有值、仓库层同名回退、环境错放、审批策略不符、仍有开关启用时，Apply 停止而非自动覆盖。先关闭两个环境开关再增量配置。审核清单超过接口单页容量会中止，不把缺页当成资源不存在。

## 中断与复核

脚本不回滚或删除已写入的资源。遇到中断，保留密钥库及原口令，核查两环境开关仍关闭，再用 `Audit` 和 GitHub Settings 检查部分写入。若已生成密钥库或已固定指纹，**不要重新生成**。由管理员比对独立保存的证书指纹，人工补齐同一签名身份缺失的项目；不确定时停止操作。既有资源的密钥轮换、审批人变更、错误规则修订均单独审查，不由这个首次初始化入口代办。

成功仅表示配置元数据通过核查；GitHub 不回传密钥明文，无法据此证明密钥内容、后续签名、公证或系统安装可用。正式放行还需独立复核工作流与实际签名验收。脚本始终不把任一开关设为 `true`。
