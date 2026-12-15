#requires -Version 7.0
# Offline central-directory fixtures only: no real binaries, signing or builds.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../..')).ProviderPath
$verify = Join-Path $root 'scripts/verify_lfn_runtime_archive.ps1'
$scratch = Join-Path $root "tool/.tmp/lfn-runtime-archive-$([guid]::NewGuid().ToString('N'))"
$winPath = Join-Path $scratch 'Windows [portable].zip'
$macPath = Join-Path $scratch 'Love for NAI.zip'
$apkPath = Join-Path $scratch 'Android.apk'
$passed = 0

function New-Sample {
  param([string]$Target, [string[]]$Entries, [string]$Empty = '', [int]$DatabaseSize = 512)
  if (Test-Path -LiteralPath $Target) { Remove-Item -LiteralPath $Target }
  $zip = [IO.Compression.ZipFile]::Open($Target, [IO.Compression.ZipArchiveMode]::Create)
  try {
    foreach ($name in $Entries) {
      $entry = $zip.CreateEntry($name)
      if ($name.EndsWith('/') -or $name -ceq $Empty) { continue }
      $length = if ($name.EndsWith('/tag_catalog.db')) { $DatabaseSize } else { 1 }
      $stream = $entry.Open()
      try {
        if ($name -ceq 'META-INF/services/k4.a') {
          $stream.Write([Text.Encoding]::UTF8.GetBytes("# R8`nk4.b`nk4.c`n"))
        } else {
          $stream.Write([byte[]]::new($length), 0, $length)
        }
      } finally { $stream.Dispose() }
    }
  } finally { $zip.Dispose() }
}

function Assert-Archive {
  param([string]$Target, [string]$Failure = '', [switch]$UniversalAndroid)
  $before = (Get-FileHash -LiteralPath $Target -Algorithm SHA256).Hash
  $reason = ''
  $options = @{}
  if ($UniversalAndroid) { $options.UniversalAndroid = $true }
  try { & $verify -Path $Target @options } catch { $reason = $_.Exception.Message }
  if (!$Failure -and $reason) { throw "Expected $Target to pass: $reason" }
  if ($Failure -and (!$reason -or $reason -notmatch $Failure)) {
    throw "Expected '$Failure' for $Target but got '$reason'."
  }
  if ((Get-FileHash -LiteralPath $Target -Algorithm SHA256).Hash -ne $before) {
    throw "Verifier modified the input: $Target"
  }
  $script:passed++
}

function Get-FlutterAssets {
  param([string]$Prefix)
  foreach ($entry in @(
    'AssetManifest.bin', 'FontManifest.json', 'NativeAssetsManifest.json', 'NOTICES.Z',
    'fonts/MaterialIcons-Regular.otf', 'fonts/watermark/LongCang-Regular.ttf',
    'shaders/ink_sparkle.frag', 'assets/sounds/notification.mp3', 'assets/icons/ai_brands/LICENSE',
    'assets/databases/manifest.json', 'assets/databases/tag_catalog.db', 'assets/icons/check-circle.svg',
    'assets/icons/ai_brands/claude-color.png',
    'assets/icons/LICENSE', 'assets/icons/Icon.png', 'assets/icons/app_icon.ico', 'assets/icons/tray_icon.png',
    'assets/data/opencc/LICENSE', 'assets/data/opencc/TSCharacters.txt',
    'assets/data/tokenizers/qwen35_bpe.txt.gz', 'assets/data/tokenizers/t5_spiece.model',
    'assets/model3d_editor/editor.html', 'assets/model3d_editor/editor.js', 'assets/model3d_editor/mannequin.js',
    'assets/model3d_editor/vendor/three.core.min.js', 'assets/model3d_editor/vendor/three.module.min.js',
    'assets/model3d_editor/vendor/addons/controls/OrbitControls.js',
    'packages/flutter_inappwebview/assets/t_rex_runner/t-rex.html',
    'packages/flutter_inappwebview/assets/t_rex_runner/t-rex.css', 'packages/latest/icons/testament.png'
  )) { $Prefix + $entry }
}

$windows = @(
  'nai_launcher.exe', 'nai_launcher_mcp.exe', 'aaalice_dlss_probe.exe', 'aaalice_dlss_worker.exe',
  'flutter_windows.dll', 'aaalice_nvngx.dll', 'nai_png_codec.dll', 'WebView2Loader.dll',
  'licenses/NVIDIA-DLSS.txt', 'licenses/dlss-com.txt', 'licenses/THIRD-PARTY-NOTICES.md',
  'licenses/fonts/lxgw-zhenkai/OFL.txt', 'licenses/codec/COPYING', 'NOTICE.txt',
  'data/icudtl.dat', 'data/app.so', 'app_files_manifest.json', 'data/', 'data/flutter_assets/'
) + (Get-FlutterAssets 'data/flutter_assets/')

$contents = 'Love for NAI.app/Contents/'
$macAssets = $contents + 'Frameworks/App.framework/Versions/A/Resources/flutter_assets/'
$mac = @(
  'Love for NAI.app/', '__MACOSX/', '__MACOSX/._Love for NAI.app', '__MACOSX/Love for NAI.app/._Contents',
  "__MACOSX/${contents}._Info.plist", "__MACOSX/${macAssets}assets/data/opencc/._TSCharacters.txt",
  "${contents}Info.plist", "${contents}MacOS/Aaalice NAI Launcher", "${contents}MacOS/nai_launcher_mcp",
  "${contents}_CodeSignature/CodeResources", "${contents}Resources/Assets.car", "${contents}PkgInfo",
  "${contents}Frameworks/App.framework/App", "${contents}Frameworks/App.framework/Versions/Current",
  "${contents}Frameworks/App.framework/Versions/A/App", "${contents}Frameworks/App.framework/Resources",
  "${contents}Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS",
  "${contents}Frameworks/FlutterMacOS.framework/Versions/A/_CodeSignature/CodeResources",
  "${contents}Frameworks/Plugin.framework/Versions/A/Headers/Plugin.h",
  "${contents}Frameworks/Plugin.framework/Versions/A/Modules/module.modulemap",
  "${contents}Frameworks/Plugin.framework/Versions/A/Resources/PrivacyInfo.xcprivacy",
  "${contents}Frameworks/nai_png_codec.framework/Versions/A/nai_png_codec"
) + (Get-FlutterAssets $macAssets)

$android = @(
  'AndroidManifest.xml', 'classes.dex', 'classes2.dex', 'resources.arsc', 'res/a.xml', 'res/A.xml',
  'res/drawable/abc_vector_test.xml', 'res/drawable-v21/abc_vector_test.xml',
  'META-INF/com/android/build/gradle/app-metadata.properties', 'META-INF/androidx.core_core.version',
  'META-INF/MANIFEST.MF', 'META-INF/CERT.RSA', 'META-INF/CERT.SF', 'META-INF/LICENSE.txt',
  'META-INF/services/kotlinx.coroutines.CoroutineExceptionHandler', 'META-INF/services/k4.a', 'DebugProbesKt.bin',
  'assets/dexopt/baseline.prof', 'assets/dexopt/baseline.profm', 'okhttp3/internal/publicsuffix/publicsuffixes.gz'
) + (Get-FlutterAssets 'assets/flutter_assets/')

[void][IO.Directory]::CreateDirectory($scratch)
try {
  New-Sample $winPath $windows
  Assert-Archive $winPath
  New-Sample $macPath $mac
  Assert-Archive $macPath
  Assert-Archive $winPath 'requires an APK' -UniversalAndroid
  $universal = $android
  $abis = 'armeabi-v7a', 'x86_64', 'arm64-v8a'
  foreach ($abi in $abis) {
    $libs = @("lib/$abi/libapp.so", "lib/$abi/libflutter.so", "lib/$abi/libnai_png_codec.so")
    $universal += $libs
    $apk = $android + $libs
    New-Sample $apkPath $apk
    Assert-Archive $apkPath
    Assert-Archive $apkPath 'Universal APK requires' -UniversalAndroid
  }
  New-Sample $apkPath $universal
  Assert-Archive $apkPath -UniversalAndroid
  Assert-Archive $apkPath 'one supported Android release ABI'
  foreach ($abi in $abis) {
    New-Sample $apkPath ($universal -cnotlike "lib/$abi/*")
    Assert-Archive $apkPath 'Universal APK requires' -UniversalAndroid
    New-Sample $apkPath ($universal -cne "lib/$abi/libapp.so")
    Assert-Archive $apkPath "Missing or empty runtime file: lib/$abi/libapp.so" -UniversalAndroid
    New-Sample $apkPath $universal -Empty "lib/$abi/libflutter.so"
    Assert-Archive $apkPath "Missing or empty runtime file: lib/$abi/libflutter.so" -UniversalAndroid
    New-Sample $apkPath ($universal -cne "lib/$abi/libnai_png_codec.so")
    Assert-Archive $apkPath "Missing or empty runtime file: lib/$abi/libnai_png_codec.so" -UniversalAndroid
  }
  New-Sample $apkPath ($universal + 'lib/x86/libapp.so')
  Assert-Archive $apkPath 'Unsupported Android ABI' -UniversalAndroid
  New-Sample $apkPath ($universal + 'assets/docs/help.png')
  Assert-Archive $apkPath 'Non-runtime directory' -UniversalAndroid
  New-Sample $apkPath ($android + @('lib/mips/libapp.so', 'lib/mips/libflutter.so'))
  Assert-Archive $apkPath 'Unsupported Android ABI'

  # Each bad entry is added in isolation to an otherwise complete artifact.
  foreach ($bad in @(
    'data/flutter_assets/TESTS/fixture.png', 'data\flutter_assets\integration_test\smoke.json',
    'data/flutter_assets/packages/flutter_driver/icon.png', 'data/flutter_assets/packages/flutter_test/assets.json',
    'data/flutter_assets/examples/icon.svg', 'data/flutter_assets/docs/', 'data/flutter_assets/test_driver/a.json',
    'data/flutter_assets/.dart_tool/package_config.json', 'data/flutter_assets/documents.pdf',
    'data/flutter_assets/README.zh-TW.md', 'data/flutter_assets/assets/model3d_editor/spike.html',
    'data/flutter_assets/assets/icons/ai_brands/CLAUDE.md', 'data/flutter_assets/claude-color.png',
    'data/flutter_assets/assets/icons/ai_brands/claude-color.png.bak',
    'data/flutter_assets/assets/data/opencc/instructions.txt', 'data/flutter_assets/guide.txt',
    'data/flutter_assets/kernel_blob.bin', 'data/flutter_assets/lib/main.dart', 'data/flutter_assets/scripts/build.js',
    'data/flutter_assets/assets/icons/.gitkeep', 'data/flutter_assets/backup.zip', 'data/flutter_assets/preview_test.js',
    'data/flutter_assets/.env.production', 'data/flutter_assets/key.properties', 'data/flutter_assets/token.pfx',
    'data/flutter_assets/secret.pem', 'data/flutter_assets/service-account.json', 'data/flutter_assets/publish.P12',
    'data/flutter_assets/logs/debug.log', 'data/flutter_assets/.github/CONTRIBUTING', 'data/flutter_assets/test.png',
    'nai_launcher.PDB', 'nai_launcher.lib', 'diag.exe', 'flutter_windows.dll.map', 'plugin_test.dll',
    'README.md', 'tools/dev.exe', 'licenses/guide.txt', 'CHANGELOG', '.git/config', 'test/README.md'
  )) {
    New-Sample $winPath ($windows + $bad)
    Assert-Archive $winPath ([regex]::Escape($bad.Replace('\', '/').TrimEnd('/')))
  }
  foreach ($bad in @(
    "${contents}Frameworks/App.framework.dSYM/Contents/Resources/DWARF/App",
    "${contents}PlugIns/RunnerTests.xctest/Contents/Info.plist", "${contents}Resources/samples/main.jpg",
    "${contents}Resources/manual.pdf", "${macAssets}assets/data/Guide.md", "${contents}Resources/signing.key",
    "${macAssets}packages/flutter_driver/asset.json", "${macAssets}packages/flutter_test/fixture.png",
    "__MACOSX/${contents}Resources/._README.md", '__MACOSX/unrelated.bin', 'Other.app/Contents/Info.plist'
  )) {
    New-Sample $macPath ($mac + $bad)
    Assert-Archive $macPath 'Non-runtime|Unexpected documentation|outside the macOS application'
  }
  foreach ($bad in @(
    'assets/flutter_assets/packages/example/index.html', 'androidTest/Runner.apk', 'assets/fixtures/photo.png',
    'META-INF/com/android/build/gradle/signing.jks', 'assets/upload.keystore', 'assets/signing.pk8',
    'assets/flutter_assets/.env', 'assets/flutter_assets/docs/guide.png', 'assets/flutter_assets/app.symbols',
    'assets/flutter_assets/model_test.json', 'assets/cli.exe', 'META-INF/keys/private.p8',
    'META-INF/services/k7.a', 'META-INF/services/k4.a.bak', 'META-INF/services/k9.m',
    'assets/k4.a', 'META-INF/services/test.a', 'META-INF/services/README.md',
    'assets/flutter_assets/abc_vector_test.xml', 'lib/x86_64/nested/libapp.so',
    'assets/flutter_assets/packages/flutter_driver/asset.json', 'assets/flutter_assets/packages/flutter_test/icon.png'
  )) {
    New-Sample $apkPath ($apk + $bad)
    Assert-Archive $apkPath ([regex]::Escape($bad))
  }
  foreach ($bad in '../evil', '/tmp/evil', 'C:\evil', 'assets//evil', 'assets/./evil', 'a/../b', 'tests./a', 'test /a') {
    New-Sample $apkPath ($apk + $bad)
    Assert-Archive $apkPath 'Invalid archive path'
  }
  New-Sample $winPath ($windows + 'DATA\APP.SO')
  Assert-Archive $winPath 'Duplicate archive path'
  New-Sample $apkPath ($apk + 'classes.dex')
  Assert-Archive $apkPath 'Duplicate archive path'
  New-Sample $apkPath ($apk + 'lib/x86_64/libapp.so')
  Assert-Archive $apkPath 'one supported Android release ABI'
  New-Sample $apkPath $apk -Empty 'classes.dex'
  Assert-Archive $apkPath 'Missing or empty runtime file: classes.dex'
  New-Sample $macPath $mac -Empty "${contents}Frameworks/nai_png_codec.framework/Versions/A/nai_png_codec"
  Assert-Archive $macPath 'Missing or empty runtime file: .*nai_png_codec'
  New-Sample $winPath ($windows -cne 'nai_png_codec.dll')
  Assert-Archive $winPath 'Missing or empty runtime file: nai_png_codec.dll'
  New-Sample $macPath ($mac -cne "${contents}MacOS/Aaalice NAI Launcher")
  Assert-Archive $macPath 'macOS application executable'
  New-Sample $macPath ($mac -cne "${contents}_CodeSignature/CodeResources")
  Assert-Archive $macPath 'Missing or empty runtime file: .*CodeResources'
  New-Sample $winPath ($windows -cne 'nai_launcher_mcp.exe')
  Assert-Archive $winPath 'Missing or empty runtime file: nai_launcher_mcp.exe'
  foreach ($manifest in 'NativeAssetsManifest.json', 'FontManifest.json') {
    New-Sample $winPath ($windows -cne "data/flutter_assets/$manifest")
    Assert-Archive $winPath "Missing or empty runtime file: .*$manifest"
    New-Sample $macPath $mac -Empty "$macAssets$manifest"
    Assert-Archive $macPath "Missing or empty runtime file: .*$manifest"
    New-Sample $apkPath ($apk -cne "assets/flutter_assets/$manifest")
    Assert-Archive $apkPath "Missing or empty runtime file: .*$manifest"
  }
  New-Sample $winPath $windows -Empty 'data/flutter_assets/assets/data/opencc/TSCharacters.txt'
  Assert-Archive $winPath 'Missing or empty runtime file: .*TSCharacters.txt'
  New-Sample $winPath ($windows -cne 'data/flutter_assets/assets/icons/ai_brands/LICENSE')
  Assert-Archive $winPath 'Missing or empty runtime file: .*ai_brands/LICENSE'
  foreach ($icon in 'Icon.png','app_icon.ico','tray_icon.png','LICENSE') {
    New-Sample $winPath ($windows -cne "data/flutter_assets/assets/icons/$icon")
    Assert-Archive $winPath "Missing or empty runtime file: .*icons/$icon"
  }
  New-Sample $winPath $windows -DatabaseSize 134
  Assert-Archive $winPath 'smaller than a SQLite page'
  New-Sample $winPath @()
  Assert-Archive $winPath 'no runtime files'
  [IO.File]::WriteAllBytes($winPath, [byte[]](1, 2, 3))
  Assert-Archive $winPath 'OpenRead'
  $other = Join-Path $scratch 'Unsupported.exe'
  [IO.File]::WriteAllBytes($other, [byte[]](0))
  Assert-Archive $other 'Expected a single'
  Write-Host "PASS: $passed offline runtime archive checks; all inputs unchanged."
} finally {
  Remove-Item -LiteralPath $scratch -Recurse -Force
}
