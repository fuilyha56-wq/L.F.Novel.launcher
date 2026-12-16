# Love for NAI（LFN）发布工程

**应用发行仓库：`fuilyha56-wq/L.F.Novel.launcher`。** [实际发布工作流](<../.github/workflows/release.yml#L1-L35>)和客户端已对齐。原发布补丁属于历史基线，已集成，请勿再次应用。应用更新与独立词库不是同一渠道。本文说明如何配置和验收，不代表已有真实签名、安装或上线结果。

## 1. 矩阵与来源

[只读参考工作流](<../../Aaalice_NAI_Launcher/.github/workflows/release.yml#L548-L628>)只出通用 APK（跨仓链接仅在同级目录有效）。目标仓库原有的三 ABI 构建、Windows 双包及 macOS ZIP 均保留。不复制三次 Android 签名作业，不把独立的 [Android 单包工作流](<../.github/workflows/android-build.yml#L65-L110>)当作正式发布入口。

`<version>` 包括 `+build`，`<tag>` 是去掉构建号的公开版本前加小写 `v`。例如[当前版本声明](<../pubspec.yaml#L4-L4>) `4.4.1+48` 对应 `v4.4.1`，`4.4.2-beta.1+49` 对应 `v4.4.2-beta.1`。仅示例，不代表远端标签可复用。

| 六个二进制文件 | Actions artifact | 重点验收 |
| --- | --- | --- |
| **`LFN_Android_<version>_arm64-v8a.apk`** | [android-release](<../.github/workflows/release.yml#L820-L828>) | **首选，清单第一项。** 64 位 ARM 真机新装、冷启动、原生插件和同签名升级。 |
| `LFN_Android_<version>_armeabi-v7a.apk` | android-release | 32 位 ARM 真机安装和启动。 |
| `LFN_Android_<version>_x86_64.apk` | android-release | x86_64 设备或模拟器验证安装。 |
| `LFN_macOS_<version>_Portable.zip` | [macos-release](<../.github/workflows/release.yml#L600-L605>) | 解压有 `Love for NAI.app` 与 MCP，检查签名和启动。 |
| `LFN_Windows_x64_<version>_Portable.zip` | [windows-release](<../.github/workflows/release.yml#L475-L482>) | 验证主程序、MCP、运行库、资源及清单；解压独立启动。 |
| `LFN_Windows_x64_<version>_Setup.exe` | windows-release | 安装、覆盖升级及卸载；x64 指应用载荷，非 NSIS 引导程序位数。 |

- **Android**：[单次 split 构建](<../.github/workflows/release.yml#L717-L734>)明确指定 `android-arm64,android-arm,android-x64`。Flutter 固定 `3.47.5`；`--android-project-arg=force-version-code-ignoring-abi=true` 抑制按 ABI 添加的版本号偏移。[逐包检查](<../.github/workflows/release.yml#L735-L807>)要求 `apksigner` 验签、单一非 Debug 证书且 SHA-256 与 keystore 别名一致，`aapt` 报告的包名与[应用 ID](<../android/app/build.gradle#L35-L45>)相符，`versionName` 是公开版本，`versionCode` 是构建号，实际 `lib/<abi>/*.so` 非空且无混装。**若历史发布有 ABI 偏移，新构建号必须高于各已发 APK 实际 versionCode 的最大值**；包名相同仍需同签名或受支持的密钥轮换方案。
- **Windows**：[发布开关](<../scripts/package_windows_release.ps1#L97-L107>)和独立[便携包](<../.github/workflows/windows-portable.yml>)均使用 `-LfnRelease`。从本次编译清单抽取运行文件，便携包和 NSIS 使用同一暂存目录，禁止复用原生输出缓存。[PR 任务](<../.github/workflows/pull-request-validation.yml>)仅在 runner 内验证兼容性。保留[便携包文件核验](<../scripts/verify_windows_portable_package.ps1#L39-L112>)及[旧卸载注册表键](<../lib/core/services/app_installation_service.dart#L19-L23>)，由[安装路径和当前可执行文件](<../lib/core/services/app_installation_service.dart#L102-L137>)判断安装形态。旧版[安装位置优先](<../installer/windows/nai_launcher.nsi#L36-L47>)，不要假设更名后可以并装。检查新装、原安装目录升级、便携版替换时用户文件保留、单实例与托盘唤回。
- **macOS**：[打包步骤](<../.github/workflows/release.yml#L552-L605>)重命名应用、加入 MCP 后重新 ad-hoc 签名、深度校验并以 `ditto --keepParent` 打 ZIP。不是 Developer ID 签名或 Apple 公证，未承诺通用架构或应用内自动替换。
- **发布清单**：[六件齐套门禁](<../.github/workflows/release.yml#L880-L900>)先禁止空包、错名、多包、目录和符号链接。随后[生成元数据](<../scripts/generate_release_metadata.ps1#L150-L214>)并[复算校验](<../.github/workflows/release.yml#L913-L938>)：版本、标签、六个文件名、大小、SHA-256、下载仓库和 `%2B` 编码、清单类型顺序、六条校验和、非空说明。[最终上传白名单](<../.github/workflows/release.yml#L942-L958>)仅六个包加更新器必需的 `release_manifest.json`。清单内含大小、SHA-256 与更新说明，校验文本仅供 runner 复算，Markdown 仅生成页面正文。GitHub 自带的源码归档独立于附件。构建采用稀疏检出，上传前逐个检查包内路径和运行依赖；测试、说明文档、调试输出与诊断文件不随包分发。

[正式入口](<../lib/main.dart#L549-L574>)不导入 Flutter Driver。[调试入口](<../test_driver/launcher.dart>)仅供本机开发 Runner 在 Debug 模式下使用，生产检出与源码导出均排除 `test_driver/`。锁定的 `flutter_riverpod` 仍间接依赖 Flutter SDK 的 `flutter_test`；这与分发仓库测试文件不同。三平台归档检查会拦截驱动和测试资源目录，必要许可证保留。

## 2. 触发、签名前审批与发布审批

本机完成测试后，逐项审阅正式构建所需的工作流、打包脚本、锁文件、源码和生成文件；不要批量提交本地报告、文档、测试或临时资产。当前工作树有未跟踪文件，磁盘上存在不代表默认分支及标签已包含。要求 GitHub Actions 支持 YAML anchors，使用受信任、干净的 runner，并为默认分支及 `v*` 标签配置规则集，限制推送、创建、移动和删除。

| 阶段 | 必须设置或检查 | 未通过时 |
| --- | --- | --- |
| [prepare](<../.github/workflows/release.yml#L38-L118>) | 仓库名精确匹配，触发 ref 受保护；标签已存在、语法正确、在默认分支历史内，版本和应用更新仓库与目标一致。push 还需非删除事件及事件 SHA 一致；手动还需该提交属于触发时的默认分支历史。 | 在签名构建之前停止。 |
| [lfn-signing](<../.github/workflows/release.yml#L204-L223>) | 三个构建作业均使用此环境，分别在 [Windows](<../.github/workflows/release.yml#L212-L223>)、[macOS](<../.github/workflows/release.yml#L484-L491>)、[Android](<../.github/workflows/release.yml#L607-L614>) 的第一步严格比较 `LFN_SIGNING_READY=true`。审批人核对具体标签与 40 位提交 SHA。 | 未审批时等待或拒绝；变量为空、`false`、`TRUE` 均在检出和使用签名凭据前失败。 |
| [签名前核对标签](<../.github/workflows/release.yml#L386-L406>) | 构建固定到同一 SHA；在应用签名、[macOS 重签](<../.github/workflows/release.yml#L578-L585>)、[Android 准备密钥](<../.github/workflows/release.yml#L680-L689>)和最终发布前，通过 GitHub Git refs API 重新解析轻量或附注标签。 | 标签消失、指向变化或 API 异常即中止。更新器回归在本地执行；发布预检直接读取指定提交的渠道常量。 |
| [lfn-release](<../.github/workflows/release.yml#L830-L853>) | 等待三平台成功，再单独审批 `publish`，要求 `LFN_RELEASE_READY=true`。仅该作业具有 `contents: write`。 | 签名构建和 Actions artifacts 可能已存在，但不会创建本次 GitHub Release。 |

**环境配置**：在 Settings → Environments 预建 `lfn-signing` 与 `lfn-release`。两个环境均配置 required reviewers、阻止自行审批、限制部署到受保护的默认分支和受信任 `v*` 标签。在各自 Environment variables 新增表中对应开关，默认关闭，核验后才设为小写 `true`；不要在组织或仓库级设置同名变量。变量是配置开关，不能代替每次人工审批。手动触发时 GitHub 的受保护 ref 是默认分支，不是输入标签；因此要另外限制标签权限，并核对实际提交。若仓库计划不支持所需审批策略，保持开关关闭。

**签名参数只放在 `lfn-signing` 的 Environment secrets 中**，移除组织或仓库层同名回退。工作流只在相应步骤映射签名材料。不要把签名密钥、口令或凭据写入变量、构建参数、日志或仓库。

- Android：`ANDROID_SIGNING_KEYSTORE_BASE64`、`ANDROID_SIGNING_KEYSTORE_PASSWORD`、`ANDROID_SIGNING_KEY_ALIAS`、`ANDROID_SIGNING_KEY_PASSWORD` 四项必需。[密钥准备](<../.github/workflows/release.yml#L682-L715>)限制文件权限并派生证书摘要；[始终清理](<../.github/workflows/release.yml#L808-L810>)。虽[本地 Gradle 有 debug 回退](<../android/app/build.gradle#L48-L64>)，Release 仍拒收 Debug 签名。
- Windows：`WINDOWS_SIGNING_CERT_BASE64`、`WINDOWS_SIGNING_CERT_PASSWORD` 必须成对。兼容原配置：两项均缺可跳过；缺一或签名错误会失败。[应用、MCP 与 Setup 签名和清理](<../.github/workflows/release.yml#L408-L469>)。若要求正式 Authenticode，需人工确认三者都已签名，不能只看 CI 绿色。
- 公开 OAuth 参数仍在 Actions Variables：`GOOGLE_DRIVE_WINDOWS_CLIENT_ID`、`GOOGLE_DRIVE_WINDOWS_PUBLIC_CLIENT_VALUE`、`GOOGLE_DRIVE_MACOS_CLIENT_ID`、`GOOGLE_DRIVE_MACOS_REDIRECT_URI`、`GOOGLE_DRIVE_ANDROID_CLIENT_ID`、`ONEDRIVE_CLIENT_ID`、`ONEDRIVE_MACOS_REDIRECT_URI`、`ONEDRIVE_ANDROID_REDIRECT_URI`，可选 `ONEDRIVE_TENANT_ID` 默认 `common`。三平台保留 `-RequireConfigured`。[Windows 的公开客户端登记值会编入应用](<../.github/workflows/release.yml#L347-L380>)，缺失即中止；若供应商要求保密凭据，需先调整认证架构，不可将机密直接转为变量。`WINDOWS_FLUTTER_RUNNER` 缺省 `windows-2022`。

### 触发方式（二选一）

1. **标签推送**：核对版本、变更记录和完整提交，在默认分支历史内创建新的受保护 `v<公开版本>` 标签，仅推送此标签，不带 `+build`。不要复用已发布的标签。
2. **手动**：Actions → Love for NAI Release → Run workflow，分支选受保护的默认分支，`tag` 输入已有的 `v<公开版本>` 标签，不能填分支、SHA 或 `refs/tags/…`。构建对象是输入标签，不是分支最新提交。

两种入口都是真实发布。默认分支和标签中均须包含所需更新。先核对签名审批，再在三平台构建成功后验收 artifacts、决定是否批准发布。相同标签的并发分组只是串行化，不等于去重；重跑前检查已有 Release 及遗留文件。不得将签名阶段视作无风险预览。

## 3. 客户端更新与独立数据源

- [应用默认 owner/repo](<../lib/core/services/update_check_service.dart#L217-L220>)由[启动、定时和手动共用的请求](<../lib/core/services/update_check_service.dart#L317-L328>)传给 GitHub 服务。稳定版读取 `https://github.com/fuilyha56-wq/L.F.Novel.launcher/releases/latest/download/release_manifest.json`；[允许预发布时查询 Releases 列表](<../lib/data/datasources/remote/github_api_service.dart#L146-L187>)，跳过数据标签和草稿。更新说明中的[相对图片](<../lib/presentation/widgets/common/update_check_dialog.dart#L481-L487>)与[相对链接](<../lib/presentation/widgets/common/update_check_dialog.dart#L604-L618>)使用同一仓库及公开版本标签。[作者致谢链接](<../lib/core/constants/community_links.dart#L1-L5>)仍保留上游地址。
- [新旧包识别](<../lib/data/datasources/remote/github_api_service.dart#L287-L323>)不靠品牌前缀切换仓库；核对 `https://github.com`、完整仓库/标签/文件路径、大小与摘要字段、文件名推断的类型、平台和 ABI。既可匹配 LFN 的 `Windows_x64`，也可识别同一仓库旧命名的 Windows、macOS、通用 APK 和分 ABI 包。**识别旧文件名不代表上游旧客户端会自行切换仓库**，旧客户端迁移需另行提供首次安装说明。
- [明确安装形态](<../lib/data/datasources/remote/github_api_service.dart#L402-L431>)时，Windows 安装版仅取 Setup、便携版仅取 ZIP，未知平台不再误取清单首项。Android [根据设备 ABI 顺序选择，未匹配时优先 arm64，再退回首项](<../lib/data/models/version/release_asset_info.dart#L154-L192>)；旧通用 APK 仍可识别。实际设备兼容性和证书连续性仍需验收。
- [共现数据及标签库检查](<../.github/workflows/release.yml#L119-L196>)仅从上游仓库 [Aaalice233/Aaalice_NAI_Launcher](https://github.com/Aaalice233/Aaalice_NAI_Launcher) 获取两份已固定版本和 SHA-256 的数据资产。应用更新使用 LFN 发行仓库。[数据库清单](<../assets/databases/manifest.json#L4-L14>)要求 SQLite 实体 46,792,704 字节，SHA-256 为 `9b9693af5f6cfafda2ed8d85488b0a6c3741b0c589da935291b20dff439a2288`。初始 133 字节 LFS 指针不是数据库；当前实施副本已只读核对实体长度和 SHA-256 均相符。新检出时仅在实施副本或 CI 运行[固定来源取库和校验脚本](<../scripts/prepare_bundled_database.ps1#L69-L141>)。另见[共现包清单](<../assets/data/cooccurrence_data_pack_manifest.json#L6-L14>)。

## 4. 可重复验证与未决事项

从仓库根目录运行。离线工作流检查使用 PowerShell 7、Git Bash、Node 和可通过 `require('js-yaml')` 找到的 js-yaml 4。若 Node 模块不在默认查找路径，仅在当前 shell 将 `NODE_PATH` 指向本机已安装的模块根目录。

```powershell
pwsh -NoProfile -File test/lfn/release/check_release_workflow.ps1 -Bash 'C:\Program Files\Git\bin\bash.exe'
pwsh -NoProfile -File test/lfn/release/windows_payload_test.ps1
pwsh -NoProfile -File test/lfn/release/runtime_archive_test.ps1
pwsh -NoProfile -File scripts/run_flutter_tests.ps1 -NoPub -TimeoutSeconds 120 -Path 'test/lfn/release,test/core/services/update_check_service_test.dart,test/data/datasources/remote/github_api_service_test.dart,test/data/models/version/release_asset_info_test.dart'
```

| 验证 | 覆盖与边界 |
| --- | --- |
| [工作流离线测试](<../test/lfn/release/check_release_workflow.ps1#L1-L77>) | 实测 YAML 和锚点展开、45 段 PowerShell 及 20 段 Bash 语法通过。使用 Git 对正式、手动及 PR Windows 构建的非锥形检出规则进行样本验证。PR 的测试与打包各自运行，不传递工作区、报告或编译缓存。受保护的标签与默认分支 dispatch 正向通过；错误仓库、非受保护 ref、非默认分支、删除事件和带构建号的标签均阻断。负例故意打印拒绝原因，以脚本退出码和末尾 PASS 为准。 |
| [审批和产物测试](<../test/lfn/release/check_release_workflow.ps1#L78-L152>) | 实测签名和发布开关空值、false、大写 TRUE 均失败，仅小写 true 通过；模拟 GitHub API 验证轻量/附注标签及漂移。六个样本实跑元数据生成器和工作流检查，空包、缺失、多包、错误仓库及生成后文件变化均被拦截。无真实凭据、联网请求、真实签名或上传。 |
| [客户端回归](<../test/lfn/release/lfn_release_channel_test.dart#L1-L105>) | 以离线 Dio 适配器覆盖默认仓库、六件选择、预发布渠道、旧包兼容和错误路径、类型、ABI 等失败情形。Flutter 测试由集成阶段统一执行，以对应结果为准。 |

**首次放行前仍需**：核验 GitHub 保护规则、两个环境和真实 runner 行为；确认版本和历史安装证书；验证外部数据及 OAuth 可用性；真实编译后完成 ARM64 优先的安装与更新、Windows 签名/安装、macOS 签名/公证决策。离线测试不是远端 Actions 成功、GitHub Release 上线或真机升级证明。
