using namespace System.Security.Cryptography.X509Certificates

[CmdletBinding()]
param(
  [Parameter(Mandatory)] [string[]]$Path,
  [string]$CertificatePath,
  [string]$CertificatePassword = $env:WINDOWS_CERTIFICATE_PASSWORD,
  [string]$TimestampUrl = 'http://timestamp.digicert.com'
)
$ErrorActionPreference = 'Stop'

function Find-SignTool {
  $kitsRoot = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits/10/bin'
  $sdk = Get-ChildItem -Path "$kitsRoot/*/x64/signtool.exe" -File -ErrorAction SilentlyContinue |
    Sort-Object FullName -Descending | Select-Object -First 1
  if (!$sdk) { throw 'Install the Windows SDK x64 signing tools.' }
  return $sdk.FullName
}

if (!$CertificatePassword -or (!$CertificatePath -and !$env:WINDOWS_CERTIFICATE_BASE64)) {
  throw 'The Windows code signing certificate and password are required.'
}
if (!$IsWindows) { throw 'Windows signing requires PowerShell 7 on Windows.' }
$signTool = Find-SignTool
$files = foreach ($file in $Path) {
  $item = Get-Item -LiteralPath $file
  if ($item -isnot [IO.FileInfo] -or !$item.Length -or $item.LinkType -or $item.Extension -notin '.exe','.dll') {
    throw "Expected a nonempty Windows application file: $file"
  }
  $item.FullName
}
if (!$files) { throw 'No Windows binaries to sign.' }

# Use only a temporary key container on a disposable runner. SignTool sees the
# certificate thumbprint, never a PFX password or certificate environment.
$certs = [X509Certificate2Collection]::new()
$store = [X509Store]::new([StoreName]::My, [StoreLocation]::CurrentUser)
$added = $false
try {
  $blob = if ($CertificatePath) {
    [IO.File]::ReadAllBytes((Get-Item -LiteralPath $CertificatePath).FullName)
  } else {
    [Convert]::FromBase64String($env:WINDOWS_CERTIFICATE_BASE64)
  }
  $env:WINDOWS_CERTIFICATE_BASE64 = $env:WINDOWS_CERTIFICATE_PASSWORD = $null
  $certs.Import([byte[]]$blob, $CertificatePassword, [X509KeyStorageFlags]::UserKeySet)
  $CertificatePassword = $null
  $leaves = @($certs | Where-Object HasPrivateKey)
  if ($leaves.Count -ne 1) { throw 'Expected one code signing private key.' }
  $leaf = $leaves[0]
  $eku = $leaf.Extensions['2.5.29.37']
  $now = Get-Date
  if ($leaf.Subject -eq $leaf.Issuer -or $now -lt $leaf.NotBefore -or $now -ge $leaf.NotAfter -or
      !$eku -or $eku.EnhancedKeyUsages.Value -notcontains '1.3.6.1.5.5.7.3.3') {
    throw 'Expected a current, CA-issued code signing certificate.'
  }
  $store.Open([OpenFlags]::ReadWrite)
  if ($store.Certificates.Find([X509FindType]::FindByThumbprint, $leaf.Thumbprint, $false).Count) {
    throw 'The runner already contains this certificate. Use a clean runner.'
  }
  $store.Add($leaf)
  $added = $true
  foreach ($file in $files) {
    & $signTool sign /fd SHA256 /tr $TimestampUrl /td SHA256 /s My /sha1 $leaf.Thumbprint $file
    if ($LASTEXITCODE) { throw "SignTool failed to sign: $file" }
    & $signTool verify /pa /all /tw /v $file
    if ($LASTEXITCODE) { throw "Authenticode verification failed: $file" }
    $signature = Get-AuthenticodeSignature -LiteralPath $file
    if ($signature.Status -ne 'Valid' -or !$signature.TimeStamperCertificate -or
        $signature.SignerCertificate.Thumbprint -cne $leaf.Thumbprint) {
      throw "Unexpected Windows publisher, trust or timestamp: $file"
    }
    Write-Host "Signed and verified: $file"
  }
} finally {
  try {
    if ($added) { $store.Remove($leaf) }
  } finally {
    $store.Dispose()
    foreach ($cert in $certs) { $cert.Dispose() }
    if ($blob) { [Array]::Clear($blob, 0, $blob.Length) }
  }
}
