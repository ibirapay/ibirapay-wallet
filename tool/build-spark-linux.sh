#!/usr/bin/env bash
# Builds libbreez_sdk_spark_flutter.so (Linux x86_64) for the exact Spark SDK commit pinned in pubspec.yaml, in a Docker
# container, because the Flutter Linux plugin does not build it and Breez's precompiled binary lacks our fork patches.
#   tool/build-spark-linux.sh [--out DIR]
# Output: DIR/libbreez_sdk_spark_flutter.so, DIR/BUILD-INFO.txt, DIR/SHA256SUMS. Default DIR:
#   ${SPARK_OUT_ROOT:-~/.cache/ibirapay-spark-linux}/<first 12 of the SDK commit>
# Prints the .so path as the last stdout line (everything else goes to stderr), so build-linux.sh can use it.
# Needs: docker, git, network. About 8 GB of RAM and 20+ minutes (LTO release build); never run on a busy small box.
# Pins: SDK commit = pubspec.yaml ref; docker image = tag AND sha256 digest (the tag alone is mutable); Rust = RUST_VERSION
# below, checked against the SDK's rust-toolchain.toml; Cargo.lock = --locked. NOT pinned: Debian apt packages (protoc
# version is recorded in BUILD-INFO.txt). At the end it prints the "<commit> <sha256>" line for tool/spark-so.sha256: release
# builds (tool/build-linux.sh) only bundle a .so listed there, so the line goes in through a reviewed PR.
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "build-spark-linux: $*" >&2; exit 1; }
log() { echo "build-spark-linux: $*" >&2; }

RUST_VERSION=1.95.0
# bookworm = glibc 2.36, so the .so should ask for an old glibc (the hand-built one needs 2.34). Digest of the multi-arch
# index (docker image inspect rust:1.95.0-bookworm --format '{{index .RepoDigests 0}}'); docker pulls exactly that content.
IMAGE=rust:$RUST_VERSION-bookworm@sha256:6258907abe69656e41cd992e0b705cdcfabcbbe3db374f92ed2d47121282d4a1

out=""
while (($#)); do
  case $1 in
    --out) [[ $# -ge 2 ]] || die "--out pede um diretório"; out=$2; shift 2 ;;
    *) die "uso: tool/build-spark-linux.sh [--out DIR]" ;;
  esac
done

# The breez_sdk_spark_flutter block of pubspec.yaml: git url and ref (a 40-hex commit).
block=$(awk '/^  breez_sdk_spark_flutter:/{f=1;next} f&&/^  [^ ]/{exit} f' "$repo/pubspec.yaml")
url=$(sed -n 's/^ *url: *//p' <<<"$block" | head -n 1)
sha=$(sed -n 's/^ *ref: *//p' <<<"$block" | head -n 1)
[[ $url == https://github.com/ibirapay/spark-sdk.git ]] || die "url inesperada no pubspec.yaml: '$url'"
[[ $sha =~ ^[0-9a-f]{40}$ ]] || die "ref do pubspec.yaml não é um commit de 40 hex: '$sha'"
short=${sha:0:12}
out=${out:-${SPARK_OUT_ROOT:-$HOME/.cache/ibirapay-spark-linux}/$short}

command -v docker >/dev/null || die "falta o docker"
cache=${SPARK_SRC_ROOT:-$HOME/.cache/ibirapay-spark-src}
src=$cache/spark-sdk-$short
if [[ ! -d $src/.git ]]; then
  log "baixando o SDK $short"
  mkdir -p "$src"
  git -C "$src" init -q
  git -C "$src" fetch -q --depth 1 "$url" "$sha"
  git -C "$src" checkout -q --detach FETCH_HEAD
fi
[[ $(git -C "$src" rev-parse HEAD) == "$sha" ]] || die "$src não está no commit $sha (apague a pasta e rode de novo)"
[[ -z $(git -C "$src" status --porcelain) ]] || die "$src tem mudanças locais"
chan=$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$src/rust-toolchain.toml")
[[ $chan == "$RUST_VERSION" ]] || die "o SDK pede rust $chan e este script usa $RUST_VERSION: atualize RUST_VERSION"

mkdir -p "$out"
out=$(cd "$out" && pwd)
rm -f "$out/libbreez_sdk_spark_flutter.so" "$out/BUILD-INFO.txt" "$out/SHA256SUMS"

# Same invocation as cargokit (packages/flutter/cargokit/build_tool builder.dart) with the release extra_flags of
# packages/flutter/rust/cargokit.yaml: features and LIBSQLITE3_FLAGS copied from there, plus --locked.
# RUSTUP_TOOLCHAIN overrides rust-toolchain.toml so rustup does not try to fetch clippy/rustfmt.
# remap-path-prefix keeps build paths out of the binary (helps bit-for-bit reproducibility, not yet verified by two runs).
log "docker $IMAGE, saída em $out"
docker run --rm -i \
  -e RUSTUP_TOOLCHAIN="$RUST_VERSION" -e HOST_UID="$(id -u)" -e HOST_GID="$(id -g)" \
  -e SOURCE_DATE_EPOCH=0 -e CARGO_INCREMENTAL=0 \
  -e RUSTFLAGS="--remap-path-prefix=/src=/spark-sdk --remap-path-prefix=/usr/local/cargo=/cargo --remap-path-prefix=/tmp/target=/target" \
  -e SPARK_SHA="$sha" -e IMAGE_REF="$IMAGE" \
  -v "$src":/src:ro -v "$out":/out \
  "$IMAGE" bash -s >&2 <<'INNER'
set -euo pipefail
apt-get update -qq
DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends protobuf-compiler libprotobuf-dev
cd /src/packages/flutter/rust
cargo build --locked \
  --features secp-lowmemory,release-max-level-debug \
  --config 'env.LIBSQLITE3_FLAGS="-USQLITE_ENABLE_FTS3 -USQLITE_ENABLE_FTS3_PARENTHESIS -USQLITE_ENABLE_FTS5 -USQLITE_ENABLE_RTREE -USQLITE_ENABLE_DBSTAT_VTAB -USQLITE_ENABLE_STAT4 -USQLITE_SOUNDEX -USQLITE_ENABLE_COLUMN_METADATA -USQLITE_ENABLE_LOAD_EXTENSION -DSQLITE_OMIT_LOAD_EXTENSION"' \
  --manifest-path /src/packages/flutter/rust/Cargo.toml -p breez_sdk_spark_flutter --release \
  --target x86_64-unknown-linux-gnu --target-dir /tmp/target
so=/tmp/target/x86_64-unknown-linux-gnu/release/libbreez_sdk_spark_flutter.so
cp "$so" /out/
{
  echo "spark-sdk commit: $SPARK_SHA"
  echo "docker image: $IMAGE_REF"
  echo "rustc: $(rustc --version)"
  echo "cargo: $(cargo --version)"
  echo "protoc: $(protoc --version)"
  echo "image: $(cat /etc/debian_version) glibc $(ldd --version | head -n 1)"
  echo "max GLIBC symbol: $(objdump -T "$so" | grep -o 'GLIBC_[0-9.]*' | sort -Vu | tail -n 1)"
} >/out/BUILD-INFO.txt
(cd /out && sha256sum libbreez_sdk_spark_flutter.so >SHA256SUMS)
chown "$HOST_UID:$HOST_GID" /out/libbreez_sdk_spark_flutter.so /out/BUILD-INFO.txt /out/SHA256SUMS
INNER
[[ -f $out/libbreez_sdk_spark_flutter.so ]] || die "o build não gerou o .so"
if ldd "$out/libbreez_sdk_spark_flutter.so" | grep -q "not found"; then die "a biblioteca tem dependências faltando"; fi
cat "$out/BUILD-INFO.txt" >&2
log "sha256:"
cat "$out/SHA256SUMS" >&2
so_sha=$(sha256sum "$out/libbreez_sdk_spark_flutter.so" | cut -d' ' -f1)
log "linha para tool/spark-so.sha256 (num PR revisado; sem ela o release do build-linux.sh recusa este .so):"
echo "$sha $so_sha" >&2
log "manifesto atual:"
"$repo/tool/check-spark-so.sh" "$out/libbreez_sdk_spark_flutter.so" "$sha" >&2 && log "o manifesto já lista este .so" || true
echo "$out/libbreez_sdk_spark_flutter.so"
