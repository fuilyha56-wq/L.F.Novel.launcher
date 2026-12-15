# Local only. Run the production scripts in a disposable project with text
# stand-ins for binaries and an in-process NSIS argument/source recorder.
$ErrorActionPreference = 'Stop'
$project = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
$fixture = Join-Path $project "tool/.tmp/lfn win-$([guid]::NewGuid().ToString('N'))"
$cmake = Join-Path $fixture 'build/windows/x64'
$release = Join-Path $cmake 'runner/Release'
$install = Join-Path $cmake 'install_manifest.txt'
$packager = Join-Path $fixture 'scripts/package_windows_release.ps1'
$verify = Join-Path $fixture 'scripts/verify_windows_portable_package.ps1'
$ver = '4.4.2-beta.1+49'
$zip = Join-Path $fixture "dist/LFN_Windows_x64_${ver}_Portable.zip"
$setup = Join-Path $fixture "dist/LFN_Windows_x64_${ver}_Setup.exe"
$assets = 'data/flutter_assets'
$native = "$assets/NativeAssetsManifest.json"
$hookMap = '{"format-version":[1,0,0],"native-assets":{"windows_x64":{"package:nai_png_codec/nai_png_codec.dart":["absolute","nai_png_codec.dll"],"package:fixture/plugin.dart":["absolute","new_codec.dll"],"system":["system","user32.dll"]}}}'

function Write-Fixture([string]$Path, [string]$Text = 'runtime') {
  [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
  [IO.File]::WriteAllText($Path, $Text)
}
function Assert([bool]$Condition, [string]$Label) {
  if (!$Condition) { throw $Label }
}
function Assert-Clean {
  $tmp = Join-Path $fixture 'tool/.tmp'
  Assert (@(Get-ChildItem -LiteralPath $tmp -Force).Count -eq 0) 'Staging directory leaked'
  Assert ([IO.File]::ReadAllText((Join-Path $release 'app_files_manifest.json')) -ceq 'old') 'Source manifest modified'
}
function Reject([scriptblock]$Action, [string]$Reason) {
  $failure = $null
  try { & $Action } catch { $failure = $_.Exception.Message }
  if (!$failure -or $failure -notmatch $Reason) { throw "Expected $Reason; got '$failure'" }
  Assert-Clean
}
function Invoke-FakeNSIS {
  if ($failInstaller) { throw 'Simulated installer failure' }
  $source = ($args -like '/DSOURCE_DIR=*') -replace '^/DSOURCE_DIR=', ''
  $output = ($args -like '/DOUT_FILE=*') -replace '^/DOUT_FILE=', ''
  Assert ($source.Count -eq 1 -and $output.Count -eq 1) 'Wrong NSIS arguments'
  $source = $source[0]
  Assert ([IO.Path]::GetRelativePath($fixture, $source).Replace('\','/') -match '^tool/\.tmp/lfn-win-\w+$') 'NSIS used the raw build'
  $names = foreach ($file in Get-ChildItem -LiteralPath $source -Recurse -File -Force) {
    [IO.Path]::GetRelativePath($source, $file.FullName).Replace('\','/')
  }
  Write-Fixture $output[0] ($names | ConvertTo-Json)
}
function Invoke-Package([switch]$PortableOnly) {
  function Get-Command {
    [CmdletBinding()] param([string]$Name)
    if ($Name -cne 'makensis.exe') { throw "Unexpected tool: $Name" }
    return @{ Source = 'Invoke-FakeNSIS' }
  }
  & $packager -Version $ver -SkipFlutterBuild -LfnRelease -PortableOnly:$PortableOnly
}

$runtime = @(
  'aaalice_dlss_probe.exe', 'aaalice_dlss_worker.exe', 'aaalice_nvngx.dll',
  'licenses/NVIDIA-DLSS.txt', 'licenses/dlss-com.txt', 'licenses/fonts/allura/OFL.txt',
  'flutter_windows.dll', 'onnxruntime.dll', 'sqlite3.dll', 'super_native_extensions.dll',
  'libmpv-2.dll', 'd3dcompiler_47.dll', 'libEGL.dll', 'libGLESv2.dll', 'vk_swiftshader.dll',
  'vulkan-1.dll', 'zlib.dll', 'dartjni.dll', 'new_codec.dll', 'nai_png_codec.dll',
  'flutter_inappwebview_windows_plugin.dll', 'extra_plugin.dll', 'future_sidecar.dll',
  'data/icudtl.dat', 'data/app.so', "$assets/AssetManifest.bin", "$assets/FontManifest.json",
  $native, "$assets/NOTICES.Z", "$assets/fonts/watermark/Allura-Regular.ttf",
  "$assets/shaders/ink_sparkle.frag", "$assets/assets/data/opencc/TSCharacters.txt",
  "$assets/assets/data/opencc/LICENSE", "$assets/assets/data/tokenizers/qwen35_bpe.txt.gz",
  "$assets/assets/data/tokenizers/t5_spiece.model", "$assets/assets/databases/tag_catalog.db",
  "$assets/assets/databases/manifest.json", "$assets/assets/model3d_editor/editor.html",
  "$assets/assets/model3d_editor/editor.js", "$assets/assets/model3d_editor/vendor/three.core.min.js",
  "$assets/assets/model3d_editor/mannequin.js", "$assets/assets/icons/ai_brands/LICENSE",
  "$assets/assets/icons/LICENSE", "$assets/assets/icons/Icon.png", "$assets/assets/icons/app_icon.ico", "$assets/assets/icons/tray_icon.png",
  "$assets/packages/flutter_inappwebview/assets/t_rex_runner/t-rex.html",
  "$assets/packages/flutter_inappwebview/assets/t_rex_runner/t-rex.css"
)
# Deliberately include contaminants in INSTALL as well as unrelated leftovers.
$excluded = @(
  'README.md', 'tests/widget_test.dart', 'docs/guide.html', '.git/config', 'app.pdb', 'debug.dll',
  'smoke_test.dll', 'mock.exe', 'cache/blob.dat', '.env', 'private.pfx', 'oauth.key', 'old.zip',
  'old_hook.dll', "$assets/kernel_blob.bin", "$assets/assets/data/secrets.json", "$assets/assets/data/.gitkeep",
  "$assets/assets/data/opencc/README.txt", "$assets/assets/model3d_editor/spike.html",
  "$assets/packages/pkg/example/asset.png", "$assets/assets/data/test/config.json",
  "$assets/packages/flutter_driver/image.png", "$assets/packages/flutter_test/test_assets.json", 'flutter_driver.dll',
  "$assets/assets/data/service_account.json", "$assets/assets/data/client_secret.json", 'mocks.dll'
)
$extra = @('nai_launcher.exe', 'nai_launcher_mcp.exe', 'WebView2Loader.dll', 'app_files_manifest.json')
$expected = $runtime + $extra
$failInstaller = $false
New-Item -ItemType Directory -Path (Join-Path $fixture 'scripts') | Out-Null
Push-Location $fixture
try {
  foreach ($script in 'package_windows_release.ps1','stage_windows_runtime.ps1','verify_windows_portable_package.ps1') {
    Copy-Item -LiteralPath (Join-Path $project "scripts/$script") -Destination (Join-Path $fixture 'scripts')
  }
  Write-Fixture (Join-Path $fixture 'windows/flutter/generated_plugins.cmake') "list(APPEND FLUTTER_PLUGIN_LIST`n flutter_inappwebview_windows`n extra`n)"
  foreach ($name in $runtime + $excluded + $extra + @('obsolete_plugin.dll', "$assets/assets/data/stale.json")) {
    Write-Fixture (Join-Path $release $name)
  }
  Write-Fixture (Join-Path $release "$assets/assets/databases/tag_catalog.db") ('x' * 512)
  Write-Fixture (Join-Path $release 'app_files_manifest.json') 'old'
  Write-Fixture (Join-Path $release $native) $hookMap
  Write-Fixture (Join-Path $cmake 'packages/Microsoft.Web.WebView2/runtimes/win-x64/native/WebView2Loader.dll') 'current loader'
  foreach ($dll in 'nai_png_codec.dll', 'new_codec.dll', 'old_hook.dll') {
    Write-Fixture (Join-Path $fixture "build/native_assets/windows/$dll")
  }
  $lines = @($runtime + $excluded | ForEach-Object { (Join-Path $release $_).Replace('\','/') })
  Write-Fixture $install ($lines -join "`n")
  Invoke-Package
  Assert-Clean
  & $verify -ArchivePath $zip -ExpectedVersion $ver
  & (Join-Path $project 'scripts/verify_lfn_runtime_archive.ps1') -Path $zip
  $nsisFiles = [IO.File]::ReadAllText($setup) | ConvertFrom-Json
  $archive = [IO.Compression.ZipFile]::OpenRead($zip)
  try {
    $zipFiles = $archive.Entries.FullName
    Assert (!(Compare-Object $expected $zipFiles -CaseSensitive)) 'Unexpected portable content'
    Assert (!(Compare-Object $zipFiles $nsisFiles -CaseSensitive)) 'NSIS and portable inputs diverged'
    $reader = [IO.StreamReader]::new($archive.GetEntry('WebView2Loader.dll').Open())
    try { Assert ($reader.ReadToEnd() -ceq 'current loader') 'Stale loader copied' } finally { $reader.Dispose() }
  } finally { $archive.Dispose() }
  Write-Host "PASS: $($expected.Count) runtime files; identical ZIP and NSIS inputs; source unchanged."

  $archive = [IO.Compression.ZipFile]::Open($zip, 'Update')
  try { [void]$archive.CreateEntry('tests/tampered.dll') } finally { $archive.Dispose() }
  Reject { & $verify -ArchivePath $zip } 'Unexpected file'
  Reject { & $packager -Version $ver -LfnRelease -SkipFlutterBuild -BuildMode Debug } 'requires a Windows Release'
  Write-Fixture $install ((Join-Path $cmake 'runner/Debug/old.dll') + "`n" + ($lines -join "`n"))
  Reject { Invoke-Package -PortableOnly } 'outside the current Release'
  Write-Fixture $install (($lines -notmatch '/extra_plugin\.dll$') -join "`n")
  Reject { Invoke-Package -PortableOnly } 'Missing CMake runtime entry: extra_plugin'
  Write-Fixture $install (($lines -notmatch '/new_codec\.dll$') -join "`n")
  Reject { Invoke-Package -PortableOnly } 'Missing CMake runtime entry: new_codec'
  Write-Fixture $install ($lines -join "`n")
  Write-Fixture (Join-Path $release $native) ($hookMap.Replace('new_codec.dll','../outside.dll'))
  Reject { Invoke-Package -PortableOnly } 'Invalid native Windows'
  Write-Fixture (Join-Path $release $native) $hookMap
  Write-Fixture (Join-Path $release 'data/app.so') ''
  Reject { Invoke-Package -PortableOnly } 'empty Windows runtime file'
  Write-Fixture (Join-Path $release 'data/app.so')
  if ($IsWindows) {
    $link = Join-Path $release "$assets/assets/icons/redirected"
    $target = Join-Path $fixture 'outside'
    Write-Fixture (Join-Path $target 'outside.png')
    New-Item -ItemType Junction -Path $link -Target $target | Out-Null
    Write-Fixture $install (($lines + (Join-Path $link 'outside.png')) -join "`n")
    Reject { Invoke-Package -PortableOnly } 'Linked Windows runtime'
    Remove-Item -LiteralPath $link -Force
    Write-Fixture $install ($lines -join "`n")
  }
  $failInstaller = $true
  Reject { Invoke-Package } 'Simulated installer failure'
  Invoke-Package -PortableOnly
  Assert-Clean
  Remove-Item -LiteralPath $install
  Reject { Invoke-Package -PortableOnly } 'install_manifest\.txt'
  Write-Host 'PASS: content, paths, plugin/native dependencies, required files and staging cleanup.'

  # A non-LFN invocation must keep the previous file name and work on its own.
  Remove-Item -LiteralPath (Join-Path $fixture 'scripts/stage_windows_runtime.ps1')
  & $packager -Version $ver -PortableOnly -SkipFlutterBuild
  & $verify -ArchivePath (Join-Path $fixture "dist/NAI_Launcher_Windows_${ver}_Portable.zip") -ExpectedVersion $ver
  Write-Host 'PASS: independent legacy portable channel.'
} finally {
  Pop-Location
  Remove-Item -LiteralPath $fixture -Recurse -Force
}
