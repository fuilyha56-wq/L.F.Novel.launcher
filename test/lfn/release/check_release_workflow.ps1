# Run from the repository root with PowerShell 7, Git Bash and Node + js-yaml 4.
# Exercises only local preflight/metadata steps. No checkout, network, signing or upload.
param([string]$Bash = 'bash')
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/../../..").Path
if ($PWD.Path -ne $root) { throw 'Run from the launcher repository root.' }

$workflow = node -e "const fs=require('fs'),yaml=require('js-yaml'); console.log(JSON.stringify(yaml.load(fs.readFileSync('.github/workflows/release.yml','utf8'))))" | ConvertFrom-Json -AsHashtable -Depth 100
if ($LASTEXITCODE -ne 0) { throw 'Install or expose js-yaml 4 through NODE_PATH.' }
function Assert($condition, $description) { if (!$condition) { throw $description } }
function Step($job, $name) {
  $steps = @($job.steps | Where-Object name -CEQ $name)
  Assert ($steps.Count -eq 1) "Expected exactly one step: $name"
  return [scriptblock]::Create($steps[0].run)
}
function Reject([scriptblock]$check, $description) {
  try { & $check } catch { return }
  throw "Expected rejection: $description"
}

$jobs = $workflow.jobs
$publish = $jobs.publish
$pwshCount = 0
$bashCount = 0
foreach ($job in $jobs.Values) {
  foreach ($step in $job.steps) {
    if (!$step.run) { continue }
    $body = $step.run -replace '\$\{\{[^}]+\}\}', 'fixture'
    if ($step.shell -eq 'pwsh' -or (!$step.shell -and $job.name -like 'Build Windows*')) {
      $null = [scriptblock]::Create($body)
      $pwshCount++
    } else {
      & $Bash -n -c $body
      Assert ($LASTEXITCODE -eq 0) "Invalid shell script: $($step.name)"
      $bashCount++
    }
  }
}
Write-Host "PASS: $pwshCount PowerShell and $bashCount Bash steps parse."
Assert ($workflow.on.push.tags[0] -ceq 'v*' -and $workflow.on.workflow_dispatch.inputs.tag.required) 'Missing trigger'
Assert ($workflow.permissions.contents -ceq 'read' -and $publish.permissions.contents -ceq 'write') 'Unexpected permissions'
Assert ($publish.environment -ceq 'lfn-release' -and $publish.steps[0].env.RELEASE_READY -ceq '${{ vars.LFN_RELEASE_READY }}') 'Missing release approval'
$version = '4.4.2-beta.1+49'
$env:VERSION = $version
$env:RELEASE_TAG = 'v4.4.2-beta.1'
$env:GITHUB_REPOSITORY = 'fuilyha56-wq/L.F.Novel.launcher'
$env:DEFAULT_BRANCH = 'main'
$env:REQUESTED_TAG = $env:RELEASE_TAG
$env:GITHUB_REF_PROTECTED = 'true'
$env:DELETED = 'false'
$ref = $jobs.prepare.steps[0].run
function Check-Ref($eventName, $triggerRef, $accept) {
  $env:GITHUB_EVENT_NAME = $eventName
  $env:GITHUB_REF = $triggerRef
  & $Bash -c $ref
  Assert (($LASTEXITCODE -eq 0) -eq $accept) "Unexpected $eventName result: $triggerRef"
}
Check-Ref push "refs/tags/$env:RELEASE_TAG" $true
Check-Ref workflow_dispatch refs/heads/main $true
Check-Ref workflow_dispatch refs/heads/topic $false
Check-Ref push refs/heads/main $false
$env:REQUESTED_TAG = $env:RELEASE_TAG = 'v4.4.2+49'
Check-Ref workflow_dispatch refs/heads/main $false
$env:REQUESTED_TAG = $env:RELEASE_TAG = 'v4.4.2-beta.1'
$env:DELETED = 'true'
Check-Ref push "refs/tags/$env:RELEASE_TAG" $false
$env:DELETED = 'false'
$env:GITHUB_REF_PROTECTED = 'false'
Check-Ref workflow_dispatch refs/heads/main $false
$env:GITHUB_REF_PROTECTED = 'true'
$channel = Step $jobs.prepare 'Verify tagged application update channel'
& $channel
$env:GITHUB_REPOSITORY = 'other/repo'
Check-Ref push "refs/tags/$env:RELEASE_TAG" $false
Reject $channel 'foreign application repository'
$env:GITHUB_REPOSITORY = 'fuilyha56-wq/L.F.Novel.launcher'

# Mock both types of tag and never call the actual REST endpoint.
$env:GITHUB_API_URL = 'https://unit.invalid'
$env:EXPECTED_SHA = 'a' * 40
$env:GH_TOKEN = ''
function Invoke-RestMethod($Uri, $Headers) {
  $api = "$env:GITHUB_API_URL/repos/$env:GITHUB_REPOSITORY/git"
  if ($Uri -ceq "$api/ref/tags/$env:RELEASE_TAG") {
    $target = if ($annotated) { @{type='tag'; sha='b' * 40} } else { @{type='commit'; sha=$revision} }
    return @{ref="refs/tags/$env:RELEASE_TAG"; object=$target}
  }
  if ($Uri -ceq "$api/tags/$('b' * 40)") { return @{object=@{type='commit'; sha=$revision}} }
  throw 'Unexpected API request'
}
$names = @()
foreach ($id in 'build-windows','build-macos','build-android') {
  $job = $jobs[$id]
  Assert ($job.environment -ceq 'lfn-signing' -and @($job.needs) -ccontains 'prepare' -and $publish.needs -contains $id) "Missing signing gate: $id"
  Assert (!$job.permissions -and $job.steps[0].env.SIGNING_READY -ceq '${{ vars.LFN_SIGNING_READY }}') 'Signing approval must be first'
  $signing = [scriptblock]::Create($job.steps[0].run)
  foreach ($env:SIGNING_READY in '', 'false', 'TRUE') { Reject $signing 'signing not approved' }
  $env:SIGNING_READY = 'true'
  & $signing
  $checkTag = Step $job 'Verify release tag has not moved'
  $seenTag = $false
  foreach ($step in $job.steps) {
    if ($step.name -ceq 'Verify release tag has not moved') { $seenTag = $true }
    if ($step.name -like 'Re-sign macOS*' -or ($step.env | ConvertTo-Json -Compress) -match 'secrets\.') {
      Assert $seenTag "Signing before tag validation in $id"
    }
  }
  foreach ($annotated in $false,$true) {
    $revision = $env:EXPECTED_SHA
    & $checkTag
    $revision = 'c' * 40
    Reject $checkTag 'moved release tag'
  }
  $names += $job.steps[-1].with.path.Trim().Replace('${{ needs.prepare.outputs.version }}',$version) -split '\r?\n' -replace '^dist/',''
}
$win = $jobs['build-windows']
$mac = $jobs['build-macos']
$android = $jobs['build-android']
$winSign = @($win.steps | Where-Object name -like 'Sign Windows*')
Assert ($winSign.Count -eq 2 -and $win['runs-on'] -ceq 'windows-2022') 'Use a clean runner for both Windows signing steps'
foreach ($step in $winSign) {
  Assert ($step.env.WINDOWS_CERTIFICATE_BASE64 -and $step.env.WINDOWS_CERTIFICATE_PASSWORD -and
    $step.run -match 'sign_windows_binary\.ps1' -and $step.run -notmatch 'exit 0|skipping|\.pfx') 'Windows must require the certificate for both steps'
}
$signedRuntime = @('lfn_launcher.exe', 'lfn_launcher_mcp.exe', 'lfn_dlss_probe.exe', 'lfn_dlss_worker.exe', 'lfn_nvngx.dll', 'nai_png_codec.dll')
foreach ($file in $signedRuntime) {
  Assert ($winSign[0].run.Contains("'$file'")) "Windows runtime not covered by signing: $file"
}
$compareRuntime = ($win.steps | Where-Object name -eq 'Verify Windows portable package and signed payloads').run
Assert ($compareRuntime.Contains('$signed.Count -ne 6') -and $compareRuntime.Contains('-LfnRelease') -and
  $compareRuntime.Contains('Get-FileHash -InputStream $stream -Algorithm SHA256')) 'Verify every signed Windows runtime against the portable archive'
Assert (($mac.steps.run -join "`n") -notmatch 'codesign .*--sign - ' -and
  ($mac.steps.run -join "`n") -match 'MCP_EXPECTED_ARCH=arm64' -and
  ($mac.steps.run -join "`n") -match 'sign_macos_release.sh') 'Require native universal MCP, Developer ID and notarization'
Assert (($android.steps.run -join "`n") -match 'zipalign' -and ($android.steps.run -join "`n") -match 'Verified using v2 scheme' -and
  ($android.steps.env.LFN_PRODUCTION_BUILD -ccontains 'true') -and
  ($android.steps.env.ANDROID_SIGNER_SHA256 -ccontains '${{ vars.ANDROID_SIGNER_SHA256 }}')) 'Require a pinned, aligned, v2-signed Android build'
Assert (($publish.steps | Where-Object uses -like 'actions/download-artifact@*').with.pattern -ceq '*-release') 'Never publish the intermediate Intel slice'
$uploads = $publish.steps[-1].with.files.Trim().Replace('${{ needs.prepare.outputs.version }}',$version) -split '\r?\n' -replace '^release-assets/',''
Assert ($names.Count -eq 6 -and $uploads.Count -eq 8 -and $uploads[6] -ceq 'release_manifest.json' -and $uploads[7] -ceq 'checksums.txt' -and !(Compare-Object $names $uploads[0..5] -CaseSensitive)) 'Only the LFN runtime matrix, updater manifest and checksums may be attached'
Assert ($publish.steps[-1].with.body_path -like 'release-assets/release_notes_*.md') 'Use the notes for the release body only'
foreach ($id in 'build-windows','build-macos','build-android') {
  $steps = $jobs[$id].steps
  $sources = ($steps | Where-Object uses -like 'actions/checkout@*').with['sparse-checkout']
  Assert ($sources -and $sources.Contains('/lib/') -and $sources.Contains('!**/test/') -and $sources.Contains('!**/*.md') -and $sources.Contains('!/assets/model3d_editor/spike.html')) "Unexpected release inputs: $id"
  Assert ($steps[-2].run.Contains('verify_lfn_runtime_archive.ps1') -and $steps[-1].uses -like 'actions/upload-artifact@*') "Verify archive before uploading: $id"
  Assert (!(($steps.run -join "`n") -match '(?m)flutter test|(?:^|\s)(test|docs)/')) "Build requires development files: $id"
}
Assert ($publish.steps[-2].name -ceq 'Verify release tag has not moved' -and $publish.steps[-1].with.fail_on_unmatched_files) 'Missing final gate'
foreach ($env:RELEASE_READY in '', 'false', 'TRUE', 'true') {
  & $Bash -c $publish.steps[0].run
  Assert (($LASTEXITCODE -eq 0) -eq ($env:RELEASE_READY -ceq 'true')) 'Publishing must require exact true'
}

$checkBinaries = Step $publish 'Require exactly six non-empty release binaries'
$checkManifest = Step $publish 'Verify manifest matches all six binaries and the application channel'
$work = New-Item -ItemType Directory -Force -Path (Join-Path $root "tool/.tmp/lfn-release-$([guid]::NewGuid().ToString('N'))")
Push-Location $work.FullName
try {
  $null = New-Item -ItemType Directory release-assets
  # Test actual git non-cone semantics, including nested plugin test directories.
  $inputs = @('lib/main.dart','pubspec.yaml','pubspec.lock','assets/model3d_editor/editor.html',
    'assets/data/opencc/TSCharacters.txt','packages/nai_png_codec/hook/build.dart',
    'scripts/verify_lfn_runtime_archive.ps1','assets/databases/manifest.json')
  $junk = @('lib/dev/model3d_spike_main.dart','test/lfn/example.dart','integration_test/main.dart','test_driver/launcher.dart',
    'assets/icons/.gitkeep','assets/model3d_editor/spike.html','macos/RunnerTests/RunnerTests.swift',
    'packages/s/test/test.cc','packages/s/tests/t.cpp','packages/s/lib/extra_test.dart',
    'packages/s/docs/readme.html','assets/icons/README.md','docs/review.zip','tool/.tmp/cache',
    'assets/database/prebuilt_tags.db.gz','assets/icons/ios/AppIcon.png','assets/icons/android/playstore-icon.png',
    'packages/s/examples/example.dart','lib/benchmarks/main.dart','packages/s/fixtures/cat.png','android/src/androidTest/ui.kt')
  $windows = @('windows/CMakeLists.txt','windows/runner/CMakeLists.txt','windows/dlss/CMakeLists.txt',
    'licenses/dlss/dlss-com.txt','bin/lfn_launcher_mcp.dart','scripts/stage_windows_runtime.ps1',
    'scripts/verify_windows_portable_package.ps1','scripts/package_windows_release.ps1','scripts/build_mcp_cli.ps1')
  $android = @('android/gradle/wrapper/gradle-wrapper.properties','android/app/build.gradle','android/app/src/main/AndroidManifest.xml')
  $installer = 'installer/windows/lfn_launcher.nsi'
  # Git archive stops at an export-ignored directory. Check that directory,
  # not just a leaf below it (attributes do not propagate to descendants).
  $omit = @('test','integration_test','test_driver','docs','macos/RunnerTests','packages/nai_png_codec/test',
    'README.md','README.en-US.md','lib/dev','assets/model3d_editor/spike.html','tool/.tmp',
    'scripts/run_flutter_tests.ps1','scripts/test_affected.ps1','scripts/test_flutter_test_shards.ps1',
    'scripts/test_windows_portable_package_verifier.ps1','scripts/generate_test_images.dart',
    'scripts/verify_test_images.dart','scripts/validate_windows_installer_process_handling.ps1',
    'scripts/run_cloud_sync_benchmark.ps1','tool/testing','tool/cloud_sync','tool/diagnostics',
    'tool/tag_catalog/benchmark_autocomplete.dart','tool/config/test_constants.dart','dist')
  $keep = $inputs + $windows + $android + @($installer,'tool/tag_catalog','tool/tag_catalog/verify_bundled_databases.dart',
    'tool/database/cooccurrence_source_lock.json','tool/tag_catalog/source_lock.json','packages/nai_png_codec/LICENSE')
  # PowerShell on Windows writes CRLF to stdin; check-attr treats CR as part of the path.
  $paths = $omit + $keep
  $attributes = @(git -C $root check-attr export-ignore -- @paths)
  Assert ($LASTEXITCODE -eq 0 -and $attributes.Count -eq ($omit.Count + $keep.Count)) 'Missing source archive attributes'
  foreach ($path in $omit) {
    Assert ($attributes -ccontains "${path}: export-ignore: set") "Development input not excluded from source archive: $path"
  }
  foreach ($path in $keep) {
    Assert ($attributes -ccontains "${path}: export-ignore: unspecified") "Required build input excluded from source archive: $path"
  }
  $main = Get-Content -LiteralPath "$root/lib/main.dart" -Raw -Encoding UTF8
  Assert ($main -notmatch 'package:(flutter_driver|flutter_test|integration_test)/|ENABLE_FLUTTER_DRIVER|test_driver/') 'The application entry point must be independent of test drivers'
  $spec = node -e "const fs=require('fs'),yaml=require('js-yaml');console.log(JSON.stringify(yaml.load(fs.readFileSync(process.argv[1],'utf8'))))" "$root/pubspec.yaml" | ConvertFrom-Json -AsHashtable -Depth 100
  Assert ($LASTEXITCODE -eq 0 -and $spec.dev_dependencies.flutter_driver.sdk -eq 'flutter' -and !$spec.dependencies.flutter_driver) 'Flutter Driver must be development-only'
  $driver = Get-Content -LiteralPath "$root/test_driver/launcher.dart" -Raw -Encoding UTF8
  Assert ($driver.Contains('kDebugMode') -and $driver.Contains('enableFlutterDriverExtension') -and $driver.Contains('beforeBinding:')) 'Missing debug-only launcher binding'
  foreach ($target in 'windows','android') {
    $runner = Get-Content -LiteralPath "$root/.agents/skills/lfn-dev-sessions/scripts/${target}_runner.ps1" -Raw -Encoding UTF8
    $null = [scriptblock]::Create($runner)
    Assert ($runner.Contains('--target=test_driver/launcher.dart') -and $runner.Contains('--dart-define=ENABLE_FLUTTER_DRIVER=true')) "Missing development entry: $target"
  }
  $entry = Get-Content -LiteralPath "$root/scripts/build_release.bat" -Raw -Encoding UTF8
  Assert ($entry -match 'package_windows_release\.ps1"\s+-LfnRelease\b') 'Windows entry point must use runtime-only packaging'
  Write-Host "PASS: $($omit.Count) source exclusions, $($keep.Count) required inputs and Windows entry point."
  $actionPath = '.github/actions/prepare-flutter-build/action.yml'
  $action = node -e "const fs=require('fs'),yaml=require('js-yaml');console.log(JSON.stringify(yaml.load(fs.readFileSync(process.argv[1],'utf8'))))" "$root/$actionPath" | ConvertFrom-Json -AsHashtable -Depth 100
  Assert (!($action.runs.steps.uses -like 'actions/cache@*')) 'Do not cache workspaces or application binaries in the build action'
  foreach ($file in 'release','windows-portable','android-build','pull-request-validation') {
    $doc = node -e "const fs=require('fs'),yaml=require('js-yaml');console.log(JSON.stringify(yaml.load(fs.readFileSync(process.argv[1],'utf8'))))" "$root/.github/workflows/$file.yml" | ConvertFrom-Json -AsHashtable -Depth 100
    foreach ($key in $doc.jobs.Keys) {
      $job = $doc.jobs[$key]
      $upload = @($job.steps | Where-Object uses -like 'actions/upload-artifact@*')
      if ($file -eq 'pull-request-validation') {
        Assert (!$upload.Count) 'Validation must not upload test reports or packages'
        if ($key -notin 'windows-build','windows-package') { continue }
      } elseif (!$upload.Count) { continue }
      Assert (!($job.steps.uses -like 'actions/cache@*')) "Do not restore previous build output: $file"
      $expected = switch ($file) {
        'release' { $inputs + $windows + $android + @($installer,'macos/Runner.xcodeproj/project.pbxproj','macos/Podfile','tool/cloud_drive_oauth_diagnostic.dart') }
        'windows-portable' { $inputs + $windows + $actionPath }
        'android-build' { $inputs + $android }
        'pull-request-validation' { $inputs + $windows + @($installer,$actionPath) }
      }
      foreach ($step in $job.steps) {
        if (!$step.run -or $file -eq 'release') { continue }
        $body = $step.run -replace '\$\{\{[^}]+\}\}', 'fixture'
        if ($step.shell -eq 'pwsh' -or (!$step.shell -and $job['runs-on'] -ne 'ubuntu-latest')) {
          $null = [scriptblock]::Create($body)
        } else {
          & $Bash -n -c $body
          Assert ($LASTEXITCODE -eq 0) "Invalid shell script: $file $($step.name)"
        }
      }
      $checkout = ($job.steps | Where-Object uses -like 'actions/checkout@*').with
      Assert ($checkout['sparse-checkout-cone-mode'] -eq $false) "Expected non-cone checkout in $file"
      $rules = Join-Path $work.FullName 'rules'
      Set-Content -LiteralPath $rules -Encoding utf8NoBOM -Value $checkout['sparse-checkout']
      $kept = @($expected + $junk | git -C $root sparse-checkout check-rules --no-cone --rules-file $rules)
      Assert ($LASTEXITCODE -eq 0 -and !(Compare-Object $expected $kept -CaseSensitive)) "Wrong checkout in $file : $kept"
      if ($file -eq 'pull-request-validation') {
        if ($key -eq 'windows-package') {
          Assert (($job.steps.run -join "`n").Contains('-LfnRelease') -and $job.steps[-1].run.Contains('verify_lfn_runtime_archive.ps1')) 'PR package must exercise the LFN runtime checks'
        }
        continue
      }
      if ($file -eq 'release' -and $key -eq 'build-macos-intel-mcp') {
        Assert (!$job.environment -and $job['runs-on'] -ceq 'macos-26-intel' -and $upload.Count -eq 1 -and
          $upload[0].with.path -ceq '${{ runner.temp }}/lfn_launcher_mcp' -and $upload[0].with['retention-days'] -eq 1 -and
          ($job.steps[-2].run -match 'MCP_EXPECTED_ARCH=x86_64' -and $job.steps[-2].run -notmatch '-release') -and
          ($jobs['build-macos'].needs -contains $key) -and (($job | ConvertTo-Json -Depth 100) -notmatch 'secrets\.')) 'Transfer only one unsigned Intel slice'
        continue
      }
      Assert ($job.steps[-2].run.Contains('verify_lfn_runtime_archive.ps1')) "Archive inspection missing: $file"
      if ($file -ne 'release') {
        Assert ($upload.Count -eq 1 -and $upload[0].with.path -cmatch '^\$\{\{ steps\.(package\.outputs\.archive-path|artifact\.outputs\.path) \}\}$') "Extra files in $file"
      }
    }
  }
  foreach ($name in $names) { Set-Content -LiteralPath "release-assets/$name" -Value "fixture $name" }
  & $checkBinaries
  $one = "release-assets/$($names[0])"
  Clear-Content -LiteralPath $one
  Reject $checkBinaries 'empty asset'
  Remove-Item -LiteralPath $one
  Reject $checkBinaries 'missing asset'
  Set-Content -LiteralPath $one -Value 'restored fixture'
  Set-Content release-assets/unexpected.zip -Value 'extra'
  Reject $checkBinaries 'extra asset'
  Remove-Item release-assets/unexpected.zip
  & "$root/scripts/generate_release_metadata.ps1" -AssetDirectory release-assets -Version $version -Tag $env:RELEASE_TAG -Repository $env:GITHUB_REPOSITORY
  & $checkManifest
  $env:GITHUB_REPOSITORY = 'other/repo'
  Reject $checkManifest 'wrong release channel'
  $env:GITHUB_REPOSITORY = 'fuilyha56-wq/L.F.Novel.launcher'
  Add-Content -LiteralPath $one -Value 'modified'
  Reject $checkManifest 'modified asset'
} finally {
  Pop-Location
  Remove-Item -LiteralPath $work.FullName -Recurse -Force
}
Write-Host 'PASS: tag/dispatch, signing and release gates, updater, six binaries and metadata.'
