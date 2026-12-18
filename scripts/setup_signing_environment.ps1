#requires -Version 7.5
<#
.SYNOPSIS
  Plan (offline), audit or initialize the two LFN release environments.
.DESCRIPTION
  No release, signing, publishing or gate activation. See docs/lfn-signing-setup.md.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', PositionalBinding = $false)]
param(
  [ValidateSet('Plan', 'Audit', 'Apply', 'CreateAndroid', 'BackupAndroid')][string]$Mode = 'Plan',
  [switch]$Authorize,
  [string]$SigningReviewer,
  [string]$ReleaseReviewer,
  [switch]$GenerateAndroid,
  [string]$AndroidKeystore,
  [string]$BackupDirectory,
  [string]$AndroidSignerSha256,
  [string]$KeyDirectory,
  [string]$WindowsCertificate,
  [string]$MacOSCertificate
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$repo = 'fuilyha56-wq/L.F.Novel.launcher'
$api = "repos/$repo"
$gates = [ordered]@{ 'lfn-signing' = 'LFN_SIGNING_READY'; 'lfn-release' = 'LFN_RELEASE_READY' }
$groups = [ordered]@{
  Android = @('ANDROID_KEYSTORE_BASE64', 'ANDROID_KEY_ALIAS', 'ANDROID_KEY_PASSWORD', 'ANDROID_STORE_PASSWORD')
  Windows = @('WINDOWS_CERTIFICATE_BASE64', 'WINDOWS_CERTIFICATE_PASSWORD')
  macOS = @('MACOS_CERTIFICATE_BASE64', 'MACOS_CERTIFICATE_PASSWORD', 'MACOS_NOTARIZATION_APPLE_ID',
    'MACOS_NOTARIZATION_TEAM_ID', 'MACOS_NOTARIZATION_PASSWORD')
}
$legacy = @{
  Android = @('ANDROID_SIGNING_KEYSTORE_BASE64', 'ANDROID_SIGNING_KEY_ALIAS',
    'ANDROID_SIGNING_KEY_PASSWORD', 'ANDROID_SIGNING_KEYSTORE_PASSWORD', 'ANDROID_KEYSTORE_PASSWORD')
  Windows = @('WINDOWS_SIGNING_CERT_BASE64', 'WINDOWS_SIGNING_CERT_PASSWORD')
  macOS = @()
}
$requested = @()
$localMode = $Mode -in 'CreateAndroid', 'BackupAndroid'
if ($BackupDirectory -and $Mode -ne 'BackupAndroid') { throw '-BackupDirectory only applies to BackupAndroid.' }
if ($localMode -and ($AndroidKeystore -or $SigningReviewer -or $ReleaseReviewer -or $WindowsCertificate -or $MacOSCertificate -or $KeyDirectory)) {
  throw 'Local modes do not accept remote setup or key import arguments.'
}
if ($Mode -eq 'CreateAndroid' -and (!$GenerateAndroid -or $AndroidSignerSha256)) { throw 'First use requires -GenerateAndroid, not a previous identity.' }
if ($Mode -eq 'BackupAndroid' -and ($GenerateAndroid -or !$AndroidSignerSha256)) { throw 'Backup requires -AndroidSignerSha256 and never generates a key.' }
if ($GenerateAndroid -and $AndroidKeystore) { throw 'Choose either generation or import, never both.' }
if ($Mode -ne 'BackupAndroid' -and ([bool]$AndroidKeystore -ne [bool]$AndroidSignerSha256)) { throw 'Import requires both -AndroidKeystore and -AndroidSignerSha256.' }
if ($GenerateAndroid -or $AndroidKeystore) { $requested += 'Android' }
if ($WindowsCertificate) { $requested += 'Windows' }
if ($MacOSCertificate) { $requested += 'macOS' }
$pinName = 'ANDROID_SIGNER_SHA256'
$knownNames = @($gates.Values) + $pinName
foreach ($platform in $groups.Keys) { $knownNames += $groups[$platform] + $legacy[$platform] }

# Only constants/metadata in ArgumentList. Read both streams concurrently and never relay raw process output.
function Invoke-Tool {
  param([string]$Program, [string[]]$Arguments, [string]$Stdin, [string]$KeytoolPassword, [switch]$Json)
  $start = [Diagnostics.ProcessStartInfo]::new($Program)
  $start.UseShellExecute = $false
  $start.CreateNoWindow = $true
  $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
  $start.StandardInputEncoding = $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
  foreach ($arg in $Arguments) { $start.ArgumentList.Add($arg) }
  foreach ($key in @('GH_DEBUG', 'GH_TRACE', 'DEBUG', 'GH_REPO', 'GH_HOST', 'JAVA_TOOL_OPTIONS',
      'JDK_JAVA_OPTIONS', '_JAVA_OPTIONS', 'CLASSPATH') + $knownNames) {
    [void]$start.Environment.Remove($key)
  }
  $start.Environment['GH_HOST'] = 'github.com'
  $start.Environment['GH_PROMPT_DISABLED'] = '1'
  $start.Environment['GH_NO_UPDATE_NOTIFIER'] = '1'
  if ($KeytoolPassword) {
    foreach ($key in 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN') {
      [void]$start.Environment.Remove($key)
    }
    $start.Environment['LFN_LOCAL_STORE_PASS'] = $KeytoolPassword
  }
  $process = [Diagnostics.Process]::new()
  try {
    $process.StartInfo = $start
    [void]$process.Start()
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    if ($Stdin) { $process.StandardInput.Write($Stdin) }
    $process.StandardInput.Close()
    if (!$process.WaitForExit(120000)) { $process.Kill($true); throw 'Timeout' }
    [void]$stderr.GetAwaiter().GetResult()
    $text = $stdout.GetAwaiter().GetResult()
    if ($process.ExitCode -ne 0) { throw 'Tool failed' }
    if ($Json) {
      if (!$text) { throw 'Missing response' }
      $result = ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate
      if ($null -eq $result) { throw 'Invalid response' }
      return ,$result
    }
  } catch {
    throw 'External operation failed. Check permissions, CLI availability, API support and state via Audit; raw output withheld.'
  } finally {
    $process.Dispose()
    [void]$start.Environment.Remove('LFN_LOCAL_STORE_PASS')
  }
}

function Get-Remote([string]$Path) {
  Invoke-Tool -Program $gh -Arguments @('api', '--hostname', 'github.com', '--method', 'GET', $Path) -Json
}

function Add-Remote([string]$Path, [hashtable]$Body, [switch]$NewEnvironment) {
  $method = if ($NewEnvironment) { 'PUT' } else { 'POST' }
  $arguments = @('api', '--hostname', 'github.com', '--method', $method, $Path, '--input', '-')
  if ($NewEnvironment) { $arguments += @('--header', 'If-None-Match: *') }
  Invoke-Tool -Program $gh -Arguments $arguments -Stdin (ConvertTo-Json $Body -Depth 12 -Compress)
}

# Reject truncated lists instead of interpreting an incomplete response as absence.
function Get-Entries([string]$Path, [string]$Field) {
  $result = Get-Remote "${Path}?per_page=100"
  if ($result[$Field] -isnot [array] -or $result.total_count -ne $result[$Field].Count) {
    throw "Incomplete list: $Field. Review manually before continuing."
  }
  foreach ($item in $result[$Field]) {
    if (!$item.name) { throw "Malformed $Field entry." }
    $item
  }
}

function Get-Reviewers {
  $info = Get-Remote $api
  $actor = Get-Remote 'user'
  if ($info.full_name -cne $repo -or $info.default_branch -cne 'main' -or $info.owner.type -cne 'User' -or
      $info.permissions.admin -isnot [bool] -or !$info.permissions.admin -or $info.archived -or !$actor.id) {
    throw 'Expected the active personal LFN repository, admin access and default branch main.'
  }
  $reviewers = @{}
  foreach ($name in $gates.Keys) {
    $login = if ($name -eq 'lfn-signing') { $SigningReviewer } else { $ReleaseReviewer }
    if ($login -notmatch '^[a-z0-9](?:[a-z0-9-]{0,37}[a-z0-9])?\z') { throw "Invalid reviewer for $name." }
    $permission = Get-Remote "$api/collaborators/$login/permission"
    $person = $permission.user
    if ($person.type -cne 'User' -or $person.login -ne $login -or [long]$person.id -le 0 -or
        $permission.permission -notin 'read','triage','write','maintain','admin' -or
        $person.id -eq $actor.id) {
      throw 'Use human collaborators with read access or higher, distinct from the setup operator.'
    }
    $reviewers[$name] = [long]$person.id
  }
  return $reviewers
}

function New-RuleSpec([string]$Name, [string]$Target, [string[]]$Types) {
  $ref = if ($Target -eq 'tag') { 'refs/tags/v*' } else { 'refs/heads/main' }
  $spec = @{
    name = $Name; target = $Target; enforcement = 'active'; bypass_actors = @()
    conditions = @{ ref_name = @{ include = @($ref); exclude = @() } }
    rules = @($Types | ForEach-Object { @{ type = $_ } })
  }
  if ('creation' -in $Types) {
    # Repository admins can create version tags, but do not bypass the separate immutability ruleset.
    $spec.bypass_actors = @(@{ actor_type = 'RepositoryRole'; actor_id = 5; bypass_mode = 'always' })
  }
  return $spec
}

function Assert-Ruleset($Actual, $Spec) {
  $refs = $Actual.conditions.ref_name
  $actors = $Actual.bypass_actors
  if ($Actual.name -cne $Spec.name -or $Actual.target -cne $Spec.target -or $Actual.enforcement -cne 'active' -or
      $refs.include -isnot [array] -or $refs.include.Count -ne 1 -or $refs.include[0] -cne $Spec.conditions.ref_name.include[0] -or
      $refs.exclude -isnot [array] -or $refs.exclude.Count -ne 0 -or $actors -isnot [array] -or
      $actors.Count -ne $Spec.bypass_actors.Count -or $Actual.rules -isnot [array]) {
    throw "Ruleset mismatch: $($Spec.name). Existing protections will not be edited."
  }
  if ($actors.Count -and ($actors[0].actor_type -cne 'RepositoryRole' -or $actors[0].actor_id -ne 5 -or
      $actors[0].bypass_mode -cne 'always')) { throw 'Unexpected tag bypass actor.' }
  foreach ($rule in $Spec.rules) {
    if (!@($Actual.rules | Where-Object { $_.type -ceq $rule.type }).Count) { throw "Missing rule: $($rule.type)." }
  }
}

function Get-MissingRules {
  $main = Get-Remote "$api/branches/main"
  if ($main.name -cne 'main' -or $main.protected -isnot [bool]) { throw 'Unknown main protection status.' }
  $rulesets = Get-Remote "$api/rulesets?includes_parents=true&per_page=100"
  if ($rulesets -isnot [array] -or $rulesets.Count -ge 100) { throw 'Ruleset list incomplete.' }
  $specs = @(
    New-RuleSpec 'lfn-tag-creation' 'tag' @('creation')
    New-RuleSpec 'lfn-tag-immutable' 'tag' @('update', 'deletion')
    New-RuleSpec 'lfn-main-baseline' 'branch' @('deletion', 'non_fast_forward')
  )
  foreach ($spec in $specs) {
    $matchesByName = @($rulesets | Where-Object { $_.name -eq $spec.name })
    if ($matchesByName.Count -gt 1) { throw 'Duplicate ruleset name.' }
    if ($matchesByName.Count) {
      $id = [long]$matchesByName[0].id
      Assert-Ruleset (Get-Remote "$api/rulesets/$id") $spec
      if ($spec.target -eq 'branch' -and !$main.protected) { throw 'main protection is not yet active.' }
    } elseif ($spec.target -eq 'tag' -or !$main.protected) {
      $spec
    }
  }
}

function Assert-Environment([string]$Name, [long]$Reviewer) {
  $path = "$api/environments/$Name"
  $details = Get-Remote $path
  $required = @($details.protection_rules | Where-Object { $_.type -ceq 'required_reviewers' })
  $policy = $details.deployment_branch_policy
  if ($details.name -cne $Name -or $required.Count -ne 1 -or $required[0].prevent_self_review -isnot [bool] -or
      !$required[0].prevent_self_review -or $required[0].reviewers.Count -ne 1 -or
      $required[0].reviewers[0].type -cne 'User' -or $required[0].reviewers[0].reviewer.id -ne $Reviewer -or
      $policy.protected_branches -isnot [bool] -or $policy.protected_branches -or
      $policy.custom_branch_policies -isnot [bool] -or !$policy.custom_branch_policies) {
    throw "Approval or deployment protection mismatch: $Name. Review manually."
  }
  if ($details.Contains('can_admins_bypass') -and
      ($details.can_admins_bypass -isnot [bool] -or $details.can_admins_bypass)) {
    throw "Disable administrator bypass in $Name."
  }
  $policies = @(Get-Entries "$path/deployment-branch-policies" 'branch_policies')
  $refs = @($policies | ForEach-Object { "$($_.type):$($_.name)" })
  if ($refs.Count -ne 2 -or 'branch:main' -cnotin $refs -or 'tag:v*' -cnotin $refs) {
    throw "Expected exactly main (branch) and v* (tag) in $Name."
  }
  return $details.Contains('can_admins_bypass')
}

function Get-SetupState {
  $manual = @()
  $reviewers = Get-Reviewers
  $rules = @(Get-MissingRules)
  $new = @(); $disabled = @(); $signingKeys = @(); $ready = @{}; $pin = $null
  foreach ($kind in 'variables', 'secrets') {
    foreach ($item in (Get-Entries "$api/actions/$kind" $kind)) {
      if ($item.name -in $knownNames) { throw "Signing or readiness name at repository scope: $($item.name)." }
    }
  }
  $environments = @(Get-Entries "$api/environments" 'environments')
  foreach ($name in $gates.Keys) {
    $found = @($environments | Where-Object { $_.name -eq $name })
    if (!$found.Count) { $new += $name; continue }
    if ($found.Count -ne 1 -or $found[0].name -cne $name) { throw 'Environment name conflict.' }
    if (!(Assert-Environment $name $reviewers[$name])) { $manual += $name }
    $path = "$api/environments/$name"
    foreach ($item in (Get-Entries "$path/secrets" 'secrets')) {
      if ($item.name -eq $pinName -or $item.name -in $gates.Values -or ($name -eq 'lfn-release' -and $item.name -in $knownNames)) {
        throw "Misplaced environment secret: $($item.name)."
      }
      if ($name -eq 'lfn-signing') { $signingKeys += $item.name }
    }
    foreach ($item in (Get-Entries "$path/variables" 'variables')) {
      if ($item.name -eq $gates[$name]) {
        if ($item.value -cnotin 'true','false' -or ($Mode -eq 'Apply' -and $item.value -cne 'false')) {
          throw "Disable $($item.name) explicitly before setup."
        }
        $ready[$name] = $item.value
      } elseif ($name -eq 'lfn-signing' -and $item.name -eq $pinName) {
        if ($item.value -notmatch '^[0-9a-f]{64}\z' -or 'Android' -in $requested) {
          throw 'Invalid or already reserved Android signing fingerprint; do not regenerate a published identity.'
        }
        $pin = $item.value
      } elseif ($item.name -in $knownNames) { throw "Misplaced environment variable: $($item.name)." }
    }
    if (!$ready.ContainsKey($name)) { $disabled += $name }
  }
  foreach ($platform in $requested) {
    foreach ($key in ($groups[$platform] + $legacy[$platform])) {
      if ($key -in $signingKeys) { throw "Existing signing secret: $key. No implicit rotation or replacement." }
    }
  }
  return @{
    Reviewers = $reviewers; Rules = $rules; New = $new; MissingGates = $disabled
    Ready = $ready; Secrets = $signingKeys; Pin = $pin; ManualBypassCheck = $manual
  }
}

function Initialize-Guards($State) {
  foreach ($spec in $State.Rules) {
    if (!@(Get-MissingRules | Where-Object { $_.name -ceq $spec.name }).Count) { throw 'Protection state changed.' }
    Add-Remote "$api/rulesets" $spec
  }
  if (@(Get-MissingRules).Count) { throw 'Protection read-back failed.' }
  foreach ($name in $State.New) {
    if (@(Get-Entries "$api/environments" 'environments' | Where-Object { $_.name -eq $name }).Count) {
      throw 'Environment created concurrently. Review manually.'
    }
    $path = "$api/environments/$name"
    Add-Remote $path @{
      prevent_self_review = $true; can_admins_bypass = $false
      reviewers = @(@{ type = 'User'; id = $State.Reviewers[$name] })
      deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true }
    } -NewEnvironment
    Add-Remote "$path/deployment-branch-policies" @{ name = 'main'; type = 'branch' }
    Add-Remote "$path/deployment-branch-policies" @{ name = 'v*'; type = 'tag' }
    [void](Assert-Environment $name $State.Reviewers[$name])
  }
  foreach ($name in ($State.New + $State.MissingGates)) {
    Add-Remote "$api/environments/$name/variables" @{ name = $gates[$name]; value = 'false' }
  }
}

function Assert-GuardsReady($State, $Expected) {
  if ($State.Rules.Count -or $State.New.Count -or $State.MissingGates.Count) { throw 'Protection setup incomplete.' }
  foreach ($name in $gates.Keys) {
    if ($State.Reviewers[$name] -ne $Expected[$name] -or $State.Ready[$name] -cne 'false') {
      throw 'Approval or gate changed during setup.'
    }
  }
}

function Get-ExternalPath([string]$Path, [switch]$NewDirectory) {
  if ($Path -notmatch '^[a-z]:[\\/][^:]+\z' -or $Path -match '(?:^|[\\/])\.git(?:[\\/]|$)|[. ](?:[\\/]|$)') {
    throw 'Use a fully qualified local drive path with no relative or ambiguous components.'
  }
  $full = [IO.Path]::GetFullPath($Path)
  $root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  if ($full -eq $root -or $full.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase) -or
      [IO.DriveInfo]::new([IO.Path]::GetPathRoot($full)).DriveType -ne 'Fixed') { throw 'Use a local path outside the repository.' }
  if ($NewDirectory -and (Test-Path -LiteralPath $full)) { throw 'Key directory already exists. Choose a new location.' }
  $parent = [IO.DirectoryInfo]::new([IO.Path]::GetDirectoryName($full))
  while ($parent) {
    if (!$parent.Exists -or ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        (Test-Path -LiteralPath (Join-Path $parent.FullName '.git'))) { throw 'Missing, linked or versioned destination parent.' }
    $parent = $parent.Parent
  }
  return $full
}

function Assert-PrivateAcl([IO.FileSystemInfo]$Item) {
  if (!$Item.Exists -or ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Missing or linked signing material.' }
  $acl = [IO.FileSystemAclExtensions]::GetAccessControl($Item)
  $sid = [Security.Principal.SecurityIdentifier]
  if ($acl.GetOwner($sid) -ne $ownerSid) { throw 'Signing material must be owned by the current user.' }
  $allowed = @($acl.GetAccessRules($true, $true, $sid) | Where-Object AccessControlType -eq 'Allow')
  if (!$allowed.Count -or @($allowed | Where-Object { $_.IdentityReference -ne $ownerSid }).Count) {
    throw 'Signing material must be accessible only to its owner.'
  }
}

function Read-Private([string]$Label) {
  $value = Read-Host -Prompt $Label -AsSecureString
  try {
    $plain = [Net.NetworkCredential]::new('', $value).Password
    if ([string]::IsNullOrWhiteSpace($plain) -or $plain -match '[\x00\r\n]' -or $plain.Trim() -cne $plain -or
        [Text.Encoding]::UTF8.GetByteCount($plain) -gt 48KB) {
      throw 'Expected a non-empty single-line value without leading or trailing spaces.'
    }
    return $plain
  } finally { $value.Dispose() }
}

# Read the PKCS#12 key-bag alias, not a Windows certificate-store display name.
# Java's PKCS12 store normally wraps the key itself, not the containing safe.
function Get-AndroidAlias([byte[]]$Bytes) {
  $used = 0
  $info = [Security.Cryptography.Pkcs.Pkcs12Info]::Decode([ReadOnlyMemory[byte]]::new($Bytes), [ref]$used, $true)
  if ($used -ne $Bytes.Length -or $info.IntegrityMode -ne 'Password') { throw 'Expected a password-protected PKCS12.' }
  $keys = @(foreach ($safe in $info.AuthenticatedSafe) {
    if ($safe.ConfidentialityMode -ne 'None') { continue }
    foreach ($bag in $safe.GetBags()) {
      if ($bag -is [Security.Cryptography.Pkcs.Pkcs12KeyBag]) { throw 'Unencrypted key.' }
      if ($bag -is [Security.Cryptography.Pkcs.Pkcs12ShroudedKeyBag]) { $bag }
    }
  })
  if ($keys.Count -ne 1) { throw 'Expected a single encrypted Android key.' }
  $names = @($keys[0].Attributes | Where-Object { $_.Oid.Value -eq '1.2.840.113549.1.9.20' })
  if ($names.Count -ne 1 -or $names[0].Values.Count -ne 1) { throw 'Missing or ambiguous key alias.' }
  $reader = [Formats.Asn1.AsnReader]::new([ReadOnlyMemory[byte]]::new($names[0].Values[0].RawData), [Formats.Asn1.AsnEncodingRules]::DER)
  $name = $reader.ReadCharacterString([Formats.Asn1.UniversalTagNumber]::BMPString)
  $reader.ThrowIfNotEmpty()
  if ($name -notmatch '^[a-z0-9][a-z0-9_.-]{0,127}\z' -or $name -eq 'androiddebugkey') { throw 'Invalid or debug alias.' }
  return $name
}

# Preserve the complete certificate, including the serial and validity period, on backup.
function ConvertTo-AndroidPkcs12($cert, [Security.Cryptography.RSA]$rsa, [string]$Password) {
  $hash = [Security.Cryptography.HashAlgorithmName]::SHA256
  $pbe = [Security.Cryptography.PbeParameters]::new([Security.Cryptography.PbeEncryptionAlgorithm]::Aes256Cbc, $hash, 150000)
  $keys = [Security.Cryptography.Pkcs.Pkcs12SafeContents]::new()
  $certs = [Security.Cryptography.Pkcs.Pkcs12SafeContents]::new()
  $keyBag = $keys.AddShroudedKey($rsa, $Password, $pbe)
  $certBag = $certs.AddCertificate($cert)
  $id = $cert.GetCertHash($hash)
  $writer = [Formats.Asn1.AsnWriter]::new([Formats.Asn1.AsnEncodingRules]::DER)
  $writer.WriteCharacterString([Formats.Asn1.UniversalTagNumber]::BMPString, 'mykey')
  foreach ($bag in $keyBag, $certBag) {
    [void]$bag.Attributes.Add([Security.Cryptography.Pkcs.Pkcs9LocalKeyId]::new($id))
    [void]$bag.Attributes.Add([Security.Cryptography.Pkcs.Pkcs9AttributeObject]::new('1.2.840.113549.1.9.20', $writer.Encode()))
  }
  $builder = [Security.Cryptography.Pkcs.Pkcs12Builder]::new()
  $builder.AddSafeContentsUnencrypted($keys)
  $builder.AddSafeContentsEncrypted($certs, $Password, $pbe)
  $builder.SealWithMac($Password, $hash, 150000)
  return ,$builder.Encode()
}

function New-AndroidPkcs12([string]$Password) {
  $hash = [Security.Cryptography.HashAlgorithmName]::SHA256
  $rsa = [Security.Cryptography.RSA]::Create(4096)
  $cert = $null
  try {
    $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
      'CN=LFN Android Release', $rsa, $hash, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $now = [DateTimeOffset]::UtcNow
    $cert = $request.CreateSelfSigned($now.AddMinutes(-5), $now.AddDays(10950))
    return ,(ConvertTo-AndroidPkcs12 $cert $rsa $Password)
  } finally {
    if ($cert) { $cert.Dispose() }
    $rsa.Dispose()
  }
}

function Get-AndroidPin([string]$Fingerprint) {
  if ($Fingerprint -notmatch '^(?:[a-f0-9]{64}|(?:[a-f0-9]{2}:){31}[a-f0-9]{2})\z') {
    throw 'Expected the previous release certificate SHA-256 (64 hex digits, optional byte separators).'
  }
  return $Fingerprint.Replace(':','').ToUpperInvariant()
}

function Read-Certificate([string]$Path, [string]$Password, [string]$Platform, [string]$Team = '', [string]$ExpectedSigner = '') {
  $file = [IO.FileInfo]::new($Path)
  Assert-PrivateAcl $file
  if ($file.Length -le 0 -or $file.Length -gt 36KB) { throw 'Invalid file size for a GitHub secret after Base64 encoding.' }
  $bytes = [IO.File]::ReadAllBytes($Path)
  $collection = @()
  try {
    $collection = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12Collection(
      $bytes, $Password, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
    $identities = @($collection | Where-Object HasPrivateKey)
    if ($identities.Count -ne 1) { throw 'Expected one private key.' }
    $cert = $identities[0]
    $now = Get-Date
    if (!$cert.HasPrivateKey -or $cert.NotBefore -gt $now -or $cert.NotAfter -le $now) { throw 'Invalid certificate.' }
    if ($Platform -ne 'Android') {
      $eku = $cert.Extensions['2.5.29.37']
      if (!$eku -or '1.3.6.1.5.5.7.3.3' -notin $eku.EnhancedKeyUsages.Value) { throw 'Missing code-signing EKU.' }
    }
    if ($Platform -eq 'macOS' -and ($cert.Subject -notmatch 'CN="?Developer ID Application:' -or
        $cert.Subject -notmatch "(?:^|,\s*)OU=$Team(?:,|$)")) { throw 'Unexpected Apple identity.' }
    $encoded = [Convert]::ToBase64String($bytes)
    if ($Platform -eq 'Android') {
      if ($cert.Subject -match 'CN\s*=\s*"?Android Debug') { throw 'Debug certificate.' }
      $fingerprint = $cert.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256)
      if ($ExpectedSigner -and $fingerprint -cne (Get-AndroidPin $ExpectedSigner)) { throw 'Certificate mismatch.' }
      return @{ Base64 = $encoded; Pin = $fingerprint; Alias = Get-AndroidAlias $bytes }
    }
    return $encoded
  } catch { throw "Failed local $Platform certificate validation. Check file, password, identity, key, EKU and validity." }
  finally { foreach ($entry in $collection) { $entry.Dispose() }; [Array]::Clear($bytes) }
}

function New-PrivateDirectory([string]$Directory) {
  $acl = [Security.AccessControl.DirectorySecurity]::new()
  $acl.SetAccessRuleProtection($true, $false)
  $acl.SetOwner($ownerSid)
  $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($ownerSid, 'FullControl',
    'ContainerInherit,ObjectInherit', 'None', 'Allow'))
  $dir = [IO.DirectoryInfo]::new((Get-ExternalPath $Directory -NewDirectory))
  [IO.FileSystemAclExtensions]::Create($dir, $acl)
  $dir.Refresh()
  Assert-PrivateAcl $dir
  return $dir.FullName
}

function Write-NewPrivateFile([string]$Path, [byte[]]$Bytes) {
  $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
  try { $stream.Write($Bytes, 0, $Bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
  Assert-PrivateAcl ([IO.FileInfo]::new($Path))
}

function New-AndroidMaterial([string]$Directory, [string]$Password) {
  $Directory = New-PrivateDirectory $Directory
  $file = Join-Path $Directory 'lfn-release.p12'
  if (Test-Path -LiteralPath $file) { throw 'Existing keystore. Generation cancelled.' }
  if (!$keytool) {
    $encoded = New-AndroidPkcs12 $Password
    try { Write-NewPrivateFile $file $encoded } finally { [Array]::Clear($encoded) }
    return Read-Certificate $file $Password 'Android'
  }
  # keytool's default alias is mykey. PKCS12 has one password for the store and the private key.
  Invoke-Tool -Program $keytool -Arguments @('-genkeypair', '-noprompt', '-storetype', 'PKCS12',
    '-keyalg', 'RSA', '-keysize', '4096', '-sigalg', 'SHA256withRSA', '-validity', '10950',
    '-dname', 'CN=LFN Android Release', '-keystore', $file, '-storepass:env', 'LFN_LOCAL_STORE_PASS') -KeytoolPassword $Password
  return Read-Certificate $file $Password 'Android'
}

# Local-only custody. Protect the random 32-byte password and the encrypted
# PKCS#12 together so a partial write never separates the two files.
function New-LocalAndroidIdentity([string]$Directory) {
  $Directory = New-PrivateDirectory $Directory
  $seed = [Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
  $p12 = $payload = $null
  try {
    $p12 = New-AndroidPkcs12 ([Convert]::ToHexString($seed))
    $payload = [byte[]]::new(32 + $p12.Length)
    $seed.CopyTo($payload, 0)
    $p12.CopyTo($payload, 32)
    $sealed = [Security.Cryptography.ProtectedData]::Protect($payload, $null, 'CurrentUser')
    Write-NewPrivateFile (Join-Path $Directory 'lfn-android.dpapi') $sealed
  } finally {
    [Array]::Clear($seed)
    if ($p12) { [Array]::Clear($p12) }
    if ($payload) { [Array]::Clear($payload) }
  }
  Invoke-LocalAndroidKey -Directory $Directory
}

function Assert-AndroidKeyPair($Certificate) {
  $hash = [Security.Cryptography.HashAlgorithmName]::SHA256
  $padding = [Security.Cryptography.RSASignaturePadding]::Pkcs1
  $private = $public = $null
  try {
    $private = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($Certificate)
    $public = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($Certificate)
    $challenge = [Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    if (!$private -or $private.KeySize -ne 4096 -or !$public.VerifyData($challenge,
        $private.SignData($challenge, $hash, $padding), $hash, $padding)) { throw 'Android signature verification failed.' }
  } finally {
    if ($private) { $private.Dispose() }
    if ($public) { $public.Dispose() }
  }
}

# Return only public metadata; never send a certificate object or the key to the pipeline.
function Invoke-LocalAndroidKey([string]$Directory, [string]$ExpectedSigner,
    [string]$Destination, [string]$BackupPassword) {
  if ($Destination -and (!$ExpectedSigner -or $BackupPassword -cnotmatch '^[!-~]{20,128}\z')) {
    throw 'Backup requires a pinned certificate and a strong password.'
  }
  $file = [IO.FileInfo]::new((Get-ExternalPath (Join-Path $Directory 'lfn-android.dpapi')))
  Assert-PrivateAcl $file.Directory
  Assert-PrivateAcl $file
  if ($file.Length -lt 32 -or $file.Length -gt 64KB) { throw 'Invalid local store.' }
  $payload = $seed = $p12 = $cert = $rsa = $backup = $check = $null
  try {
    $payload = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($file.FullName), $null, 'CurrentUser')
    if ($payload.Length -le 32) { throw 'Invalid local store.' }
    $seed = [byte[]]::new(32)
    $p12 = [byte[]]::new($payload.Length - 32)
    [Array]::Copy($payload, $seed, 32)
    [Array]::Copy($payload, 32, $p12, 0, $p12.Length)
    $flags = [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    if ($Destination) { $flags = $flags -bor [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::Exportable }
    $cert = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12($p12, [Convert]::ToHexString($seed), $flags)
    $pin = $cert.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256)
    if (($ExpectedSigner -and (Get-AndroidPin $ExpectedSigner) -cne $pin) -or
        (Get-AndroidAlias $p12) -cne 'mykey' -or $cert.Subject -cne 'CN=LFN Android Release' -or
        $cert.NotBefore -gt (Get-Date) -or $cert.NotAfter -le (Get-Date)) { throw 'Unexpected Android identity.' }
    Assert-AndroidKeyPair $cert
    if ($Destination) {
      $rsa = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
      $backup = ConvertTo-AndroidPkcs12 $cert $rsa $BackupPassword
      $check = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12(
        $backup, $BackupPassword, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
      if ($check.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256) -cne $pin -or
          (Get-AndroidAlias $backup) -cne 'mykey') { throw 'Backup identity changed.' }
      Assert-AndroidKeyPair $check
      $destinationPath = Join-Path (New-PrivateDirectory $Destination) 'lfn-release.p12'
      Write-NewPrivateFile $destinationPath $backup
      $verifiedBackup = Read-Certificate $destinationPath $BackupPassword Android -ExpectedSigner $pin
      $verifiedBackup.Clear()
      Write-Host "Verified password-protected backup: $destinationPath"
    }
    return [pscustomobject]@{ ApplicationId='com.lfn.launcher'; SHA256=$pin; ValidUntil=$cert.NotAfter.ToString('yyyy-MM-dd'); Verified=$true }
  } finally {
    if ($rsa) { $rsa.Dispose() }
    if ($check) { $check.Dispose() }
    if ($cert) { $cert.Dispose() }
    if ($backup) { [Array]::Clear($backup) }
    if ($seed) { [Array]::Clear($seed) }
    if ($p12) { [Array]::Clear($p12) }
    if ($payload) { [Array]::Clear($payload) }
  }
}

function Send-SigningSecret([string]$Name, [string]$Value) {
  if (!$Value -or [Text.Encoding]::UTF8.GetByteCount($Value) -gt 48KB) { throw "Invalid size: $Name." }
  $platform = @($requested | Where-Object { $Name -cin $groups[$_] })
  if ($platform.Count -ne 1) { throw 'Unexpected secret name.' }
  $path = "$api/environments/lfn-signing/secrets"
  $blocked = @($Name) + $legacy[$platform[0]]
  if (@(Get-Entries $path 'secrets' | Where-Object { $_.name -in $blocked }).Count) {
    throw "Secret conflict immediately before upload: $Name."
  }
  Invoke-Tool -Program $gh -Arguments @('secret', 'set', $Name, '--repo', $repo, '--env', 'lfn-signing') -Stdin $Value
  Write-Host "Stored lfn-signing/$Name"
}

# Dispatch: nothing above this point launches a program, opens a credential or changes configuration.
if ($localMode) {
  if ($WhatIfPreference) { Write-Output "Offline only: $Mode (no file writes or network)."; return }
  if (!$Authorize -or !$IsWindows -or $env:CI -or $env:GITHUB_ACTIONS) { throw 'Use -Authorize in a private Windows session, not CI.' }
  $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
  $ownerSid = $identity.User
  if ($identity.IsSystem -or $identity.IsGuest -or $identity.IsAnonymous -or $ownerSid.Value -in 'S-1-5-19','S-1-5-20') {
    throw 'Expected a personal Windows account.'
  }
  $localRoot = [Environment]::GetFolderPath('LocalApplicationData')
  $localDirectory = Join-Path $localRoot 'LFN-signing'
  if (!$PSCmdlet.ShouldProcess($localDirectory, $Mode)) { return }
  if ($Mode -eq 'CreateAndroid') {
    New-LocalAndroidIdentity $localDirectory
  } else {
    $localPin = Get-AndroidPin $AndroidSignerSha256
    if (!$BackupDirectory) { $BackupDirectory = Join-Path $localDirectory 'backup' }
    $BackupDirectory = Get-ExternalPath $BackupDirectory -NewDirectory
    try {
      $password = Read-Private 'New Android backup password (save in a password manager)'
      if ($password -cnotmatch '^[!-~]{20,128}\z' -or $password -cne (Read-Private 'Confirm backup password')) {
        throw 'Use 20-128 printable ASCII characters without spaces and confirm exactly.'
      }
      Invoke-LocalAndroidKey -Directory $localDirectory -ExpectedSigner $localPin -Destination $BackupDirectory -BackupPassword $password
    } finally { $password = $null }
  }
  return
}
if ($Mode -eq 'Plan' -or $WhatIfPreference) {
  Write-Output "Offline plan only: github.com/$repo; main baseline if unprotected, creation and immutable v* tag rules."
  Write-Output 'lfn-signing / lfn-release: human approval, prevent self-review, only main and v*, readiness false.'
  Write-Output 'Preview downloads (preview-*): no production certificates. Formal Release (v*) still requires all platforms.'
  Write-Output 'Android: import the existing single-key PKCS12 with its historical certificate SHA-256, or explicitly generate a first identity (keytool or .NET).'
  if ($AndroidKeystore) { [void](Get-AndroidPin $AndroidSignerSha256) }
  Write-Output "First Android provisioning pins the public certificate SHA-256 in lfn-signing/$pinName."
  Write-Output 'Windows: sign and verify six project binaries before packaging, then sign and verify Setup.exe separately.'
  Write-Output 'This setup expects a CA-issued code-signing PFX, not a self-signed certificate or hosted SignPath key. See docs/lfn-signing-setup.md.'
  foreach ($platform in $groups.Keys) {
    Write-Output "$platform (requested: $($platform -in $requested)): $($groups[$platform] -join ', ')"
  }
  return
}
if ($Mode -eq 'Apply' -and !$Authorize) { throw 'Apply requires -Authorize.' }
if ($Mode -eq 'Audit' -and ($Authorize -or $requested.Count -or $KeyDirectory)) { throw 'Audit accepts reviewer names only.' }
if (!$SigningReviewer) { throw 'Specify -SigningReviewer.' }
if (!$ReleaseReviewer) { $ReleaseReviewer = $SigningReviewer }
if ($KeyDirectory -and !$GenerateAndroid) { throw '-KeyDirectory requires -GenerateAndroid.' }
if ($Mode -eq 'Apply' -and !$PSCmdlet.ShouldProcess($repo, 'Initialize protections and selected signing materials')) { return }
$gh = (Get-Command gh -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$initial = Get-SetupState
if ($Mode -eq 'Audit') {
  foreach ($name in $gates.Keys) { Write-Output "$name : $($gates[$name])=$($initial.Ready[$name])" }
  Write-Output "lfn-signing : $pinName present=$([bool]$initial.Pin)"
  foreach ($platform in $groups.Keys) {
    $missing = @($groups[$platform] | Where-Object { $_ -notin $initial.Secrets })
    Write-Output "$platform missing canonical names: $($missing -join ', ')"
  }
  if ($initial.New.Count -or $initial.Rules.Count -or $initial.MissingGates.Count) { throw 'Missing ruleset(s), environment(s) or readiness variable(s).' }
  Write-Output 'Protection metadata checked. Confirm administrator bypass is disabled in Settings. Secret contents not checked.'
  return
}
$material = @{}
try {
  if ($requested.Count) {
    if (!$IsWindows) { throw 'Provision signing materials on Windows with a local ACL-capable drive.' }
    $ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    if ($GenerateAndroid) {
      $keytool = Get-Command keytool.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
      if (!$KeyDirectory) { $KeyDirectory = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'LFN-signing' }
      $KeyDirectory = Get-ExternalPath $KeyDirectory -NewDirectory
      $password = Read-Private 'New Android PKCS12 password (save in your password manager first)'
      if ($password -cnotmatch '^[!-~]{20,128}\z' -or $password -cne (Read-Private 'Confirm Android password')) {
        throw 'Use 20-128 printable ASCII characters without spaces and confirm exactly.'
      }
      $material.ANDROID_STORE_PASSWORD = $material.ANDROID_KEY_PASSWORD = $password
    } elseif ($AndroidKeystore) {
      $historicalPin = Get-AndroidPin $AndroidSignerSha256
      $path = Get-ExternalPath $AndroidKeystore
      $password = Read-Private 'Existing Android PKCS12 password'
      $android = Read-Certificate $path $password 'Android' -ExpectedSigner $historicalPin
      $material.ANDROID_STORE_PASSWORD = $material.ANDROID_KEY_PASSWORD = $password
    }
    if ($WindowsCertificate) {
      $material.WINDOWS_CERTIFICATE_PASSWORD = Read-Private 'Windows PFX password'
      $material.WINDOWS_CERTIFICATE_BASE64 = Read-Certificate (Get-ExternalPath $WindowsCertificate) $material.WINDOWS_CERTIFICATE_PASSWORD 'Windows'
    }
    if ($MacOSCertificate) {
      $material.MACOS_CERTIFICATE_PASSWORD = Read-Private 'Developer ID Application P12 password'
      $material.MACOS_NOTARIZATION_APPLE_ID = Read-Private 'Apple ID for notarization'
      $material.MACOS_NOTARIZATION_TEAM_ID = Read-Private 'Apple Team ID'
      $material.MACOS_NOTARIZATION_PASSWORD = Read-Private 'Apple app-specific password'
      if ($material.MACOS_NOTARIZATION_APPLE_ID -notmatch '^[^@\s]+@[^@\s]+$' -or
          $material.MACOS_NOTARIZATION_TEAM_ID -cnotmatch '^[A-Z0-9]{10}$') { throw 'Invalid Apple ID or Team ID format.' }
      $material.MACOS_CERTIFICATE_BASE64 = Read-Certificate (Get-ExternalPath $MacOSCertificate) $material.MACOS_CERTIFICATE_PASSWORD 'macOS' $material.MACOS_NOTARIZATION_TEAM_ID
    }
  }
  Initialize-Guards $initial
  $verified = Get-SetupState
  Assert-GuardsReady $verified $initial.Reviewers
  if ($requested.Count -and $verified.ManualBypassCheck.Count) {
    $names = $verified.ManualBypassCheck -join ', '
    $answer = Read-Host "API omits bypass status for $names. Check Settings > Environments: admin bypass OFF. Type VERIFIED"
    if ($answer -cne 'VERIFIED') { throw 'Administrator bypass not confirmed. No key generation or upload.' }
    Assert-GuardsReady (Get-SetupState) $initial.Reviewers
  }
  $expectedPin = $initial.Pin
  if ('Android' -in $requested) {
    if ($GenerateAndroid) {
      $android = New-AndroidMaterial $KeyDirectory $material.ANDROID_STORE_PASSWORD
      Write-Host 'Created private lfn-release.p12. Back it up outside the repository even on subsequent upload failure.'
    }
    $material.ANDROID_KEY_ALIAS = $android.Alias
    $material.ANDROID_KEYSTORE_BASE64 = $android.Base64
    $expectedPin = $android.Pin
    $android.Clear()
    if ($expectedPin -cnotmatch '^[0-9A-F]{64}\z') { throw 'Invalid Android certificate hash.' }
    $variables = "$api/environments/lfn-signing/variables"
    Add-Remote $variables @{ name = $pinName; value = $expectedPin }
    $storedPin = Get-Remote "$variables/$pinName"
    if ($storedPin.value -cne $expectedPin) { throw 'Android fingerprint read-back failed.' }
    Write-Host "Public Android certificate SHA-256: $expectedPin"
  }
  foreach ($platform in $requested) {
    foreach ($key in $groups[$platform]) { Send-SigningSecret $key $material[$key] }
  }
  $requested = @()
  $final = Get-SetupState
  Assert-GuardsReady $final $initial.Reviewers
  if ($expectedPin -cne $final.Pin) { throw 'Android certificate fingerprint changed during setup.' }
  foreach ($key in $material.Keys) { if ($key -notin $final.Secrets) { throw "Missing uploaded name: $key." } }
  Write-Output 'Setup verified by metadata. Both gates remain false. Confirm administrator bypass is disabled in Settings.'
} finally {
  $password = $null
  $android = $null
  $material.Clear()
}
