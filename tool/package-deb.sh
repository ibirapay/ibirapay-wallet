#!/usr/bin/env bash
# The Debian/Ubuntu package of the IBIRAPAY Carteira (wallet): a second FORMAT of the very same app/ that tool/package-linux.sh puts in the tarball
# (nothing is compiled here), so the build attestation of that release build covers it exactly as it covers the tarball.
#   tool/package-deb.sh --stage <dir> --out <dir> [--glibc X.Y | --depends "<Depends line>"]
#     --depends skips the measurement and uses that (already validated) Depends line: the signer rebuilds the package with it and
#     refuses to sign unless the bytes are identical to the file it was given.
#     <dir> = the staged package tree of package-linux.sh: <dir>/app (the bundle plus the icon) and <dir>/VERSION.
#   tool/package-deb.sh --print-desktop           the .desktop file the package installs (the signer compares against it)
#   tool/package-deb.sh --print-depends-regex     what a Depends entry may look like (the signer enforces it)
# Output: <out>/ibirapay-wallet_<X.Y.Z>_amd64.deb. Installs /opt/ibirapay-wallet (the app), /usr/bin/ibirapay-wallet (link), the menu entry, the
# icon in the theme (hicolor, so the Software Center shows it for the package before it is installed), the AppStream metadata
# (/usr/share/metainfo: name, summary, description, version) and /usr/share/doc/ibirapay-wallet/{VERSION,copyright}. It has NO preinst/postinst/prerm/postrm and no conffiles: a .deb runs those as root,
# ours must never carry one (tool/sign-linux-release.sh refuses any that does). Depends is measured from the libraries the binaries link
# (dpkg -S on this host), so the Software Center installs GTK 3 and libsecret by itself. Reproducible: mtimes are clamped to the commit time.
set -euo pipefail
die() { echo "package-deb: $*" >&2; exit 1; }

# one library package name: system libraries only (no arbitrary package can ride in Depends)
DEP_NAME='lib[a-z0-9][a-z0-9.+-]*|zlib1g'
# one Depends entry: a library, or a library with a minimum version (libc6 only), or an alternative "a | b"
DEP_REGEX="^(libc6 \\(>= [0-9]+(\\.[0-9]+)*\\)|($DEP_NAME)( \\| ($DEP_NAME))*)\$"

desktop() {
  cat <<'DESK'
[Desktop Entry]
Type=Application
Version=1.0
Name=IBIRAPAY Carteira
Comment=Carteira IBIRAPAY: Bitcoin, USDT e USDC
Exec=/usr/bin/ibirapay-wallet
Icon=com.ibirapay.wallet
Terminal=false
Categories=Office;Finance;
StartupWMClass=com.ibirapay.wallet
DESK
}
metainfo() { # $1 = X.Y.Z, $2 = release date (the commit date): what the Software Center shows for the package
  cat <<META
<?xml version="1.0" encoding="UTF-8"?>
<component type="desktop-application">
  <id>com.ibirapay.wallet</id>
  <name>IBIRAPAY Carteira</name>
  <summary>Carteira IBIRAPAY: Bitcoin pela Lightning, USDT e USDC, voce guarda as chaves</summary>
  <metadata_license>CC0-1.0</metadata_license>
  <project_license>GPL-3.0-or-later</project_license>
  <developer_name>IBIRAPAY</developer_name>
  <description>
    <p>A sua carteira de Bitcoin (rede Lightning), USDT e USDC no computador. Voce guarda as chaves: as 12 palavras ficam cifradas com a sua senha.</p>
    <p>Os dados ficam na pasta pessoal do usuario. Anote as 12 palavras no papel: sao a unica forma de recuperar a carteira.</p>
  </description>
  <launchable type="desktop-id">com.ibirapay.wallet.desktop</launchable>
  <icon type="stock">com.ibirapay.wallet</icon>
  <categories>
    <category>Office</category>
    <category>Finance</category>
  </categories>
  <url type="homepage">https://ibirapay.com</url>
  <provides>
    <binary>ibirapay-wallet</binary>
  </provides>
  <releases>
    <release version="$1" date="$2"/>
  </releases>
  <content_rating type="oars-1.1"/>
</component>
META
}
copyright() {
  printf 'IBIRAPAY Carteira\nCopyright (c) IBIRAPAY TECNOLOGIA LTDA\nLicense: GPL-3.0-or-later (full text: /usr/share/common-licenses/GPL-3)\nhttps://ibirapay.com\n'
}

case ${1:-} in
  --print-desktop) desktop; exit 0 ;;
  --print-depends-regex) printf '%s\n' "$DEP_REGEX"; exit 0 ;;
esac

stage=""; out=""; glibc=""; given=""
while (($#)); do
  case $1 in
    --stage) [[ $# -ge 2 ]] || die "--stage pede um diretório"; stage=$2; shift 2 ;;
    --out) [[ $# -ge 2 ]] || die "--out pede um diretório"; out=$2; shift 2 ;;
    --glibc) [[ $# -ge 2 ]] || die "--glibc pede um valor"; glibc=$2; shift 2 ;;
    --depends) [[ $# -ge 2 ]] || die "--depends pede um valor"; given=$2; shift 2 ;;
    *) die "uso: tool/package-deb.sh --stage <dir> --out <dir> [--glibc X.Y | --depends LINHA]" ;;
  esac
done
[[ -d $stage/app && -f $stage/VERSION && -n $out ]] || die "uso: tool/package-deb.sh --stage <dir> --out <dir> [--glibc X.Y | --depends LINHA]"
command -v dpkg-deb >/dev/null || die "dpkg-deb não encontrado (pacote dpkg)"
repo=$(cd "$(dirname "$0")/.." && pwd)
stage=$(cd "$stage" && pwd); mkdir -p "$out"; out=$(cd "$out" && pwd)
field() { sed -n "s/^$1=//p" "$stage/VERSION" | head -n 1; }
version=$(field version)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "o .deb só sai com versão X.Y.Z limpa (VERSION diz '$version': build de teste?)"
[[ -x $stage/app/ibirapay_wallet && -f $stage/app/lib/libbreez_sdk_spark_flutter.so && -f $stage/app/ibirapay-wallet.png ]] || die "$stage/app não parece o bundle da carteira (ibirapay_wallet, lib/libbreez_sdk_spark_flutter.so, ibirapay-wallet.png)"
[[ $glibc =~ ^[0-9]+(\.[0-9]+)*$ || -z $glibc ]] || die "--glibc '$glibc' inválido"

# --- Depends, measured: the system libraries the ELF files link, mapped to the package that owns each one on this host
if [[ -n $given ]]; then
  [[ -z $glibc ]] || die "--depends e --glibc juntos não fazem sentido"
  depends=$given
  IFS=, read -r -a parts <<<"$depends"
  for d in "${parts[@]}"; do d=${d# }; [[ $d =~ $DEP_REGEX ]] || die "Depends fora do permitido: '$d'"; done
else
elfs=()
while IFS= read -r -d '' f; do readelf -h "$f" >/dev/null 2>&1 && elfs+=("$f"); done < <(find "$stage/app" -type f -print0)
needed=$(for f in "${elfs[@]}"; do readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; done | sort -u || true)
deps=()
if [[ -n $glibc ]]; then deps+=("libc6 (>= $glibc)"); else deps+=("libc6"); fi
add() { local p=$1 e; for e in "${deps[@]}"; do [[ $e == "$p" ]] && return; done; deps+=("$p"); }
while IFS= read -r so; do
  [[ -n $so ]] || continue
  [[ -e $stage/app/lib/$so ]] && continue                                   # shipped in the bundle
  case $so in ld-linux*|libc.so.*|libm.so.*|libdl.so.*|libpthread.so.*|librt.so.*) continue ;; esac   # libc6
  path=$(ldconfig -p | sed -n "s|^[[:space:]]*$so (libc6,x86-64) => ||p" | head -n 1)
  [[ -n $path ]] || die "não achei $so neste sistema para saber de qual pacote ele é"
  # as ldconfig prints it first; on a merged-/usr system the package may be registered under /lib while readlink -f says /usr/lib
  pkg=$(dpkg -S "$path" 2>/dev/null | head -n 1 | sed 's/:.*//; s/:amd64$//')
  [[ -n $pkg ]] || pkg=$(dpkg -S "$(readlink -f "$path")" 2>/dev/null | head -n 1 | sed 's/:.*//; s/:amd64$//')
  [[ -n $pkg ]] || die "nenhum pacote dono de $path"
  if [[ $pkg == *t64 ]]; then add "$pkg | ${pkg%t64}"; else add "$pkg"; fi
done <<<"$needed"
# The Flutter engine dlopens EGL and GLES at run time (ldd does not see them): a minimal install without them aborts at start
# ("Couldn't open libGLESv2.so.2"), so the package asks for them like any desktop already has.
add libegl1; add libgles2
depends=$(printf '%s\n' "${deps[@]}" | LC_ALL=C sort | paste -sd, - | sed 's/,/, /g')
for d in "${deps[@]}"; do [[ $d =~ $DEP_REGEX ]] || die "Depends fora do permitido: '$d'"; done
fi

# --- the tree of the package
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$repo" log -1 --format=%ct 2>/dev/null || echo 0)}
export SOURCE_DATE_EPOCH=$epoch
w=$(mktemp -d); trap 'rm -rf "$w"' EXIT
d=$w/pkg
mkdir -p "$d/DEBIAN" "$d/opt" "$d/usr/bin" "$d/usr/share/applications" "$d/usr/share/doc/ibirapay-wallet" "$d/usr/share/metainfo" "$d/usr/share/icons/hicolor/512x512/apps"
cp -a "$stage/app" "$d/opt/ibirapay-wallet"
ln -s /opt/ibirapay-wallet/ibirapay_wallet "$d/usr/bin/ibirapay-wallet"
desktop >"$d/usr/share/applications/com.ibirapay.wallet.desktop"
cp "$stage/app/ibirapay-wallet.png" "$d/usr/share/icons/hicolor/512x512/apps/com.ibirapay.wallet.png"
metainfo "$version" "$(date -u -d "@$epoch" +%Y-%m-%d)" >"$d/usr/share/metainfo/com.ibirapay.wallet.metainfo.xml"
cp "$stage/VERSION" "$d/usr/share/doc/ibirapay-wallet/VERSION"
copyright >"$d/usr/share/doc/ibirapay-wallet/copyright"
chmod -R go-w,u-s,g-s,o-t "$d"
find "$d" -type d -exec chmod 755 {} +
chmod 644 "$d/usr/share/applications/com.ibirapay.wallet.desktop" "$d/usr/share/doc/ibirapay-wallet/VERSION" "$d/usr/share/doc/ibirapay-wallet/copyright" \
  "$d/usr/share/metainfo/com.ibirapay.wallet.metainfo.xml" "$d/usr/share/icons/hicolor/512x512/apps/com.ibirapay.wallet.png"
size=$(du -sk --apparent-size "$d/opt" "$d/usr" | awk '{s+=$1} END {print s}')
cat >"$d/DEBIAN/control" <<CTL
Package: ibirapay-wallet
Version: $version
Architecture: amd64
Maintainer: IBIRAPAY <contact@ibirapay.com>
Installed-Size: $size
Depends: $depends
Section: utils
Priority: optional
Homepage: https://ibirapay.com
Description: IBIRAPAY Carteira, carteira de Bitcoin e dolar digital
 Carteira IBIRAPAY para computador (Linux, x86_64). Bitcoin pela Lightning,
 USDT e USDC; voce guarda as chaves e os dados ficam na pasta pessoal.
CTL
chmod 755 "$d/DEBIAN"; chmod 644 "$d/DEBIAN/control"
find "$d" -exec touch -h -d "@$epoch" {} +

deb=ibirapay-wallet_${version}_amd64.deb
dpkg-deb --root-owner-group -Zxz --build "$d" "$out/$deb" >/dev/null
echo "$out/$deb"
echo "package-deb: Depends: $depends" >&2
