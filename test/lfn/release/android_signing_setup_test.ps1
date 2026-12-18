#requires -Version 7.5
# Offline: never invokes Apply, a JDK, GitHub, or a real credential.
$ErrorActionPreference = 'Stop'
$setup = Join-Path $PSScriptRoot '../../../scripts/setup_signing_environment.ps1'
. $setup -Mode Plan | Out-Null
function MustReject([scriptblock]$Operation) {
  try { $null = & $Operation } catch { return }
  throw 'Invalid input was accepted.'
}
MustReject { & $setup -Mode Plan -GenerateAndroid -AndroidKeystore unused -AndroidSignerSha256 ('0'*64) }
MustReject { & $setup -Mode Plan -AndroidKeystore unused }
MustReject { & $setup -Mode Plan -AndroidKeystore unused -AndroidSignerSha256 'bad-pin' }
MustReject { & $setup -Mode CreateAndroid -GenerateAndroid }
MustReject { & $setup -Mode BackupAndroid -GenerateAndroid -WhatIf }
MustReject { & $setup -Mode CreateAndroid -GenerateAndroid -WindowsCertificate unused -WhatIf }
MustReject { & $setup -Mode Apply -BackupDirectory unused -WhatIf }
[void](& $setup -Mode CreateAndroid -GenerateAndroid -WhatIf)
$pass = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
$bytes = New-AndroidPkcs12 $pass
$cert = $null
try {
  if ((Get-AndroidAlias $bytes) -cne 'mykey') { throw 'Unexpected key alias.' }
  $cert = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12(
    $bytes, $pass, [Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet)
  if (!$cert.HasPrivateKey -or $cert.NotAfter -lt (Get-Date).AddYears(25)) { throw 'Missing key or insufficient validity.' }
  $hash = [Security.Cryptography.HashAlgorithmName]::SHA256
  $pad = [Security.Cryptography.RSASignaturePadding]::Pkcs1
  $private = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert)
  $public = [Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($cert)
  try {
    $message = [Text.Encoding]::UTF8.GetBytes('LFN signing setup test only')
    $signature = $private.SignData($message, $hash, $pad)
    if ($private.KeySize -ne 4096 -or !$public.VerifyData($message, $signature, $hash, $pad)) { throw 'Signature verification failed.' }
  } finally { $private.Dispose(); $public.Dispose() }
  $pin = $cert.GetCertHashString($hash)
  [void](& $setup -Mode Plan -AndroidKeystore unused -AndroidSignerSha256 $pin)
  if ($IsWindows) {
    $ownerSid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $dir = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('LFN-sign-test-' + [guid]::NewGuid().ToString('N'))
    $file = Join-Path $dir 'lfn-release.p12'
    $keytool = $null
    try {
      $sample = New-AndroidMaterial $dir $pass
      $expected = $sample.Pin.ToLowerInvariant() -replace '(..)(?=.)', '$1:'
      $checked = Read-Certificate $file $pass Android -ExpectedSigner $expected
      if ($checked.Pin -cne $sample.Pin -or $checked.Alias -cne 'mykey') { throw 'Pin or alias mismatch.' }
      MustReject { Read-Certificate $file $pass Android -ExpectedSigner $pin }
      MustReject { Read-Certificate $file 'wrong-password' Android -ExpectedSigner $expected }
      MustReject { New-AndroidMaterial $dir $pass }
    } finally {
      if (Test-Path -LiteralPath $file) { Remove-Item -LiteralPath $file -Force }
      if (Test-Path -LiteralPath $dir) { [IO.Directory]::Delete($dir) }
    }
    $vault = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) ('LFN-vault-test-' + [guid]::NewGuid().ToString('N'))
    $vaultFile = Join-Path $vault 'lfn-android.dpapi'
    $dest = Join-Path $vault 'backup'
    $backupFile = Join-Path $dest 'lfn-release.p12'
    try {
      $first = New-LocalAndroidIdentity $vault
      if (!$first.Verified -or $first.SHA256 -cnotmatch '^[A-F0-9]{64}$') { throw 'Missing signing identity.' }
      MustReject { New-LocalAndroidIdentity $vault }
      MustReject { Invoke-LocalAndroidKey $vault $pin $dest $pass }
      MustReject { Invoke-LocalAndroidKey $vault $first.SHA256 $dest 'short' }
      if (Test-Path -LiteralPath $dest) { throw 'Invalid request wrote a backup.' }
      $second = Invoke-LocalAndroidKey $vault $first.SHA256 $dest $pass
      if (!$second.Verified -or $second.SHA256 -cne $first.SHA256) { throw 'Recovered a different signer.' }
      MustReject { Invoke-LocalAndroidKey $vault $first.SHA256 $dest $pass }
      $restored = Read-Certificate $backupFile $pass Android -ExpectedSigner $first.SHA256
      if ($restored.Alias -cne 'mykey' -or $restored.Pin -cne $first.SHA256) { throw 'Unexpected backup.' }
      MustReject { Read-Certificate $backupFile 'not-the-password' Android }
      $corrupt = [IO.File]::ReadAllBytes($vaultFile)
      $corrupt[-1] = $corrupt[-1] -bxor 1
      [IO.File]::WriteAllBytes($vaultFile, $corrupt)
      MustReject { Invoke-LocalAndroidKey $vault $first.SHA256 }
    } finally {
      foreach ($f in $backupFile,$vaultFile) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
      foreach ($d in $dest,$vault) { if (Test-Path -LiteralPath $d) { [IO.Directory]::Delete($d) } }
    }
    Write-Output 'PASS: local DPAPI, certificate continuity, portable restore, tampering, bad passwords and duplicate protection.'
  }
  Write-Output 'PASS: ephemeral RSA-4096, PKCS12, signing, validation and offline input guards.'
} finally {
  if ($cert) { $cert.Dispose() }
  [Array]::Clear($bytes)
  $pass = $null
}
