<#
Turns the bundle from tool\build-windows.ps1 into the downloadable files:
  powershell -ExecutionPolicy Bypass -File tool\package-windows.ps1 -Bundle <bundle-dir> [-Out DIR] [-Test]
Output (default DIR = dist\):
  ibirapay-wallet-<V>-windows-x64-setup.exe   Inno Setup installer (installer\ibirapay-wallet.iss), per user, no admin, UNSIGNED
  ibirapay-wallet-<V>-windows-x64.zip         portable: one folder with the bundle and LEIA-ME.txt, no install
  SHA256SUMS                               sha256sum format ("<hash>  <file>"), both files; lines of other files already in DIR
                                           (the Linux package) are kept as long as those files are still there
V comes ONLY from the bundle dir name (ibirapay-wallet-windows-<X.Y.Z>-main.<sha>+<build>); there is no way to override it.
A release bundle is refused unless it is exactly what tool\build-windows.ps1 (release) attested (every file, byte for byte, and no
extra one), was built from HEAD == origin/main, and carries a Spark DLL listed in tool\spark-dll.sha256 (checked again here).
-Test packages a TEST bundle (dir name with test-): the files keep the test label, no SHA256SUMS is written, nothing to publish.
The installer and the zip are NOT code-signed (owner decision): SmartScreen warns on first run, LEIA-ME.txt and the README say what
to click. SHA256SUMS is the only integrity check, so sign it afterwards like the Linux release (README, "Windows").
ISCC.exe: env ISCC, else Inno Setup 6 under Program Files (x86), Program Files or %LOCALAPPDATA%\Programs.
#>
param([Parameter(Mandatory = $true)][string]$Bundle, [string]$Out, [switch]$Test)
$Tool = 'package-windows'
. (Join-Path $PSScriptRoot 'windows-common.ps1')

$repo = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath $Bundle -PathType Container)) { Die "usage: package-windows.ps1 -Bundle <bundle-dir> [-Out DIR] [-Test]; '$Bundle' is not a folder" }
$bundlePath = (Get-Item -LiteralPath $Bundle).FullName.TrimEnd('\')
$bn = Split-Path -Leaf $bundlePath
if ($Test) {
  if ($bn -notmatch '^ibirapay-wallet-windows-(\d+\.\d+\.\d+-test-[0-9A-Za-z._-]+\.[0-9a-f]{7})\+(\d+)$') { Die "-Test wants a bundle from build-windows.ps1 -Test (name with test-), not '$bn'" }
  Write-Host 'package-windows: WARNING: TEST build, do not publish it (no SHA256SUMS is written)'
} else {
  if ($bn -notmatch '^ibirapay-wallet-windows-(\d+\.\d+\.\d+-main\.[0-9a-f]{7})\+(\d+)$') { Die "'$bn' is not a release bundle (ibirapay-wallet-windows-X.Y.Z-main.<sha>+<build>): a test or unverified build is never packaged as a release" }
}
$Version = $Matches[1]
$build = $Matches[2]
$null = $Version -match '^(\d+\.\d+\.\d+)'
$numeric = '{0}.{1}' -f $Matches[1], $build

foreach ($f in 'ibirapay_wallet.exe', 'flutter_windows.dll', 'breez_sdk_spark_flutter.dll', 'vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll', 'data\flutter_assets', 'data\app.so') {
  if (-not (Test-Path -LiteralPath (Join-Path $bundlePath $f))) { Die "$bundlePath does not look like the Windows bundle: $f is missing" }
}
if (-not $Test) {
  # Provenance. The bundle name is only a label: what counts is the attestation written by the release build, outside dist\.
  $sha = ($Version -split '\.' | Select-Object -Last 1)
  $attFile = Join-Path (Get-AttestDir) "$sha+$build.sha256"
  if (-not (Test-Path -LiteralPath $attFile -PathType Leaf)) { Die "no build attestation at ${attFile}: this bundle was not made by tool\build-windows.ps1 (release) on this machine" }
  $att = @(Get-Content -LiteralPath $attFile)
  $hdr = @{}
  $want = @()
  foreach ($l in $att) {
    if ($l -match '^(commit|build|channel|version|spark_sdk)=(\S+)$') { $hdr[$Matches[1]] = $Matches[2] }
    elseif ($l -match '^[0-9a-f]{64}  \S.*$') { $want += $l }
    elseif ($l.Trim() -ne '') { Die "malformed attestation line in ${attFile}: '$l'" }
  }
  Invoke-Native git @('-C', $repo, 'fetch', '-q', 'origin')
  $head = Get-NativeText git @('-C', $repo, 'rev-parse', 'HEAD')
  if ((Get-NativeText git @('-C', $repo, 'status', '--porcelain')) -ne '') { Die 'there are uncommitted changes in the repository' }
  if ($head -ne (Get-NativeText git @('-C', $repo, 'rev-parse', 'origin/main'))) { Die 'HEAD is not origin/main: package from the release checkout' }
  if ($hdr['channel'] -ne 'main' -or $hdr['commit'] -ne $head -or $hdr['build'] -ne $build) { Die "the attestation ($($hdr['channel']) $($hdr['commit']) build $($hdr['build'])) is not for HEAD $head build $build" }
  if (-not $head.StartsWith($sha)) { Die "the bundle name says commit $sha, HEAD is $head" }
  $pin = Get-SparkPin (Join-Path $repo 'pubspec.yaml')
  if ($hdr['spark_sdk'] -ne $pin.Commit) { Die "the attestation was made for SDK $($hdr['spark_sdk']), pubspec.yaml pins $($pin.Commit)" }
  $have = @(Get-BundleHashes $bundlePath)
  $diff = @(Compare-Object -ReferenceObject $want -DifferenceObject $have -CaseSensitive)
  if ($diff.Count -gt 0) { Die "the bundle is not what the release build produced ($($diff.Count) file difference(s), first: $($diff[0].InputObject)): refusing to package it" }
  $msg = Test-SparkDll (Join-Path $bundlePath 'breez_sdk_spark_flutter.dll') $pin.Commit (Join-Path $repo 'tool\spark-dll.sha256')
  if ($msg -ne '') { Die "the Spark library of this bundle is not a reviewed one: $msg" }
  Write-Host "package-windows: bundle matches the build attestation $attFile"
}
$leiame = Join-Path $repo 'installer\LEIA-ME.txt'
$iss = Join-Path $repo 'installer\ibirapay-wallet.iss'
foreach ($f in $leiame, $iss) { if (-not (Test-Path -LiteralPath $f)) { Die "missing $f" } }

$iscc = $env:ISCC
if (-not $iscc) {
  $cands = @()
  foreach ($base in ${env:ProgramFiles(x86)}, $env:ProgramFiles, (Join-Path $env:LOCALAPPDATA 'Programs')) {
    if ($base) { $cands += (Join-Path $base 'Inno Setup 6\ISCC.exe') }
  }
  foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $iscc = $c; break } }
}
if (-not $iscc -or -not (Test-Path -LiteralPath $iscc)) { Die 'ISCC.exe not found (Inno Setup 6): install it or set ISCC' }

if (-not $Out) { $Out = Join-Path $repo 'dist' }
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$Out = (Get-Item -LiteralPath $Out).FullName.TrimEnd('\')
$setupBase = "ibirapay-wallet-$Version-windows-x64-setup"
$zipName = "ibirapay-wallet-$Version-windows-x64.zip"
$setupPath = Join-Path $Out "$setupBase.exe"
$zipPath = Join-Path $Out $zipName
foreach ($p in $setupPath, $zipPath) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }

# 1. The installer.
Invoke-Native $iscc @('/Qp', "/DAppVersion=$Version", "/DNumericVersion=$numeric", "/DBundleDir=$bundlePath", "/DOutputDir=$Out", "/DOutputName=$setupBase", $iss)
if (-not (Test-Path -LiteralPath $setupPath)) { Die "ISCC finished but $setupPath does not exist" }

# 2. The portable zip: one top folder, so extracting never spills files into the user's folder.
$stage = Join-Path ([IO.Path]::GetTempPath()) ('ibirapay-wallet-zip-' + [Guid]::NewGuid().ToString('N'))
try {
  $top = Join-Path $stage "ibirapay-wallet-$Version-windows-x64"
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  Copy-Item -LiteralPath $bundlePath -Destination $top -Recurse
  Copy-Item -LiteralPath $leiame -Destination (Join-Path $top 'LEIA-ME.txt')
  # Entries are written one by one with '/' separators: ZipFile.CreateFromDirectory on Windows PowerShell 5.1 (.NET Framework) writes
  # '\', which the zip format does not allow and Linux/macOS extractors and tool\sign-windows-release.sh refuse.
  Add-Type -AssemblyName System.IO.Compression
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $topName = Split-Path -Leaf $top
  $fs = [IO.File]::Open($zipPath, [IO.FileMode]::CreateNew)
  try {
    $za = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
    try {
      foreach ($f in (Get-ChildItem -LiteralPath $top -Recurse -File -Force | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($top.Length + 1).Replace('\', '/')
        $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($za, $f.FullName, "$topName/$rel", [IO.Compression.CompressionLevel]::Optimal)
      }
    } finally { $za.Dispose() }
  } finally { $fs.Dispose() }
} finally {
  if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
}
if (-not (Test-Path -LiteralPath $zipPath)) { Die "the zip was not created: $zipPath" }

# 3. SHA256SUMS (release only: a test package gets none, so it cannot be signed or published by mistake).
if (-not $Test) {
  $mine = @("$setupBase.exe", $zipName)
  $lines = @()
  $sums = Join-Path $Out 'SHA256SUMS'
  if (Test-Path -LiteralPath $sums) {
    foreach ($l in (Get-Content -LiteralPath $sums)) {
      if ($l -match '^[0-9a-f]{64}  (.+)$') {
        $n = $Matches[1]
        if (($mine -notcontains $n) -and (Test-Path -LiteralPath (Join-Path $Out $n))) { $lines += $l }
      }
    }
  }
  foreach ($n in $mine) { $lines += ('{0}  {1}' -f (Get-FileHash -LiteralPath (Join-Path $Out $n) -Algorithm SHA256).Hash.ToLower(), $n) }
  $lines = @($lines | Sort-Object { ($_ -split '  ', 2)[1] })
  [IO.File]::WriteAllText($sums, (($lines -join "`n") + "`n"), (New-Object Text.ASCIIEncoding))

}

Write-Host "package-windows: $setupPath"
Write-Host "package-windows: $zipPath"
if (-not $Test) {
  Write-Host "package-windows: $sums"
  Write-Host 'package-windows: NOT signed: tool/sign-windows-release.sh SHA256SUMS (on the machine with the YubiKey, README "Windows")'
}
Write-Output $setupPath
Write-Output $zipPath
if (-not $Test) { Write-Output $sums }
