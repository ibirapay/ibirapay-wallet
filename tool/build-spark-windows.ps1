<#
Builds breez_sdk_spark_flutter.dll (Windows x64) for the exact Spark SDK commit pinned in pubspec.yaml. The Flutter Windows
build does not build it (the SDK has no windows/ plugin dir) and Breez's precompiled binary lacks our fork patches.
  powershell -ExecutionPolicy Bypass -File tool\build-spark-windows.ps1 [-SdkDir DIR] [-OutRoot DIR]
Output: <OutRoot>\<first 12 of the SDK commit>\breez_sdk_spark_flutter.dll, BUILD-INFO.txt, SHA256SUMS.
  OutRoot default: env SPARK_OUT_ROOT, else %LOCALAPPDATA%\ibirapay-spark-windows.
  SdkDir  default: env SPARK_SDK_DIR, else C:\dev\spark-sdk (the clone the recipe was proven in; a warm target\ makes a rerun fast).
The DLL path is the last line on stdout (everything else is Write-Host), so tool\build-windows.ps1 can use it.
Recipe (proven in the VM, 15.6 min, 19.9 MB, zero Rust changes): `cargo build --release --locked --lib --features
secp-lowmemory,release-max-level-debug` in packages\flutter\rust with RUSTUP_TOOLCHAIN=1.95.0 and LIBSQLITE3_FLAGS below.
Needs git, rustup with Rust 1.95.0 (target x86_64-pc-windows-msvc), VS Build Tools (MSVC), protoc, network, ~6 GB of RAM.
Pins: SDK commit = pubspec.yaml ref (HEAD is checked against it); Rust = $RustVersion below, checked against the SDK's
rust-toolchain.toml; Cargo.lock = --locked. NOT pinned: MSVC and Windows SDK versions and protoc (recorded in BUILD-INFO.txt).
At the end it prints the "<commit> <sha256>" line for tool\spark-dll.sha256 (release builds refuse a DLL not listed there).
#>
param([string]$SdkDir, [string]$OutRoot)
$Tool = 'build-spark-windows'
. (Join-Path $PSScriptRoot 'windows-common.ps1')

$RustVersion = '1.95.0'
$Features = 'secp-lowmemory,release-max-level-debug'
# Same string as the proven recipe (strips SQLite extras the SDK does not use).
$Libsqlite3Flags = '-USQLITE_ENABLE_FTS3 -USQLITE_ENABLE_FTS3_PARENTHESIS -USQLITE_ENABLE_FTS5 -USQLITE_ENABLE_RTREE -USQLITE_ENABLE_DBSTAT_VTAB -USQLITE_ENABLE_STAT4 -USQLITE_SOUNDEX -USQLITE_ENABLE_COLUMN_METADATA -USQLITE_ENABLE_LOAD_EXTENSION -DSQLITE_OMIT_LOAD_EXTENSION'

Update-PathFromRegistry
$repo = Split-Path -Parent $PSScriptRoot
$pin = Get-SparkPin (Join-Path $repo 'pubspec.yaml')
if (-not $SdkDir) { $SdkDir = $env:SPARK_SDK_DIR }
if (-not $SdkDir) { $SdkDir = 'C:\dev\spark-sdk' }
if ($OutRoot) { $env:SPARK_OUT_ROOT = $OutRoot }
$dllOut = Get-SparkDllPath $pin.Commit
foreach ($c in 'git', 'cargo', 'rustup', 'protoc') {
  if (-not (Get-Command $c -ErrorAction SilentlyContinue)) { Die "$c is not on PATH" }
}

# 1. The SDK checkout at the pinned commit, and nothing else.
Write-Host "Spark SDK $($pin.Commit) from $($pin.Url) into $SdkDir"
if (-not (Test-Path -LiteralPath (Join-Path $SdkDir '.git'))) {
  New-Item -ItemType Directory -Force -Path $SdkDir | Out-Null
  Invoke-Native git @('-C', $SdkDir, 'init', '-q')
}
$head = ''
try { $head = Get-NativeText git @('-C', $SdkDir, 'rev-parse', 'HEAD') } catch { $head = '' }
if ($head -ne $pin.Commit) {
  if ((Get-NativeText git @('-C', $SdkDir, 'status', '--porcelain', '--untracked-files=no')) -ne '') {
    Die "$SdkDir has local changes to tracked files and is not at the pin: commit/discard them or use another -SdkDir"
  }
  Invoke-Native git @('-C', $SdkDir, 'fetch', '--depth', '1', $pin.Url, $pin.Commit)
  Invoke-Native git @('-C', $SdkDir, 'checkout', '-q', '--detach', $pin.Commit)
}
$head = Get-NativeText git @('-C', $SdkDir, 'rev-parse', 'HEAD')
if ($head -ne $pin.Commit) { Die "SDK HEAD is $head, the pubspec.yaml pin is $($pin.Commit)" }
if ((Get-NativeText git @('-C', $SdkDir, 'status', '--porcelain', '--untracked-files=no')) -ne '') {
  Die "$SdkDir has local changes to tracked files: the DLL would not be the pinned source"
}
# Nothing but the pinned commit and cargo's own output may sit in the checkout: an untracked or ignored file (a .cargo\config.toml with a
# rustc-wrapper or linker, a build.rs-adjacent script...) would change the DLL while the commit still looks pinned.
$stray = @((Get-NativeText git @('-C', $SdkDir, 'status', '--porcelain', '--ignored', '--untracked-files=all')) -split "`r?`n" |
  Where-Object { $_ -ne '' -and $_ -notmatch '^(\?\?|!!) (packages/flutter/rust/)?target/' })
if ($stray.Count -gt 0) { Die "$SdkDir has files that are not in the pinned commit (first: '$($stray[0])'): use a fresh checkout (delete the folder, the script clones it again)" }

# 2. The toolchain the SDK asks for must be the one this script builds with.
$tc = Join-Path $SdkDir 'rust-toolchain.toml'
if (-not (Test-Path -LiteralPath $tc)) { Die "the SDK has no rust-toolchain.toml" }
$chan = ''
foreach ($line in (Get-Content -LiteralPath $tc)) { if ($line -match '^\s*channel\s*=\s*"([^"]*)"') { $chan = $Matches[1]; break } }
if ($chan -ne $RustVersion) { Die "SDK rust-toolchain.toml says '$chan', this script builds with ${RustVersion}: update the script and re-review the build" }
$env:RUSTUP_TOOLCHAIN = $RustVersion
$rustc = Get-NativeText rustc @('--version')
if ($rustc -notmatch "^rustc $([regex]::Escape($RustVersion)) ") { Die "rustc says '$rustc', expected $RustVersion (rustup toolchain install $RustVersion --profile minimal)" }

# 3. Build. Anything that could change the output is cleared or fixed; jobs only change speed (RAM), not the result.
# Everything that could change what rustc or the linker does comes from the pinned commit, not from this machine: every CARGO_*,
# RUSTC*, RUSTDOC* and RUSTFLAGS variable (RUSTC_WRAPPER, RUSTC_WORKSPACE_WRAPPER, CARGO_TARGET_*_LINKER/RUNNER, CARGO_BUILD_*...) is dropped
# (CARGO_HOME stays: it is where the registry cache lives), and no cargo config file may exist except one tracked in the SDK itself.
foreach ($e in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(CARGO_|RUSTC|RUSTDOC|RUSTFLAGS)' -and $_.Name -ne 'CARGO_HOME' })) { Remove-Item "Env:$($e.Name)" -ErrorAction SilentlyContinue }
$rustDir = Join-Path $SdkDir 'packages\flutter\rust'
$cargoCfg = @()
for ($d = Get-Item -LiteralPath $rustDir; $null -ne $d; $d = $d.Parent) {
  foreach ($n in '.cargo\config.toml', '.cargo\config') {
    $c = Join-Path $d.FullName $n
    if (Test-Path -LiteralPath $c) { $cargoCfg += $c }
  }
}
$ch = $env:CARGO_HOME
if (-not $ch) { $ch = Join-Path $env:USERPROFILE '.cargo' }
foreach ($n in 'config.toml', 'config') {
  $c = Join-Path $ch $n
  if (Test-Path -LiteralPath $c) { $cargoCfg += $c }
}
foreach ($c in $cargoCfg) {
  $rel = $null
  if ($c.StartsWith($SdkDir.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { $rel = $c.Substring($SdkDir.TrimEnd('\').Length + 1).Replace('\', '/') }
  $tracked = $false
  if ($rel) { & git -C $SdkDir ls-files --error-unmatch -- $rel 2>$null | Out-Null; $tracked = ($LASTEXITCODE -eq 0) }
  if (-not $tracked) { Die "cargo reads the configuration file $c, which is not part of the pinned commit: remove it for the build" }
}
$env:LIBSQLITE3_FLAGS = $Libsqlite3Flags
if (-not $env:CARGO_BUILD_JOBS) { $env:CARGO_BUILD_JOBS = '4' }
$t0 = Get-Date
Push-Location -LiteralPath $rustDir
try { Invoke-Native cargo @('build', '--release', '--locked', '--lib', '--features', $Features) } finally { Pop-Location }
$minutes = [math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
$built = Join-Path $rustDir 'target\release\breez_sdk_spark_flutter.dll'
if (-not (Test-Path -LiteralPath $built -PathType Leaf)) { Die "cargo finished but $built does not exist" }

# 4. Leave the DLL where build-windows.ps1 looks for it, with what is needed to review the build.
$dir = Split-Path -Parent $dllOut
New-Item -ItemType Directory -Force -Path $dir | Out-Null
Copy-Item -LiteralPath $built -Destination $dllOut -Force
$sha = (Get-FileHash -LiteralPath $dllOut -Algorithm SHA256).Hash.ToLower()
$info = @(
  "spark-sdk commit: $($pin.Commit)",
  "spark-sdk url:    $($pin.Url)",
  "built:            $((Get-Date).ToUniversalTime().ToString('s'))Z in $minutes min on $env:COMPUTERNAME",
  "rustc:            $rustc",
  "cargo:            $(Get-NativeText cargo @('--version'))",
  "protoc:           $(Get-NativeText protoc @('--version'))",
  "command:          cargo build --release --locked --lib --features $Features",
  "RUSTUP_TOOLCHAIN: $RustVersion",
  "LIBSQLITE3_FLAGS: $Libsqlite3Flags",
  "dll sha256:       $sha",
  "dll size:         $((Get-Item -LiteralPath $dllOut).Length) bytes"
)
Set-Content -LiteralPath (Join-Path $dir 'BUILD-INFO.txt') -Value $info -Encoding Ascii
Set-Content -LiteralPath (Join-Path $dir 'SHA256SUMS') -Value "$sha  breez_sdk_spark_flutter.dll" -Encoding Ascii
Write-Host ($info -join "`n")
Write-Host ''
Write-Host 'Line for tool\spark-dll.sha256 (reviewed PR; without it the release build of build-windows.ps1 refuses this DLL):'
Write-Host "$($pin.Commit) $sha"
$msg = Test-SparkDll $dllOut $pin.Commit (Join-Path $PSScriptRoot 'spark-dll.sha256')
if ($msg -eq '') { Write-Host 'The manifest already lists this DLL.' } else { Write-Host "Manifest today: $msg" }
Write-Output $dllOut
