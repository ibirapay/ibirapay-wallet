#!/usr/bin/env bash
# The only way to build the Google Play bundle of the wallet. Signed with the Play UPLOAD key (tool/make-upload-key.sh).
#   tool/build-aab.sh              release: clean tree, on main, HEAD == origin/main
#   tool/build-aab.sh --internal   Play internal-testing track only: any branch, clean tree
# Output: dist/ibirapay-wallet-<version>-<channel>.<sha>+<build>.aab. versionCode = commits on origin/main (release) or on HEAD (--internal); Play rejects a versionCode it has seen,
# so rebuilding the same commit for a second upload needs a new commit first.
set -euo pipefail
cd "$(dirname "$0")/.."
FLUTTER=${FLUTTER:-$HOME/opt/mobile/flutter/bin/flutter}
export ANDROID_HOME=${ANDROID_HOME:-$HOME/opt/mobile/android-sdk}
export JAVA_HOME=${JAVA_HOME:-$HOME/opt/mobile/jdk}
export PATH="$JAVA_HOME/bin:$HOME/.cargo/bin:$PATH"
die() { echo "build-aab: $*" >&2; exit 1; }

mode=${1:-release}
git fetch -q origin
[[ -z $(git status --porcelain) ]] || die "uncommitted changes: a bundle must match one commit"
branch=$(git rev-parse --abbrev-ref HEAD)
sha=$(git rev-parse --short=7 HEAD)
version=$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' pubspec.yaml)
[[ -n $version ]] || die "pubspec.yaml has no 'version: X.Y.Z'"

case $mode in
  release)
    [[ $branch == main ]] || die "release only from main (you are on $branch); use --internal"
    [[ $(git rev-parse HEAD) == $(git rev-parse origin/main) ]] || die "main differs from origin/main"
    channel=main ;;
  --internal) channel=internal-${branch//\//-} ;;
  *) die "usage: tool/build-aab.sh [--internal]" ;;
esac

# a throwaway key (IBIRAPAY_WALLET_KEYDIR) only ever proves the pipeline: never for a release bundle
[[ $mode != release || -z ${IBIRAPAY_WALLET_KEYDIR:-} ]] || die "IBIRAPAY_WALLET_KEYDIR is set: a release is always signed with the real upload key (unset it)"
keydir=$(realpath -m "${IBIRAPAY_WALLET_KEYDIR:-$HOME/.config/ibirapay-wallet}")
ks=$keydir/upload-keystore.p12
pw=$keydir/upload-keystore.pass
[[ -f $ks && -f $pw ]] || die "no upload key: run tool/make-upload-key.sh first (the owner does)"
export IBIRAPAY_UPLOAD_KEYSTORE=$ks
IBIRAPAY_UPLOAD_PASS=$(<"$pw"); export IBIRAPAY_UPLOAD_PASS

ref=HEAD; [[ $mode == release ]] && ref=origin/main
build=$(git rev-list --count "$ref")

# same hardening as tool/build-apk.sh: Dart symbols obfuscated, mapped back with debug-info/ (gitignored, kept privately; Play crash reports need it)
"$FLUTTER" build appbundle --release --target-platform android-arm,android-arm64 --build-name="$version" --build-number="$build" \
  --dart-define=APP_VERSION="$version" --dart-define=APP_COMMIT="$sha" --dart-define=APP_CHANNEL="$channel" \
  --obfuscate --split-debug-info="debug-info/$version-$channel.$sha"

mkdir -p dist
out="dist/ibirapay-wallet-$version-$channel.$sha+$build.aab"
cp build/app/outputs/bundle/release/app-release.aab "$out"

# what Play will reject or what would hurt: the signer must be the upload key, and every arm64 library must be 16 KB aligned
cert=$(keytool -printcert -jarfile "$out" | sed -n 's/^[[:space:]]*SHA256: //p' | head -1)
want=$(keytool -list -v -keystore "$ks" -alias upload -storepass:file "$pw" | sed -n 's/^[[:space:]]*SHA256: //p' | head -1)
[[ -n $cert && $cert == "$want" ]] || die "bundle is not signed with the upload key (got '${cert:-none}')"
python3 - "$out" <<'PY' || die "a native library is not 16 KB aligned"
import struct, sys, zipfile
bad = checked = 0
with zipfile.ZipFile(sys.argv[1]) as z:
    for n in z.namelist():
        if n.startswith("base/lib/arm64-v8a/") and n.endswith(".so"):
            d = z.read(n)
            ph, = struct.unpack_from("<Q", d, 32); sz, cnt = struct.unpack_from("<HH", d, 54)
            al = [struct.unpack_from("<Q", d, ph + i * sz + 48)[0] for i in range(cnt) if struct.unpack_from("<I", d, ph + i * sz)[0] == 1]
            ok = bool(al) and min(al) % 16384 == 0
            print(("ok  " if ok else "BAD ") + n, min(al) if al else None)
            bad |= not ok; checked += 1
sys.exit(bad or not checked)
PY
echo "$out  (upload cert SHA256 $cert)"
