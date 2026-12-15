#requires -Version 7.0
# Inspect the final artifact, never extract or rewrite it. Signatures, hashes,
# the Windows manifest and the database contents have separate release checks.
[CmdletBinding()]
param(
  [Parameter(Mandatory)]
  [ValidateNotNullOrEmpty()]
  [string]$Path,
  [switch]$UniversalAndroid
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-RuntimeEntry {
  param([string]$Name, [IO.Compression.ZipArchiveEntry]$Entry)

  # R8 renames ServiceLoader interfaces, e.g. META-INF/services/k4.a. These
  # are UTF-8 provider names, not static libraries. Validate before allowing.
  if ($isApk -and $Name -cmatch '^META-INF/services/[A-Za-z][0-9]+\.[acmo]$') {
    if ($Entry.Length -lt 1 -or $Entry.Length -gt 16384) { throw "Invalid service descriptor: $Name" }
    $reader = [IO.StreamReader]::new($Entry.Open(), [Text.UTF8Encoding]::new($false, $true), $false)
    try {
      $found = $false
      while ($null -ne ($line = $reader.ReadLine())) {
        $provider = ($line -split '#', 2)[0].Trim()
        if (!$provider) { continue }
        if ($provider -cnotmatch '^[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*$') {
          throw "Invalid service descriptor: $Name"
        }
        $found = $true
      }
      if (!$found) { throw "Invalid service descriptor: $Name" }
    } finally { $reader.Dispose() }
    return
  }

  # Signed APK metadata and the AppCompat vector compatibility check ship at runtime.
  if ($isApk -and ($Name -cmatch '^META-INF/com/android/build(?:/gradle(?:/app-metadata\.properties)?)?$' -or
      $Name -cmatch '^res/drawable(?:-[\w-]+)?/abc_vector_test\.xml$')) { return }

  # Check complete segments, including empty directory records. Do not match
  # substrings such as 'latest', 'testament', 'CodeResources' or 'packages'.
  if ($Name -match '(?ix)(^|/)(
      tests? | test_driver | flutter_driver | flutter_test | integration_tests? | androidTest | unitTests? | RunnerTests |
      __tests__ | testdata | test[_-]fixtures | fixtures? | mocks? | goldens? |
      benchmarks? | coverage | docs? | documentation | examples? | samples? | demos? |
      dev | devtools | tools? | scripts? | node_modules | build | debug | logs? | caches? |
      __pycache__ | \.git | \.github | \.svn | \.idea | \.vscode | \.gradle | \.dart_tool |
      \.cache | \.tmp | tmp | secrets? | credentials | keystores? |
      [^/]+\.(dsym|xctest|xcworkspace|xcodeproj)
    )(/|$)') {
    throw "Non-runtime directory in archive: $Name"
  }

  # The model picker uses this specific icon. CLAUDE files elsewhere remain forbidden.
  if ($Name.EndsWith('/flutter_assets/assets/icons/ai_brands/claude-color.png', [StringComparison]::Ordinal)) { return }

  $leaf = $Name.Substring($Name.LastIndexOf('/') + 1)
  if ($leaf -match '(?ix)^(?:
      \.env(?:\..*)? | \.git(?:keep|ignore|attributes|modules) | \.DS_Store | Thumbs\.db |
      (?:local|gradle|key|keystore|signing)\.properties | id_(?:rsa|ed25519|ecdsa|dsa) |
      (?:secrets?|credentials|client[_-]?secrets?|service[_-]?accounts?|private[_-]?keys?)(?:[._-].*)? |
      (?:pubspec|package-lock|package|analysis_options|l10n|CMakeLists|Podfile|Gemfile)(?:\..*)? |
      (?:README|CHANGELOG|CONTRIBUTING|AUTHORS|RELEASE[_-]?NOTES|AGENTS|CLAUDE|spike)(?:[._-].*)? |
      (?:dart|flutter|gen_snapshot|adb|cmake|ninja|gradlew|makensis)(?:\.exe)? |
      kernel_blob\.bin | (?:vm|isolate)_snapshot_data | mapping\.txt
    )$' -or
    $leaf -match '(?i)(^|[._-])(?:tests?|spec|samples?|examples?|fixtures?|benchmarks?|debug)(?:[._-]|$)' -or
    $leaf -match '(?ix)\.(?:
      pem|key|p8|pk8|p12|pfx|jks|keystore|bks|kdbx|ppk|mobileprovision|
      pdb|ilk|exp|lib|obj|o|a|dwarf|dmp|sym|symbols|bcsymbolmap|map|log|tmp|bak|cache|
      dart|dill|arb|py|pyc|sh|ps1|psm1|bat|cmd|rb|java|kt|kts|gradle|groovy|cs|rs|swift|
      c|cc|cpp|cxx|m|mm|cmake|sln|vcxproj|yaml|yml|lock|ts|tsx|jsx|csv|
      zip|7z|rar|tar|tgz|apk|aab|dmg|msi
    )(?:\.(?:bak|gz|zip))?$') {
    throw "Non-runtime file in archive: $Name"
  }

  # Preserve legal notices (including the two DLSS license texts), OpenCC and
  # the HTML served by the model editor and the WebView runtime package.
  if ($leaf -match '\.(txt|md|markdown|mdx|rst|adoc|pdf|docx?|rtf|html?)$' -and
      $leaf -notmatch '^(?:(?:[\w.-]+[._-])?(?:licen[cs]es?|notices?|copying|copyright|ofl|third[_-]?party[_-]?notices?)(?:[._-][\w.-]+)?)\.(?:txt|md|html?)$' -and
      $Name -notmatch '(^|/)licenses/(NVIDIA-DLSS|dlss-com)\.txt$' -and
      $Name -notmatch '/flutter_assets/(?:assets/data/opencc/TSCharacters\.txt|assets/model3d_editor/editor\.html|packages/flutter_inappwebview/assets/t_rex_runner/t-rex\.html)$') {
    throw "Unexpected documentation in archive: $Name"
  }
}

function Assert-RequiredFiles {
  param([string]$Prefix, [string[]]$Files)
  foreach ($file in $Files) {
    $key = $Prefix + $file
    if (!$lengths.ContainsKey($key) -or $lengths[$key] -le 0) {
      throw "Missing or empty runtime file: $key"
    }
  }
}

$item = Get-Item -LiteralPath $Path -Force
if ($item -isnot [IO.FileInfo] -or $item.Extension -notin '.zip', '.apk') {
  throw 'Expected a single .zip or .apk file.'
}
$isApk = $item.Extension -eq '.apk'
if ($UniversalAndroid -and !$isApk) { throw '-UniversalAndroid requires an APK.' }
# Android resource names may differ only by case. Desktop packages must also
# unpack unambiguously on a default case-insensitive Windows or macOS volume.
$comparer = if ($isApk) { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase }
$seen = [Collections.Generic.HashSet[string]]::new($comparer)
$lengths = [Collections.Generic.Dictionary[string,long]]::new($comparer)
$archive = [IO.Compression.ZipFile]::OpenRead($item.FullName)
try {
  foreach ($entry in $archive.Entries) {
    $name = $entry.FullName.Replace('\', '/').Normalize()
    $directory = $name.EndsWith('/')
    if ($directory) { $name = $name.Substring(0, $name.Length - 1) }
    if (!$name -or $name -match '(^/|//|[:\x00-\x1f\x7f]|[ .](/|$))' -or
        ($directory -and ($entry.Length -ne 0 -or $name.EndsWith('/')))) {
      throw "Invalid archive path: $name"
    }
    if (!$seen.Add($name)) { throw "Duplicate archive path: $name" }
    # AppleDouble files use the represented name, not the ._ prefix, for
    # policy matching. Check them together with the macOS bundle below.
    if ($isApk -or $directory -or !$name.StartsWith('__MACOSX/', [StringComparison]::Ordinal)) {
      Assert-RuntimeEntry $name $entry
    }
    if (!$directory) { $lengths.Add($name, $entry.Length) }
  }
} finally {
  $archive.Dispose()
}
if (!$lengths.Count) { throw 'Archive has no runtime files.' }

$bundle = 'Love for NAI.app'
$contents = "$bundle/Contents/"
if ($isApk) {
  $platform = 'Android'
  $assets = 'assets/flutter_assets/'
  Assert-RequiredFiles '' @('AndroidManifest.xml', 'classes.dex', 'resources.arsc')
  $supported = [string[]]@('arm64-v8a', 'armeabi-v7a', 'x86_64')
  $abis = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($name in $lengths.Keys) {
    if ($name -cmatch '^lib/([^/]+)/[^/]+\.so$') {
      if ($Matches[1] -cnotin $supported) { throw "Unsupported Android ABI: $name" }
      [void]$abis.Add($Matches[1])
    } elseif ($name -match '^lib/|\.(exe|dll|dylib)$|\.app/Contents/') {
      throw "Unexpected native payload in APK: $name"
    }
  }
  if ($UniversalAndroid) {
    if (!$abis.SetEquals($supported)) { throw 'Universal APK requires arm64-v8a, armeabi-v7a and x86_64.' }
  } elseif ($abis.Count -ne 1) {
    throw 'Expected one supported Android release ABI.'
  }
  foreach ($abi in $abis) {
    Assert-RequiredFiles "lib/$abi/" @('libflutter.so', 'libapp.so', 'libnai_png_codec.so')
  }
} elseif ($lengths.ContainsKey($contents + 'Info.plist')) {
  $platform = 'macOS'
  $assets = $contents + 'Frameworks/App.framework/Versions/A/Resources/flutter_assets/'
  foreach ($name in $lengths.Keys) {
    if ($name.StartsWith($contents, [StringComparison]::Ordinal)) { continue }
    # ditto --sequesterRsrc puts AppleDouble records alongside the .app.
    # Check the represented name too; metadata is not a second payload root.
    if ($name -cmatch '^__MACOSX/(.*/)?\._([^/]+)$') {
      $original = [string]$Matches[1] + $Matches[2]
      if ($original -cin $bundle, $contents.TrimEnd('/') -or
          $original.StartsWith($contents, [StringComparison]::Ordinal)) {
        Assert-RuntimeEntry $original
        continue
      }
    }
    throw "Unexpected file outside the macOS application: $name"
  }
  Assert-RequiredFiles $contents @(
    'Info.plist', 'MacOS/nai_launcher_mcp', '_CodeSignature/CodeResources',
    'Frameworks/App.framework/Versions/A/App',
    'Frameworks/nai_png_codec.framework/Versions/A/nai_png_codec',
    'Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS'
  )
  # The workflow renames the .app, not the executable named in Info.plist.
  $executables = @('Aaalice NAI Launcher', 'Love for NAI', 'nai_launcher')
  if (!($executables | Where-Object { $lengths["${contents}MacOS/$_"] -gt 0 })) {
    throw 'Missing or empty macOS application executable.'
  }
} else {
  $platform = 'Windows'
  $assets = 'data/flutter_assets/'
  $executables = @('nai_launcher.exe', 'nai_launcher_mcp.exe', 'aaalice_dlss_probe.exe', 'aaalice_dlss_worker.exe')
  foreach ($name in $lengths.Keys) {
    if ($name -in $executables -or $name -in 'app_files_manifest.json', 'data/icudtl.dat', 'data/app.so' -or
        $name -match '^(?:[^/]+\.dll|licenses/(?:NVIDIA-DLSS|dlss-com)\.txt|data/flutter_assets/.+)$' -or
        $name -match '^(?:licenses/(?:[^/]+/)*)?(?:licen[sc]es?|(?:third[-_]party[-_])?notices?|copying|ofl)(?:\.(?:txt|md))?$') {
      continue
    }
    throw "Unexpected Windows payload: $name"
  }
  Assert-RequiredFiles '' ($executables + @(
    'app_files_manifest.json', 'flutter_windows.dll', 'aaalice_nvngx.dll', 'nai_png_codec.dll',
    'data/icudtl.dat', 'data/app.so', 'licenses/NVIDIA-DLSS.txt', 'licenses/dlss-com.txt'
  ))
}

Assert-RequiredFiles $assets @(
  'AssetManifest.bin', 'FontManifest.json', 'NativeAssetsManifest.json', 'NOTICES.Z',
  'assets/databases/manifest.json', 'assets/databases/tag_catalog.db',
  'assets/icons/LICENSE', 'assets/icons/Icon.png', 'assets/icons/app_icon.ico', 'assets/icons/tray_icon.png',
  'assets/data/opencc/TSCharacters.txt', 'assets/data/opencc/LICENSE', 'assets/icons/ai_brands/LICENSE',
  'assets/data/tokenizers/qwen35_bpe.txt.gz', 'assets/data/tokenizers/t5_spiece.model',
  'assets/model3d_editor/editor.html', 'assets/model3d_editor/editor.js', 'assets/model3d_editor/mannequin.js'
)
if ($lengths[$assets + 'assets/databases/tag_catalog.db'] -lt 512) {
  throw 'Bundled tag_catalog.db is smaller than a SQLite page; check for an LFS pointer.'
}
Write-Host "Verified $platform runtime archive: $($item.Name) ($($lengths.Count) files)."
