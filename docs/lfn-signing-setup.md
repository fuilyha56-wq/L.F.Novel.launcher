# LFN 签名环境准备（本地管理员工具）

[准备脚本](<../scripts/setup_signing_environment.ps1>)只针对 GitHub.com 的 `fuilyha56-wq/L.F.Novel.launcher`、默认分支 `main`。它不创建或推送标签，不触发构建、签包、发布或启用发布开关。本页只说明环境初始化，不替代项目的发布流程。

## 没有证书时，先区分发布通道

- **GitHub 安装测试包无需等待正式证书。** [LFN packages](<../.github/workflows/lfn-packages.yml>) 在 `main` 手动构建，产物本身只是 Actions artifacts；[LFN verified test downloads](<../.github/workflows/lfn-preview-release.yml>) 使用成功构建的 `run_id` 和完整 40 位 `commit`，校验后发布 `preview-<版本>-build<构建号>` 预发布及 SHA-256 清单。同名标签或发布已存在时直接使用[已有下载](https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases)，不覆盖。Windows 未正式签名、Android 使用临时调试证书、macOS 为临时签名且未经公证；不标记 Latest，不接入自动更新。校验和用于检查文件，不代替发布者签名。
- **正式 [Release](<../.github/workflows/release.yml>) 没有无证书回退。** 要求受保护的触发引用、锁定的发布提交、`lfn-signing` 与 `lfn-release` 审批和相应开关。还要通过云盘 OAuth 配置检查、Windows 签名、Android 正式签名、macOS Developer ID 签名与公证等检查；仅配齐某一个平台不等于可正式发布。`Plan` 说明预期配置，不代表远端现状。

## 免费签名选择

**Android（GitHub 直接分发 APK）**：可由维护者用免费 JDK 的 `keytool` 自主管理长期发布密钥与自签证书，无需购买 Windows 代码签名证书。先核实 `com.lfn.launcher` 是否已有正式签名身份；若有，延续原密钥和证书指纹，不运行首次生成。预览版调试证书不是正式身份，切换签名通常无法覆盖安装。见 [Android 应用签名](https://developer.android.com/studio/publish/app-signing?hl=zh-cn)。

正式 Android 构建仍由 GitHub Actions 使用 Temurin 17。首次创建密钥时，准备脚本优先使用 `PATH` 中可信的 `keytool.exe`；未找到时使用 PowerShell 7.5+ 自带的 .NET 加密 API 创建带密码的 PKCS#12，无需在本地安装 JDK。若已找到 `keytool.exe` 但执行失败，脚本会停止，不会再次生成。两种方式均不把证书加入系统信任库。

**先判断发布身份。** `v4.4.2` 使用 `com.aaalice.nai_launcher`，并非本版的 `com.lfn.launcher`。仅凭仓库中没有正式 APK，不能断定其他分发渠道没有发布过同包名应用。若已发布，请用可信的旧版 APK 或发布档案核对应用签名证书 SHA-256；APK 文件哈希、调试证书和 Google Play 上传密钥指纹都不能代替它。使用 Play App Signing 时先核对实际应用签名密钥的归属。

离线自检（只验证测试密钥与脚本，非正式 APK 签名）：

```powershell
pwsh -NoProfile -File ./test/lfn/release/android_signing_setup_test.ps1
```

**Windows（GitHub 直接分发 EXE/DLL）**：本地自签只适用于测试，不会让普通用户系统默认信任，也不符合[正式签名脚本](<../scripts/sign_windows_binary.ps1>)的 CA 签发、有效代码签名 EKU、可信链和时间戳检查。不要要求用户安装信任根。即便签名有效，也不保证 [SmartScreen](https://learn.microsoft.com/zh-cn/windows/apps/package-and-deploy/smartscreen-reputation) 永不告警。

当前正式工作流读取带私钥的 PFX。按 [CA/Browser Forum 代码签名要求 §6.2.7](https://cabforum.org/working-groups/code-signing/requirements/) 和 [DigiCert 的导出说明](https://knowledge.digicert.com/general-information/export-a-code-signing-certificate-as-a-pfx-file)，新签发的公开信任代码签名证书通常要求硬件保护私钥，不能预设能拿到可导出的 PFX。

[SignPath Foundation](https://signpath.org/) 为符合条件的开源项目免费提供托管签名；发布者是 **SignPath Foundation**，私钥保存在其 HSM 中，不发给项目可导出的 PFX。**现有 PFX 入口不能直接接入**，也不要把服务令牌当成证书。下列清单用来判断是否值得[申请](https://signpath.org/apply)，不是已获得服务的声明。

### SignPath Foundation 申请前核对

按[官方条件（草案）](https://signpath.org/terms)区分免费 OSS 订阅与使用基金会证书的额外条件。**本项目目前只能证明部分条件，不能按已符合资格处理。**

- [ ] **项目与声誉**：证明团队控制仓库并实际维护源码和构建脚本，提供功能说明、同形式已有发布、真实使用记录与信誉证据。[公开仓库信息](https://api.github.com/repos/fuilyha56-wq/L.F.Novel.launcher)和预发布下载页可作材料，预发布是否足够由基金会判断。条款未给固定星数或保证获批。
- [ ] **衍生关系**：本仓库是 `Aaalice233/Aaalice_NAI_Launcher` 的可见 GitHub Fork，[MIT](<../LICENSE>) 和[上游署名](<../README.md>)只证明许可及来源。改版还需提供上游已发布签名构建的证据、通常签名的上游分支与本发布分支的基线关系，并审查全部上游变更。保留签名工作流、Git 提交的 Verified 标记、哈希或 APK 有签名都不足以证明上游 Windows 产物已签名。
- [ ] **包内许可**：逐项核对 OSI 许可、无商业双重许可、无专有非开源组件；系统库例外按条款判断。当前[构建](<../windows/dlss/CMakeLists.txt>)把[固定版本](<../windows/dlss/ngx_sdk.cmake>)的 NVIDIA `nvsdk_ngx_khr_s.lib` 链接进必装的 `lfn_dlss_worker.exe`。[第三方声明](<../THIRD_PARTY_NOTICES.md>)区分了 MIT 的 DLSS-COM、适用 NVIDIA 专有许可的 NGX SDK 和另行下载的模型 DLL。须核对该版本随包的 `licenses/NVIDIA-DLSS.txt`，不能将整个 worker 视为纯 MIT；[NGX 许可概述](https://docs.nvidia.com/ngx/ngx-eula/index.html)不替代随包条款。除非基金会确认适用系统库例外，否则应先解决专有代码问题。只跳过给 worker 签名、仍将它打进 Setup 并不能解决。另逐项说明[运行时清单](<../scripts/stage_windows_runtime.ps1>)中的 `d3dcompiler_47.dll` 和可能附带的 `WebView2Loader.dll` 等依赖，不把可再分发等同于开源。
- [ ] **团队与审批**：全员在代码托管和 SignPath 启用 MFA，列明 Authors、Reviewers、Approvers，审查外部提交，每个签名请求人工批准。与本项目 GitHub 环境的防自审规则分开核对；后者要求至少一名不同于配置人的真人协作者，触发者不能自批。
- [ ] **用户与披露**：确认无恶意软件、不受欢迎程序或条款禁止的攻击功能；披露系统变更并提供卸载。列明第三方服务、数据流和隐私政策；若向用户未指定的系统传输所收集的用户数据，需在安装时展示政策并允许禁用。获准使用后在主页及下载/发布页用 **Code signing policy** 标题或链接列出团队角色与成员、隐私政策，以及条款要求的署名 “Free code signing provided by [SignPath.io](https://about.signpath.io), certificate by [SignPath Foundation](https://signpath.org)”。未获准前不要发布此背书。
- [ ] **构建与元数据**：按 [GitHub 接入文档](https://docs.signpath.io/trusted-build-systems/github)准备可追溯源码构建；请求前相关作业使用 GitHub 托管 runner，先上传 Actions artifact，再按 artifact ID 申请签名。对每个待签 PE 设置并强制校验项目 `ProductName` 和同一构建的统一 `ProductVersion`。主程序有 [Runner.rc](<../windows/runner/Runner.rc>)，不代表辅助程序、DLL 和 NSIS Setup 也已具备元数据。获批后仍需另行评审托管签名接入，保持既有审批与验签要求。

### Windows 签名范围与验收

正式工作流及[契约测试](<../test/lfn/release/check_release_workflow.ps1>)要求两段签名。无论今后选用哪种签名服务，按以下顺序验收：

1. 先签并逐个验证项目构建的 **6 个** PE：`lfn_launcher.exe`、`lfn_launcher_mcp.exe`、`lfn_dlss_probe.exe`、`lfn_dlss_worker.exe`、`lfn_nvngx.dll`、`nai_png_codec.dll`。基金会签名还须先通过上述资格核对。不要用通配符重签第三方 DLL。
2. 保存签后 SHA-256；[打包脚本](<../scripts/package_windows_release.ps1>)使用 `-SkipFlutterBuild -LfnRelease`，从同一暂存目录制作 Portable 和 NSIS Setup，不重编。CI 逐项比较 ZIP 内六个文件与签后输入的哈希；ZIP 本身不是 Authenticode 目标。
3. 最后单独签名并验证 `LFN_Windows_x64_<版本>_Setup.exe`，再生成最终校验和。复核六项和 Setup 的发布者、可信签名及时间戳；安装验收时将安装目录六项哈希与 Portable 对照。当前 CI 未实装验收；[NSIS](<../installer/windows/lfn_launcher.nsi>) 另写出的 `Uninstall.exe` 没有单独签名步骤，Setup 签名不自动覆盖该文件。新增自有 PE 时同步复核签名名单、暂存范围和验收项。

## Android 本机密钥：先备份，再接入 GitHub

`CreateAndroid` 和 `BackupAndroid` 只在本机运行，不创建 GitHub 环境、不签 APK、不发布。若已创建 LFN 的本机签名身份，**只走备份和导入，不再使用 `-GenerateAndroid`**。本机密钥文件 `%LOCALAPPDATA%/LFN-signing/lfn-android.dpapi` 受 Windows 当前用户保护。仅复制这个文件并不能保证在换机或重装系统后恢复。

**已有本机身份时**，在原 Windows 账户的 PowerShell 7.5+ 中，从启动器仓库根目录运行下面的命令。指纹填写首次创建时独立记录的公开证书 SHA-256，不是密钥库文件的哈希。按提示在本机输入两次新备份密码，使用密码管理器生成并保存 20–128 位不含空格的可打印 ASCII 字符。

```powershell
$setup = './scripts/setup_signing_environment.ps1'
$pin = Read-Host 'Original LFN Android certificate SHA-256'
& $setup -Mode BackupAndroid -Authorize -AndroidSignerSha256 $pin
```

- 成功后默认输出 `%LOCALAPPDATA%/LFN-signing/backup/lfn-release.p12`。脚本核对原指纹，以备份密码重新封装同一证书和私钥，并做签名、验签及文件回读。原密钥不变。若目标目录已存在，通过 `-BackupDirectory` 指定仓库外的全新本地目录，保留旧备份。
- **默认备份仍在同一台电脑。** 请将加密的 P12 另存到离线介质，密码分开保管，单独留存公开指纹。不要把私钥、P12、密码或 Base64 粘贴到聊天、工单或仓库。发布前应在独立环境中验证备份能恢复同一签名。
- 后续依照下方的 `-AndroidKeystore` 和 `-AndroidSignerSha256` 导入路径接入受保护环境。若 GitHub 上已经有指纹或部分密钥，先核对原身份和中断状态，不要删除指纹或新建身份重试。

只有确认 `com.lfn.launcher` 从未建立过正式身份时，才可在首次备份前运行一次 `./scripts/setup_signing_environment.ps1 -Mode CreateAndroid -GenerateAndroid -Authorize`。这条离线命令使用 .NET，不需要本地 JDK，遇到已有目标目录会停止。首次创建后立即记录指纹，按上面的步骤备份。

## 先确定模式

| 调用 | 网络与副作用 |
| --- | --- |
| 无参数、`-Mode Plan` 或 `-WhatIf` | 只输出计划和名称；不检查登录、读取证书、生成私钥、写文件或访问网络。单独传 `-GenerateAndroid` 或一对导入参数也只是计划。 |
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
- 密钥操作在 **Windows、PowerShell 7.5+、本地固定磁盘、支持 Windows ACL 的文件系统**上运行。Android 首次生成时如已安装 JDK，须确认 `PATH` 上的 `keytool.exe` 来自可信 JDK 17+。先核对 `PATH`；使用无追踪、无录屏、无转录的干净控制台。不要从 CI、共享机、脚本参数或环境变量提交口令。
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

**已有 Android 签名时**：跳过 `-GenerateAndroid`，改用下方导入。仅支持包含一个受密码保护的私钥、库和私钥同密码、密钥条目带标准 `friendlyName` 的 PKCS#12。别名须为 1–128 个 ASCII 字母、数字、点、下划线或连字符，以字母或数字开头。调试证书、多个密钥、缺失或不符的历史指纹都将中止。JKS 请先在可信环境中保留原件并导出原签名条目为 PKCS#12；不要为转换格式生成新身份。

```powershell
# 仅在已取得历史发布证书的公开指纹后执行。不要在参数中粘贴密码或私钥。
$pin = Read-Host 'Historical Android signing certificate SHA-256'
& $setup -Mode Apply -Authorize @review -AndroidKeystore 'D:/Private/LFN-Android/existing.p12' -AndroidSignerSha256 $pin
```

导入不会修改原密钥库。脚本核对历史指纹后才初始化保护并写入受保护的签名环境；仓库已有指纹或密钥时不自动替换。密钥库及密码须在 GitHub 之外独立备份，正式签名仍以 CI 的 `keytool` 检查和三份 APK 的 `apksigner` 验证为准。

- `-KeyDirectory` 的父目录必须已存在，目标目录必须全新；省略时为 `%LOCALAPPDATA%/LFN-signing`。脚本先建立仅当前用户可访问的目录，验证权限后才创建 `lfn-release.p12`。使用 PKCS#12、RSA 4096、SHA-256、有效期 10,950 天、JDK 默认别名 `mykey`。密钥与密钥库共用一个口令，输入两次，须为 20–128 位不含空格的可打印 ASCII。先在密码管理器中生成并保存强随机口令；脚本不写明文口令文件。
- 首次生成或导入 Android 证书时，在内存中计算 **DER 证书本身的 SHA-256**，不是对 P12 文件求哈希。脚本向 `lfn-signing` **变量** `ANDROID_SIGNER_SHA256` 写入 64 位大写十六进制、无冒号的指纹，回读一致才上传密钥。复核控制台显示的公开指纹并独立留存。正式构建应同时核对密钥库证书、各 APK 证书和此变量。变量可由管理员修改，不能替代审批或历史证书档案。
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
| `lfn-signing` / variables | `LFN_SIGNING_READY=false`，首次生成或导入 Android 时另设 `ANDROID_SIGNER_SHA256` |
| `lfn-release` / variables | `LFN_RELEASE_READY=false`，不复制平台密钥 |

- 机密信息交互隐藏输入。`keytool` 从仅该子进程的环境接收口令；`gh secret set --env lfn-signing` 从标准输入接收值，外部命令行不带秘密值，不回显子进程原始输出。PowerShell 托管字符串和子进程环境在运行期间仍可能驻留内存，使用专用可信终端并在操作后关闭。
- 新建环境仅允许分支 `main` 与标签 `v*`，要求指定账号审批并禁止自行审批。请求关闭管理员绕过；GitHub 若未返回该字段，脚本会在私钥生成或密钥上传前暂停。请在 Settings → Environments 中逐个核实 **Allow administrators to bypass configured protection rules 已关闭**，核实后输入 `VERIFIED`；其他输入会中止。核准所有可写入或调用这两个环境的工作流及对应提交，而非只查看触发者姓名。
- 从不 PUT 已存在的环境，也不覆盖已有分支保护。`main` 未受保护时只增加防删除、防非快进规则集；已有保护时原样保留，额外审查其 PR、检查和写入限制。`lfn-tag-creation` 限仓库管理员创建 `refs/tags/v*`；独立的 `lfn-tag-immutable` 禁止更新或删除，不配置绕过者。保留其他规则集；同名规则缺项、范围或绕过配置不一致时中止。其他既有规则可能进一步限制创建。
- 同平台已存在任何匹配的新旧密钥名、Android 首次指纹已有值、仓库层同名回退、环境错放、审批策略不符、仍有开关启用时，Apply 停止而非自动覆盖。先关闭两个环境开关再增量配置。审核清单超过接口单页容量会中止，不把缺页当成资源不存在。

## 中断与复核

脚本不回滚或删除已写入的资源。遇到中断，保留密钥库及原口令，核查两环境开关仍关闭，再用 `Audit` 和 GitHub Settings 检查部分写入。若已生成密钥库或已固定指纹，**不要重新生成**。由管理员比对独立保存的证书指纹，人工补齐同一签名身份缺失的项目；不确定时停止操作。既有资源的密钥轮换、审批人变更、错误规则修订均单独审查，不由这个首次初始化入口代办。

成功仅表示配置元数据通过核查；GitHub 不回传密钥明文，无法据此证明密钥内容、后续签名、公证或系统安装可用。正式放行还需独立复核工作流与实际签名验收。脚本始终不把任一开关设为 `true`。
