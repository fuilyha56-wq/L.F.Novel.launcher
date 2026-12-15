# Shared by the LFN packager and portable verifier. Dot-source only; no build steps.
function Get-LfnRequiredRuntime {
  @(
    'nai_launcher.exe', 'nai_launcher_mcp.exe', 'flutter_windows.dll',
    'aaalice_dlss_probe.exe', 'aaalice_dlss_worker.exe', 'aaalice_nvngx.dll',
    'licenses/NVIDIA-DLSS.txt', 'licenses/dlss-com.txt',
    'sqlite3.dll', 'onnxruntime.dll', 'nai_png_codec.dll', 'super_native_extensions.dll',
    'libmpv-2.dll', 'd3dcompiler_47.dll', 'libEGL.dll', 'libGLESv2.dll',
    'vk_swiftshader.dll', 'vulkan-1.dll', 'zlib.dll',
    'data/icudtl.dat', 'data/app.so', 'data/flutter_assets/AssetManifest.bin',
    'data/flutter_assets/FontManifest.json', 'data/flutter_assets/NativeAssetsManifest.json',
    'data/flutter_assets/NOTICES.Z', 'data/flutter_assets/assets/databases/tag_catalog.db',
    'data/flutter_assets/assets/databases/manifest.json', 'data/flutter_assets/assets/icons/ai_brands/LICENSE',
    'data/flutter_assets/assets/icons/LICENSE', 'data/flutter_assets/assets/icons/Icon.png',
    'data/flutter_assets/assets/icons/app_icon.ico', 'data/flutter_assets/assets/icons/tray_icon.png',
    'data/flutter_assets/assets/data/opencc/TSCharacters.txt', 'data/flutter_assets/assets/data/opencc/LICENSE',
    'data/flutter_assets/assets/data/tokenizers/qwen35_bpe.txt.gz', 'data/flutter_assets/assets/data/tokenizers/t5_spiece.model',
    'data/flutter_assets/assets/model3d_editor/editor.html', 'data/flutter_assets/assets/model3d_editor/editor.js',
    'data/flutter_assets/assets/model3d_editor/mannequin.js'
  )
}

function Test-LfnRuntimePath([string]$Path) {
  # Paths are relative, slash-normalized and independently constrained to an
  # entry in this build's CMake install manifest (except the explicit extras).
  if ($Path -match '(^|/)(\.|/)|[\\:*?"<>|\x00-\x1f]|[. ](/|$)' -or
      $Path -match '(?ix)(^|[./_-])(
        tests?|testing|testdata|flutter_driver|fixtures?|mocks?|spec|benchmarks?|examples?|samples?|demos?|spike|
        docs?|documentation|readme|changelog|build|debug|dev|devtools|tools?|scripts?|caches?|logs?|
        secrets?|credentials?|private|keystores?|service[_-]?accounts?|signing|private[_-]?keys?
      )([./_-]|$)') {
    return $false
  }
  if ($Path -match '^(nai_launcher(_mcp)?|aaalice_dlss_(probe|worker))\.exe$' -or
      $Path -match '^[^/]+\.dll$' -or $Path -match '^data/(app\.so|icudtl\.dat)$' -or
      $Path -match '^licenses/(NVIDIA-DLSS|dlss-com)\.txt$' -or
      $Path -match '^(licenses/(.*/)?)?(licen[sc]e|notice|ofl|copying)(\.txt)?$') {
    return $true
  }
  if ($Path -notmatch '^data/flutter_assets/(.+)$') { return $false }
  $asset = $Matches[1]
  return (
    $asset -match '^(AssetManifest\.bin|FontManifest\.json|NativeAssetsManifest\.json|NOTICES\.Z)$' -or
    $asset -match '^fonts/.+\.(ttf|otf)$|^shaders/.+\.frag$' -or
    $asset -match '^assets/icons/(LICENSE|ai_brands/LICENSE|.+\.(ico|png|webp|svg))$|^assets/sounds/.+\.(mp3|ogg|wav)$' -or
    $asset -match '^assets/databases/(manifest\.json|tag_catalog\.db)$' -or
    $asset -match '^assets/data/[^/]+\.json$|^assets/data/opencc/(LICENSE|TSCharacters\.txt)$' -or
    $asset -match '^assets/data/tokenizers/[^/]+\.(model|txt\.gz)$' -or
    $asset -match '^assets/model3d_editor/(editor\.html|editor\.js|mannequin\.js|vendor/.+\.js)$' -or
    $asset -match '^packages/flutter_inappwebview/assets/t_rex_runner/t-rex\.(html|css)$' -or
    $asset -match '^packages/.+\.(ttf|otf|png|webp|svg|frag|json)$'
  )
}

function Assert-LfnSourceFile([string]$Root, [string]$Relative) {
  $current = $Root
  foreach ($component in $Relative.Split('/')) {
    $current = [IO.Path]::Combine($current, $component)
    if ([IO.File]::GetAttributes($current) -band [IO.FileAttributes]::ReparsePoint) {
      throw "Linked Windows runtime path: $current"
    }
  }
  $item = [IO.FileInfo]::new($current)
  if (!$item.Exists -or $item.Length -eq 0) {
    throw "Missing or empty Windows runtime file: $current"
  }
}

function Copy-LfnWindowsRuntime([string]$Root, [string]$Destination) {
  $prefix = 'build/windows/x64/runner/Release'
  $bundle = Join-Path $Root $prefix
  $installList = 'build/windows/x64/install_manifest.txt'
  $pluginList = 'windows/flutter/generated_plugins.cmake'
  $nativeList = 'data/flutter_assets/NativeAssetsManifest.json'
  foreach ($required in $installList, $pluginList, "$prefix/$nativeList") {
    Assert-LfnSourceFile $Root $required
  }

  # install(DIRECTORY native_assets/...) also sees old hook outputs. Only the
  # current Flutter windows_x64 native-assets map may select a hook library.
  $native = Get-Content -LiteralPath (Join-Path $bundle $nativeList) -Raw -Encoding UTF8 |
    ConvertFrom-Json -AsHashtable
  $hooks = @{}
  foreach ($entry in $native['native-assets']['windows_x64'].Values) {
    if ($entry[0] -cne 'absolute') { continue } # system, executable or process lookup
    if ($entry.Count -ne 2 -or $entry[1] -notmatch '^[^/\\]+\.dll$' -or
        -not (Test-LfnRuntimePath $entry[1])) { throw 'Invalid native Windows runtime asset.' }
    $hooks[$entry[1]] = $true
  }
  if (!$hooks.ContainsKey('nai_png_codec.dll')) { throw 'Missing Windows native asset: nai_png_codec.dll' }

  # Never enumerate runner/Release recursively. INSTALL can leave old plugins,
  # test binaries and the previous updater manifest in that directory.
  $files = @{}
  foreach ($line in Get-Content -LiteralPath (Join-Path $Root $installList) -Encoding UTF8) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    if (![IO.Path]::IsPathFullyQualified($line) -or $line -match '(^|[\\/])\.\.([\\/]|$)') {
      throw "Invalid CMake install path: $line"
    }
    $path = [IO.Path]::GetRelativePath($bundle, $line).Replace('\', '/')
    if ([IO.Path]::IsPathRooted($path) -or $path -match '^\.\.(/|$)') {
      throw "CMake install path outside the current Release tree: $line"
    }
    if (!(Test-LfnRuntimePath $path)) { continue }
    if ($path -match '^[^/]+\.dll$' -and !$hooks.ContainsKey($path) -and
        (Test-Path -LiteralPath (Join-Path $Root "build/native_assets/windows/$path"))) { continue }
    $files[$path] = $true
  }

  # The runner target is already at its destination. MCP is compiled after
  # INSTALL. The NuGet target can independently copy WebView2Loader.dll.
  $files['nai_launcher.exe'] = $true
  $files['nai_launcher_mcp.exe'] = $true
  $loader = 'WebView2Loader.dll'
  $nugetLoader = "build/windows/x64/packages/Microsoft.Web.WebView2/runtimes/win-x64/native/$loader"
  if (!$files.ContainsKey($loader) -and (Test-Path -LiteralPath (Join-Path $Root $nugetLoader))) {
    Assert-LfnSourceFile $Root $nugetLoader
    [IO.File]::Copy((Join-Path $Root $nugetLoader), (Join-Path $Destination $loader))
  }

  # Check the generated plugin targets in addition to (not instead of) the
  # actual installed DLLs, which include sidecars and optional FFI libraries.
  $plugins = Get-Content -LiteralPath (Join-Path $Root $pluginList) -Raw -Encoding UTF8
  if ($plugins -notmatch 'list\(APPEND\s+FLUTTER_PLUGIN_LIST\s+([\w\s]+)\)') {
    throw 'No generated Windows plugin targets found.'
  }
  $targets = $Matches[1].Trim() -split '\s+' | ForEach-Object { "${_}_plugin.dll" }
  foreach ($required in (Get-LfnRequiredRuntime) + @($targets) + @($hooks.Keys)) {
    if (!$files.ContainsKey($required)) { throw "Missing CMake runtime entry: $required" }
  }
  foreach ($path in $files.Keys) {
    Assert-LfnSourceFile $Root "$prefix/$path"
    $to = Join-Path $Destination $path
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($to))
    [IO.File]::Copy((Join-Path $bundle $path), $to)
  }
}
