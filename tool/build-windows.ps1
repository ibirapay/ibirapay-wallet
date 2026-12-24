<#
The only way to build the desktop (Windows) app. Same stamping and rules as tool/build-apk.sh and tool/build-linux.sh:
version, build number and commit show in Settings and are sent to the relay, and anything not built from origin/main shows
a red TESTE strip. Also bundles the Spark DLL (the Flutter Windows build does not build it) and the VC++ runtime.
  powershell -ExecutionPolicy Bypass -File tool\build-windows.ps1          release: clean tree, on main, HEAD == origin/main
  powershell -ExecutionPolicy Bypass -File tool\build-windows.ps1 -Test    test build of the current branch (still needs a clean tree)
Output (last line on stdout): dist\ibirapay-wallet-windows-<version>-<channel>.<sha>+<build>\ (run its ibirapay_wallet.exe).
Run it in a git clone that has the remote `origin` (the build number is the commit count on origin/main, full history needed).
Every build STAMPS APP_VERSION, APP_BUILD, APP_COMMIT and APP_CHANNEL. An unstamped build (build "?" -> 0) makes every signed
call to the relay fail ("device signature not valid"), see the Windows e2e report: never build with a bare `flutter build windows`.
Spark DLL: the output of tool\build-spark-windows.ps1 for the SDK commit pinned in pubspec.yaml; its sha256 must be listed in
tool\spark-dll.sha256 for that commit. Release: env SPARK_DLL is refused, a DLL not in the manifest is fatal, and the copy that
ends up in the bundle is checked again. -Test: SPARK_DLL=C:\path\breez_sdk_spark_flutter.dll works with a loud warning; a DLL
not in the manifest puts "unverified-spark" in the channel, so the bundle name and the red strip say it.
-BuildSpark builds the DLL first when it is not there yet (tool\build-spark-windows.ps1, ~16 min on a warm toolchain).
VC++ runtime: vcruntime140.dll, vcruntime140_1.dll and msvcp140.dll are copied from the Visual Studio Build Tools redist folder
(VC\Redist\MSVC\<ver>\x64\Microsoft.VC*.CRT) next to the exe (app-local deployment). -SkipVcRuntime (only with -Test) skips it.
Env: FLUTTER = path of flutter.bat (default: C:\dev\flutter\bin\flutter.bat, else PATH).
#>
param([switch]$Test, [switch]$BuildSpark, [switch]$SkipVcRuntime)
$Tool = 'build-windows'
. (Join-Path $PSScriptRoot 'windows-common.ps1')

Update-PathFromRegistry
$repo = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $repo
$manifest = Join-Path $PSScriptRoot 'spark-dll.sha256'
if ($SkipVcRuntime -and -not $Test) { Die '-SkipVcRuntime only with -Test: a release bundle must carry the VC++ runtime' }
if ($BuildSpark -and $env:SPARK_DLL) { Die '-BuildSpark and SPARK_DLL together make no sense: pick one' }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Die 'git is not on PATH' }

$flutter = $env:FLUTTER
if (-not $flutter) {
  if (Test-Path -LiteralPath 'C:\dev\flutter\bin\flutter.bat') { $flutter = 'C:\dev\flutter\bin\flutter.bat' }
  else {
    $cmd = Get-Command flutter -ErrorAction SilentlyContinue
    if ($cmd) { $flutter = $cmd.Source }
  }
}
if (-not $flutter) { Die 'flutter not found (set FLUTTER to the path of flutter.bat)' }

if ((Get-NativeText git @('status', '--porcelain')) -ne '') { Die 'there are uncommitted changes: a build has to match a commit' }
Invoke-Native git @('fetch', '-q', 'origin')
$branch = Get-NativeText git @('rev-parse', '--abbrev-ref', 'HEAD')
$sha = Get-NativeText git @('rev-parse', '--short=7', 'HEAD')
$head = Get-NativeText git @('rev-parse', 'HEAD')
$version = ''
foreach ($line in (Get-Content -LiteralPath (Join-Path $repo 'pubspec.yaml'))) { if ($line -match '^version:\s*(\d+\.\d+\.\d+)') { $version = $Matches[1]; break } }
if ($version -eq '') { Die "pubspec.yaml has no 'version: X.Y.Z'" }
$pin = Get-SparkPin (Join-Path $repo 'pubspec.yaml')

if ($Test) {
  # never the bare branch name: a local branch literally called "main" must not pass for the release channel
  # (the TESTE strip keys on channel == main). Sanitized: it ends up in a command line.
  $channel = 'test-' + ($branch -replace '[^0-9A-Za-z._-]', '-')
} else {
  if ($branch -ne 'main') { Die "release only comes from main (you are on $branch); to test use -Test" }
  if ($head -ne (Get-NativeText git @('rev-parse', 'origin/main'))) { Die 'local main differs from origin/main: git pull' }
  if ($env:SPARK_DLL) { Die 'SPARK_DLL is not valid in a release: the Spark library is the one from tool\build-spark-windows.ps1, listed in tool\spark-dll.sha256' }
  $channel = 'main'
}

# Spark DLL: see the header.
if ($env:SPARK_DLL) {
  $sparkDll = $env:SPARK_DLL
  Write-Host "build-windows: WARNING: SPARK_DLL=$sparkDll (library chosen by hand, TEST-ONLY build)"
} else {
  $sparkDll = Get-SparkDllPath $pin.Commit
  if (-not (Test-Path -LiteralPath $sparkDll -PathType Leaf) -and $BuildSpark) {
    $built = & (Join-Path $PSScriptRoot 'build-spark-windows.ps1') | Select-Object -Last 1
    if ($built -ne $sparkDll) { Die "build-spark-windows.ps1 returned '$built', expected '$sparkDll'" }
  }
}
if (-not (Test-Path -LiteralPath $sparkDll -PathType Leaf)) { Die "missing Spark library: $sparkDll (run tool\build-spark-windows.ps1, or pass -BuildSpark)" }
$msg = Test-SparkDll $sparkDll $pin.Commit $manifest
if ($msg -ne '') {
  if (-not $Test) { Die $msg }
  Write-Host "build-windows: WARNING: Spark library NOT VERIFIED, test-only build: $msg"
  $channel += '-unverified-spark'
}

# From origin/main in both modes: the next release always has a build number >= any test build before it.
$build = Get-NativeText git @('rev-list', '--count', 'origin/main')
if ($build -notmatch '^\d+$') { Die "build number '$build' is not a number" }
$name = "$version-$channel.$sha"

# The VC++ runtime next to the exe: found before the long build so a missing redist fails early.
$vcFiles = @('vcruntime140.dll', 'vcruntime140_1.dll', 'msvcp140.dll')
$vcDir = $null
if (-not $SkipVcRuntime) {
  $pf86 = ${env:ProgramFiles(x86)}
  $roots = @()
  $vswhere = Join-Path $pf86 'Microsoft Visual Studio\Installer\vswhere.exe'
  if (Test-Path -LiteralPath $vswhere) {
    $p = Get-NativeText $vswhere @('-latest', '-products', '*', '-property', 'installationPath')
    if ($p -ne '') { $roots += ($p -split "`r?`n")[0] }
  }
  $roots += (Join-Path $pf86 'Microsoft Visual Studio\2022\BuildTools')
  foreach ($r in $roots) {
    $redist = Join-Path $r 'VC\Redist\MSVC'
    if (-not (Test-Path -LiteralPath $redist)) { continue }
    $vers = Get-ChildItem -LiteralPath $redist -Directory | Where-Object { $_.Name -match '^\d+(\.\d+)+$' } | Sort-Object { [version]$_.Name } -Descending
    foreach ($v in $vers) {
      $crt = Get-ChildItem -LiteralPath (Join-Path $v.FullName 'x64') -Directory -Filter 'Microsoft.VC*.CRT' -ErrorAction SilentlyContinue | Select-Object -First 1
      if ($crt -and (Test-Path -LiteralPath (Join-Path $crt.FullName 'vcruntime140.dll'))) { $vcDir = $crt.FullName; break }
    }
    if ($vcDir) { break }
  }
  if (-not $vcDir) { Die 'no VC redist folder (VC\Redist\MSVC\<ver>\x64\Microsoft.VC*.CRT) under the Visual Studio Build Tools; install the VC.Redist component, or build with -Test -SkipVcRuntime' }
  foreach ($f in $vcFiles) { if (-not (Test-Path -LiteralPath (Join-Path $vcDir $f))) { Die "$f is not in $vcDir" } }
  Write-Host "build-windows: VC++ runtime from $vcDir"
}

$env:CI = 'true'
$env:RUSTUP_TOOLCHAIN = '1.95.0'
# --build-name is the plain X.Y.Z: it becomes the exe's version resource, whose parser (FLUTTER_VERSION_*) was only proven with
# plain numbers; the long name lives in the dart-defines, the folder and the file names.
Invoke-Native $flutter @('pub', 'get', '--enforce-lockfile')
Invoke-Native $flutter @('build', 'windows', '--release', "--build-name=$version", "--build-number=$build",
  "--dart-define=APP_VERSION=$version", "--dart-define=APP_BUILD=$build",
  "--dart-define=APP_COMMIT=$sha", "--dart-define=APP_CHANNEL=$channel")

$src = Join-Path $repo 'build\windows\x64\runner\Release'
if (-not (Test-Path -LiteralPath (Join-Path $src 'ibirapay_wallet.exe'))) { Die "flutter finished but $src\ibirapay_wallet.exe does not exist" }
$distDir = Join-Path $repo 'dist'
$out = Join-Path $distDir "ibirapay-wallet-windows-$name+$build"
New-Item -ItemType Directory -Force -Path $distDir | Out-Null
if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
Copy-Item -LiteralPath $src -Destination $out -Recurse
Copy-Item -LiteralPath $sparkDll -Destination (Join-Path $out 'breez_sdk_spark_flutter.dll') -Force
if ($vcDir) { foreach ($f in $vcFiles) { Copy-Item -LiteralPath (Join-Path $vcDir $f) -Destination (Join-Path $out $f) -Force } }

# The file that ships is the copy in the bundle: check that one too (the source could have changed during the long build).
if (-not $Test) {
  $msg = Test-SparkDll (Join-Path $out 'breez_sdk_spark_flutter.dll') $pin.Commit $manifest
  if ($msg -ne '') { Remove-Item -LiteralPath $out -Recurse -Force; Die "the Spark library changed during the build, bundle deleted: $msg" }
}
foreach ($f in 'ibirapay_wallet.exe', 'flutter_windows.dll', 'breez_sdk_spark_flutter.dll', 'data\flutter_assets', 'data\app.so', 'data\icudtl.dat') {
  if (-not (Test-Path -LiteralPath (Join-Path $out $f))) { Die "incomplete bundle: $f is missing in $out" }
}
if (-not $Test) {
  # What this build produced, hashed file by file, kept outside dist\ and the repo: tool\package-windows.ps1 refuses a bundle
  # that is not exactly this (a test build renamed as a release, a swapped DLL, an extra file).
  $att = Get-AttestDir
  New-Item -ItemType Directory -Force -Path $att | Out-Null
  $attFile = Join-Path $att "$sha+$build.sha256"
  $lines = @("commit=$head", "build=$build", "channel=main", "version=$version", "spark_sdk=$($pin.Commit)") + (Get-BundleHashes $out)
  $tmp = "$attFile.tmp"
  [IO.File]::WriteAllText($tmp, (($lines -join "`n") + "`n"), (New-Object Text.ASCIIEncoding))
  Move-Item -LiteralPath $tmp -Destination $attFile -Force
  Write-Host "build-windows: atestado em $attFile"
}
Write-Output $out
