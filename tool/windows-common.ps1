# Shared by tool\build-spark-windows.ps1, tool\build-windows.ps1 and tool\package-windows.ps1 (dot-sourced, not run alone).
# PowerShell 5.1 compatible, ASCII only (5.1 reads a BOM-less script as ANSI). The caller sets $Tool before dot-sourcing.
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Die([string]$Message) { throw ('{0}: {1}' -f $Tool, $Message) }

# A fresh ssh/service session can have a stale Path; the tools in C:\dev are on the machine and user Path.
function Update-PathFromRegistry {
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
}

# Runs a native program, shows its output, dies on a non-zero exit. The local Continue keeps 5.1 from turning a native
# program's stderr (git progress, cargo) into a terminating error; Out-Host keeps the output out of the function's result.
function Invoke-Native([string]$Exe, [string[]]$Arguments) {
  $ErrorActionPreference = 'Continue'
  & $Exe @Arguments | Out-Host
  $code = $LASTEXITCODE
  if ($code -ne 0) { Die ('{0} {1} failed with exit code {2}' -f (Split-Path -Leaf $Exe), ($Arguments -join ' '), $code) }
}

# Same, but returns stdout as one trimmed string (stderr dropped).
function Get-NativeText([string]$Exe, [string[]]$Arguments) {
  $ErrorActionPreference = 'Continue'
  $out = & $Exe @Arguments 2>$null
  $code = $LASTEXITCODE
  if ($code -ne 0) { Die ('{0} {1} failed with exit code {2}' -f (Split-Path -Leaf $Exe), ($Arguments -join ' '), $code) }
  return (($out | Out-String).Trim())
}

# The breez_sdk_spark_flutter git dependency of pubspec.yaml: Url and Commit (40 hex). Only the one block is read.
function Get-SparkPin([string]$Pubspec) {
  $in = $false; $url = ''; $ref = ''
  foreach ($line in (Get-Content -LiteralPath $Pubspec)) {
    if ($line -match '^  breez_sdk_spark_flutter:\s*$') { $in = $true; continue }
    if (-not $in) { continue }
    if ($line -match '^  \S') { break }
    if ($line -match '^\s+url:\s*(\S+)\s*(#.*)?$') { $url = $Matches[1] }
    if ($line -match '^\s+ref:\s*([0-9a-f]{40})\s*(#.*)?$') { $ref = $Matches[1] }
  }
  if ($ref -eq '') { Die 'pubspec.yaml has no 40-hex ref (commit) for breez_sdk_spark_flutter' }
  if ($url -notmatch '^https://') { Die 'pubspec.yaml has no https url for breez_sdk_spark_flutter' }
  return [pscustomobject]@{ Url = $url; Commit = $ref }
}

# Where tool\build-spark-windows.ps1 leaves the DLL for a commit (env SPARK_OUT_ROOT moves the root).
function Get-SparkDllPath([string]$Commit) {
  $root = $env:SPARK_OUT_ROOT
  if (-not $root) { $root = Join-Path $env:LOCALAPPDATA 'ibirapay-spark-windows' }
  return (Join-Path (Join-Path $root $Commit.Substring(0, 12)) 'breez_sdk_spark_flutter.dll')
}

# Is this DLL a reviewed build of this SDK commit? '' = yes, otherwise the reason and how to fix it.
# Manifest (tool\spark-dll.sha256): one "<commit 40 hex> <sha256 64 hex>" per line, '#' comments.
function Test-SparkDll([string]$Dll, [string]$Commit, [string]$Manifest) {
  if (-not (Test-Path -LiteralPath $Dll -PathType Leaf)) { return "missing Spark DLL: $Dll" }
  if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) { return "missing manifest $Manifest" }
  $got = (Get-FileHash -LiteralPath $Dll -Algorithm SHA256).Hash.ToLower()
  $listed = @()
  foreach ($raw in (Get-Content -LiteralPath $Manifest)) {
    $t = $raw.Trim()
    if ($t -eq '' -or $t.StartsWith('#')) { continue }
    $f = @($t -split '\s+')
    if ($f.Count -ne 2 -or $f[0] -notmatch '^[0-9a-f]{40}$' -or $f[1] -notmatch '^[0-9a-f]{64}$') { return "malformed line in ${Manifest}: '$t'" }
    if ($f[0] -eq $Commit) {
      if ($f[1] -eq $got) { return '' }
      $listed += $f[1].Substring(0, 12)
    }
  }
  $how = "If this build is legitimate: check its BUILD-INFO.txt, add the line '$Commit $got' to tool\spark-dll.sha256 in a reviewed PR, merge it to main and release again."
  if ($listed.Count -eq 0) { return "the manifest has no line for SDK commit $Commit. $Dll has sha256 $got. $how" }
  return "$Dll has sha256 $got, which is NOT one of the reviewed builds for SDK commit $Commit (reviewed: $($listed -join ', ')...). $how"
}

# Where tool\build-windows.ps1 (release) leaves the attestation of the bundle it built and where tool\package-windows.ps1 reads it:
# outside dist\ and outside the repo, so editing the bundle or dist\ cannot also edit the proof of what the build produced.
function Get-AttestDir {
  if ($env:IBIRAPAY_ATTEST_DIR) { return $env:IBIRAPAY_ATTEST_DIR }
  return (Join-Path $env:LOCALAPPDATA 'ibirapay-attest\wallet-windows')
}

# "<sha256>  <relative path with />" for EVERY file under $Dir, sorted by path. A link or junction is refused: it could point outside.
function Get-BundleHashes([string]$Dir) {
  $root = (Get-Item -LiteralPath $Dir).FullName.TrimEnd('\')
  $items = @(Get-ChildItem -LiteralPath $root -Recurse -Force)
  foreach ($i in $items) {
    if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { Die "link or junction inside the bundle: $($i.FullName)" }
  }
  $out = @()
  foreach ($f in ($items | Where-Object { -not $_.PSIsContainer })) {
    $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
    $out += ('{0}  {1}' -f (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash.ToLower(), $rel)
  }
  return @($out | Sort-Object { ($_ -split '  ', 2)[1] }, { $_ } -CaseSensitive)
}
