param(
  [string]$Version,
  [switch]$SkipFlutterBuild,
  [ValidateSet("Debug", "Release")]
  [string]$BuildMode = "Release",
  [switch]$PortableOnly,
  [string]$DistDir = "dist",
  [switch]$LfnRelease
)

$ErrorActionPreference = 'Stop'

function Get-PubspecVersion {
  $match = Select-String -Path "pubspec.yaml" -Pattern '^version:\s*(.+)$'
  if (-not $match) {
    throw "pubspec.yaml does not contain a version field."
  }
  return $match.Matches[0].Groups[1].Value.Trim()
}

function Get-ToolPath {
  param(
    [string]$Name,
    [string[]]$FallbackPaths = @()
  )

  $command = Get-Command $Name -ErrorAction SilentlyContinue
  if ($command) {
    return $command.Source
  }

  foreach ($path in $FallbackPaths) {
    if (Test-Path -LiteralPath $path) {
      return $path
    }
  }

  throw "$Name was not found. Install NSIS or add it to PATH."
}

function Invoke-CheckedCommand {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Command,
    [string[]]$Arguments = @()
  )

  $global:LASTEXITCODE = 0
  & $Command @Arguments
  if ($LASTEXITCODE -ne 0) {
    $display = if ($Arguments.Count -gt 0) {
      "$Command $($Arguments -join ' ')"
    } else {
      $Command
    }
    throw "$display failed with exit code $LASTEXITCODE."
  }
}

function Assert-WindowsFlutterRuntime {
  param([string]$BundlePath)

  foreach ($required in @(
      'lfn_launcher.exe',
      'lfn_launcher_mcp.exe',
      'flutter_windows.dll',
      'data/icudtl.dat'
    )) {
    $path = Join-Path $BundlePath $required
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
      throw "Windows Flutter runtime file was not found: $path"
    }
    if ((Get-Item -LiteralPath $path).Length -le 0) {
      throw "Windows Flutter runtime file is empty: $path"
    }
  }

  $flutterAssetsPath = Join-Path $BundlePath 'data/flutter_assets'
  $flutterAssets = @(
    if (Test-Path -LiteralPath $flutterAssetsPath -PathType Container) {
      Get-ChildItem -LiteralPath $flutterAssetsPath -File -Recurse |
        Where-Object { $_.Length -gt 0 }
    }
  )
  if ($flutterAssets.Count -eq 0) {
    throw "Windows Flutter assets directory does not contain any non-empty files: $flutterAssetsPath"
  }
}

$root = Resolve-Path (Join-Path $PSScriptRoot "..")
Set-Location $root

if ([string]::IsNullOrWhiteSpace($Version)) {
  $Version = Get-PubspecVersion
}

$distPath = Join-Path $root $DistDir
$buildPath = Join-Path $root "build/windows/x64/runner/$BuildMode"
$nsisScript = Join-Path $root "installer/windows/lfn_launcher.nsi"
$portablePath = Join-Path $distPath "NAI_Launcher_Windows_${Version}_Portable.zip"
$installerPath = Join-Path $distPath "NAI_Launcher_Windows_${Version}_Setup.exe"

# LFN uses a fresh runtime-only directory for both package formats.
# Keep the legacy naming and layout only for callers without -LfnRelease.
if ($LfnRelease) {
  if ($BuildMode -ne 'Release') { throw 'LFN requires a Windows Release build.' }
  . (Join-Path $PSScriptRoot 'stage_windows_runtime.ps1')
  $portablePath = Join-Path $distPath "LFN_Windows_x64_${Version}_Portable.zip"
  $installerPath = Join-Path $distPath "LFN_Windows_x64_${Version}_Setup.exe"
}

if (-not $SkipFlutterBuild) {
  & (Join-Path $PSScriptRoot "verify_nuget.ps1")
  & (Join-Path $PSScriptRoot "verify_flutter_sources.ps1")
  Invoke-CheckedCommand -Command 'flutter' -Arguments @('pub', 'get', '--enforce-lockfile')
  Invoke-CheckedCommand -Command 'flutter' -Arguments @('gen-l10n')
  Invoke-CheckedCommand -Command 'dart' -Arguments @('run', 'build_runner', 'build')
  $flutterBuildMode = $BuildMode.ToLowerInvariant()
  Invoke-CheckedCommand -Command 'flutter' -Arguments @('build', 'windows', "--$flutterBuildMode")
  & (Join-Path $PSScriptRoot "build_mcp_cli.ps1") `
    -OutputPath (Join-Path $buildPath "lfn_launcher_mcp.exe")
}

function New-WindowsPackage([string]$BundlePath) {
  Assert-WindowsFlutterRuntime -BundlePath $BundlePath

  # 便携版更新使用该清单区分应用文件与用户放在程序目录中的个人文件。
  $filesManifestPath = Join-Path $BundlePath 'app_files_manifest.json'
  if (Test-Path -LiteralPath $filesManifestPath) {
    Remove-Item -LiteralPath $filesManifestPath -Force
  }
  $managedFiles = Get-ChildItem -LiteralPath $BundlePath -File -Recurse -Force:$LfnRelease |
    ForEach-Object {
      $_.FullName.Substring($BundlePath.Length).TrimStart([char[]]@('\', '/'))
    } |
    Sort-Object
  [ordered]@{
    schemaVersion = 1
    version = $Version
    files = @($managedFiles)
  } |
    ConvertTo-Json -Depth 4 |
    Set-Content -LiteralPath $filesManifestPath -Encoding UTF8

  if ($LfnRelease) {
    & (Join-Path $PSScriptRoot 'verify_windows_portable_package.ps1') `
      -DirectoryPath $BundlePath -ExpectedVersion $Version -LfnRelease
  }
  New-Item -ItemType Directory -Force -Path $distPath | Out-Null
  if (Test-Path -LiteralPath $portablePath) {
    Remove-Item -LiteralPath $portablePath -Force
  }
  if ($LfnRelease) {
    [IO.Compression.ZipFile]::CreateFromDirectory($BundlePath, $portablePath)
  } else {
    Compress-Archive -Path (Join-Path $BundlePath '*') -DestinationPath $portablePath -Force
  }
  Write-Host "Created Windows portable package: $portablePath"

  if ($PortableOnly) { return }

  $makensis = Get-ToolPath `
    -Name 'makensis.exe' `
    -FallbackPaths @(
      "${env:ProgramFiles(x86)}/NSIS/makensis.exe",
      "${env:ProgramFiles}/NSIS/makensis.exe"
    )
  if (Test-Path -LiteralPath $installerPath) {
    Remove-Item -LiteralPath $installerPath -Force
  }
  Invoke-CheckedCommand -Command $makensis -Arguments @(
    '/INPUTCHARSET'
    'UTF8'
    if ($LfnRelease) {
      '/DAPP_NAME=Love for NAI 启动器'
      '/DPUBLISHER=LFN'
      '/DINSTALL_DIR=$LOCALAPPDATA\Programs\Love for NAI'
    }
    "/DVERSION=$Version"
    "/DSOURCE_DIR=$BundlePath"
    "/DOUT_FILE=$installerPath"
    $nsisScript
  )
  if (-not (Test-Path -LiteralPath $installerPath)) {
    throw "NSIS did not produce installer: $installerPath"
  }
  Write-Host "Created Windows installer: $installerPath"
}

if (!$LfnRelease) {
  New-WindowsPackage $buildPath
  return
}

# Both ZipFile and NSIS File /r must see the same fresh, verified directory.
$stage = Join-Path $root "tool/.tmp/lfn-win-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $stage | Out-Null
try {
  Copy-LfnWindowsRuntime -Root $root.Path -Destination $stage
  New-WindowsPackage $stage
} finally {
  Remove-Item -LiteralPath $stage -Recurse -Force
}
