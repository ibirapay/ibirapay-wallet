#!/usr/bin/env bash
# The only way to build the desktop (Linux) app. Same stamping and rules as tool/build-apk.sh: version, build number and commit
# show in Settings, and anything not built from origin/main shows a red TESTE strip. Also copies the Spark library, which the
# Linux plugin does not build by itself.
#   tool/build-linux.sh          release: clean tree, on main, HEAD == origin/main
#   tool/build-linux.sh --test   test build of the current branch (still needs a clean tree)
# Output: dist/ibirapay-wallet-linux-<version>-<channel>.<sha>+<build>/ (run its ibirapay_wallet).
# Spark library (the Linux plugin does not build it; it handles money): the output of tool/build-spark-linux.sh for the SDK
# commit pinned in pubspec.yaml, and BUILD_SPARK=1 runs that script (docker, slow) when it is not there yet.
# The bundle also carries libliquid_send.so — the wallet's own crate, compiled from THIS tree by cargo (same HEAD).
# Release: its sha256 must be listed in tool/spark-so.sha256 for that commit (tool/check-spark-so.sh), checked before the
# build and again on the copy inside the bundle; SPARK_SO is refused and a BUILD_SPARK path mismatch is fatal.
# Release also writes the attestation (sha256 of every bundle file) to ${IBIRAPAY_ATTEST_DIR:-~/.local/state/ibirapay-attest}/
# wallet-linux/<commit>+<build>.sha256, dir 0700 and file 0600; tool/sign-linux-release.sh signs only a tarball that matches it.
# --test: SPARK_SO=/path/libbreez_sdk_spark_flutter.so still works, with a loud warning; a library not listed in the manifest
# puts "unverified-spark" in the channel, so the bundle name, the version stamp and the red TESTE strip say it.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH" # o rust/liquid-send do bundle é compilado deste árbol (ver adiante)
FLUTTER=${FLUTTER:-$HOME/opt/mobile/flutter/bin/flutter}
die() { echo "build-linux: $*" >&2; exit 1; }
spark_sha=$(sed -n '/^  breez_sdk_spark_flutter:/,/^  [^ ]/s/^ *ref: *//p' pubspec.yaml | head -n 1)
[[ $spark_sha =~ ^[0-9a-f]{40}$ ]] || die "pubspec.yaml sem o ref (commit) do breez_sdk_spark_flutter"
default_so=${SPARK_OUT_ROOT:-$HOME/.cache/ibirapay-spark-linux}/${spark_sha:0:12}/libbreez_sdk_spark_flutter.so

mode=${1:-release}
if [[ -n $(git status --porcelain) ]]; then die "há mudanças não commitadas: um build precisa corresponder a um commit"; fi
git fetch -q origin
branch=$(git rev-parse --abbrev-ref HEAD)
sha=$(git rev-parse --short=7 HEAD)
version=$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' pubspec.yaml)
[[ -n $version ]] || die "pubspec.yaml sem 'version: X.Y.Z'"

case $mode in
  release)
    if [[ $branch != main ]]; then die "release só sai do main (você está em $branch); para testar use --test"; fi
    if [[ $(git rev-parse HEAD) != $(git rev-parse origin/main) ]]; then die "main local difere de origin/main: git pull"; fi
    channel=main
    ;;
  --test)
    channel=${branch//\//-}
    ;;
  *) die "uso: tool/build-linux.sh [--test]" ;;
esac

# Spark library: see the header. SPARK_SO is the only way to point at another file, and only in --test.
if [[ -n ${SPARK_SO:-} ]]; then
  [[ $mode == --test ]] || die "SPARK_SO não vale em release: a biblioteca da Spark é a do tool/build-spark-linux.sh, listada em tool/spark-so.sha256"
  echo "build-linux: AVISO: SPARK_SO=$SPARK_SO (biblioteca escolhida à mão, build SÓ DE TESTE)" >&2
else
  if [[ ! -f $default_so && ${BUILD_SPARK:-} == 1 ]]; then
    built=$(tool/build-spark-linux.sh)
    [[ $built == "$default_so" ]] || die "build-spark-linux.sh devolveu $built, esperado $default_so"
  fi
  SPARK_SO=$default_so
fi
[[ -f $SPARK_SO ]] || die "falta a biblioteca da Spark: $SPARK_SO (rode tool/build-spark-linux.sh, ou BUILD_SPARK=1)"
if msg=$(tool/check-spark-so.sh "$SPARK_SO" "$spark_sha" 2>&1); then :
elif [[ $mode == release ]]; then die "$msg"
else
  echo "build-linux: AVISO: biblioteca da Spark NÃO VERIFICADA, build só de teste: ${msg#check-spark-so: }" >&2
  channel+=-unverified-spark
fi

build=$(git rev-list --count origin/main)
name="$version-$channel.$sha"

"$FLUTTER" build linux --release --build-name="$name" --build-number="$build" \
  --dart-define=APP_VERSION="$version" --dart-define=APP_BUILD="$build" \
  --dart-define=APP_COMMIT="$sha" --dart-define=APP_CHANNEL="$channel"

out="dist/ibirapay-wallet-linux-$name+$build"
rm -rf "$out"
mkdir -p dist
cp -a build/linux/x64/release/bundle "$out"
cp "$SPARK_SO" "$out/lib/"
# The wallet's own money path (docs/LIQUID-SEND.md §6): the liquid-send cdylib, built from THIS tree —
# the crate lives in this repo, so the stamped HEAD IS its version; no separate manifest entry, the
# attestation below hashes every bundle file including this one.
cargo build -q --release --locked --target-dir rust/liquid-send/target --manifest-path rust/liquid-send/Cargo.toml || die "falha ao construir rust/liquid-send"
cp rust/liquid-send/target/release/libliquid_send.so "$out/lib/"
chmod -R go-w "$out"   # same normalisation package-linux.sh applies, so the attestation modes equal the package modes
if ldd "$out/lib/$(basename "$SPARK_SO")" | grep -q "not found"; then die "a biblioteca da Spark tem dependências faltando"; fi
if ldd "$out/lib/libliquid_send.so" | grep -q "not found"; then die "a libliquid_send.so tem dependências faltando"; fi
# The file that ships is the copy in the bundle: check that one too (the source could have changed during the long build).
if [[ $mode == release ]]; then
  tool/check-spark-so.sh "$out/lib/$(basename "$SPARK_SO")" "$spark_sha" || { rm -rf "$out"; die "a biblioteca da Spark mudou durante o build: bundle apagado"; }
  # Attestation: sha256 of EVERY file of the finished bundle, in a private dir outside dist/ and the repo. tool/sign-linux-release.sh
  # refuses a tarball whose app/ differs from it. It binds the signature to what THIS machine built from this HEAD; it does not
  # vouch for the machine or the toolchain, and the build is not reproducible.
  att_dir=${IBIRAPAY_ATTEST_DIR:-$HOME/.local/state/ibirapay-attest}
  ( umask 077; mkdir -p "$att_dir/wallet-linux" ) && chmod 700 "$att_dir" "$att_dir/wallet-linux" || { rm -rf "$out"; die "não consegui criar $att_dir/wallet-linux"; }
  att_tmp=$(umask 077; mktemp "$att_dir/wallet-linux/.tmp.XXXXXX") || { rm -rf "$out"; die "não consegui escrever em $att_dir/wallet-linux"; }
  if ! tool/attest-linux.sh "$out" "$version" "$build" "$sha" "$spark_sha" >"$att_tmp"; then rm -f "$att_tmp"; rm -rf "$out"; die "falha ao gerar o atestado"; fi
  chmod 600 "$att_tmp"; mv -f "$att_tmp" "$att_dir/wallet-linux/$sha+$build.sha256"
  echo "build-linux: atestado em $att_dir/wallet-linux/$sha+$build.sha256" >&2
fi
echo "$out"
