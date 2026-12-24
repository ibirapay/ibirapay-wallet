#!/usr/bin/env bash
# Checks a downloaded Linux release, with only ssh-keygen (OpenSSH) and sha256sum:
#   verify-linux-release.sh <dir> [signers-or-public-key-file]
# <dir> holds the release files (the .deb and/or the tarball), SHA256SUMS and SHA256SUMS.sig (and <file>.sig, checked too when present). The *.tar.gz and *.deb files in
# <dir> must be EXACTLY the ones the signed SHA256SUMS lists (an unlisted archive, or a script/executable next to them, is
# refused). Everything that is checked is first copied to a private temp dir and the signature and the checksums are verified
# on those copies, so the bytes reported OK are the bytes verified; at the end <dir> is compared with the copies again and the
# check fails if it changed meanwhile. It cannot stop a change AFTER it returns: extract promptly. The second argument
# is the trust anchor: tool/linux-release-signers from the IBIRAPAY repository, or a plain .pub file of the release key.
# Without it, a linux-release-signers file next to this script is used. Take the anchor and this script from the repository,
# NEVER from the download you are checking: whoever swaps the tarball can swap them too.
# This is not a malware scan: it proves the files are the ones the key holder signed, nothing more.
# The same by hand:  ssh-keygen -Y verify -f SIGNERS -I ibirapay-linux-release -n ibirapay-release -s SHA256SUMS.sig < SHA256SUMS
#                    sha256sum -c SHA256SUMS
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "verify-release: $*" >&2; exit 1; }
NS=ibirapay-release
PRINCIPAL=ibirapay-linux-release

dir=${1:-}; signers=${2:-$here/linux-release-signers}
[[ -d $dir ]] || die "uso: verify-linux-release.sh <pasta com o tarball, SHA256SUMS e SHA256SUMS.sig> [linux-release-signers ou chave .pub]"
[[ -f $signers ]] || die "falta a chave pública: passe o linux-release-signers do repositório (ou a .pub) como segundo argumento"
command -v ssh-keygen >/dev/null || die "falta o ssh-keygen (OpenSSH)"
command -v sha256sum >/dev/null || die "falta o sha256sum (coreutils)"
dir=$(cd "$dir" && pwd)
[[ -f $dir/SHA256SUMS && -f $dir/SHA256SUMS.sig ]] || die "faltam SHA256SUMS e/ou SHA256SUMS.sig em $dir"

tmp=$(mktemp -d); chmod 700 "$tmp"; trap 'rm -rf "$tmp"' EXIT
body=$(grep -v '^[[:space:]]*#' "$signers" | grep -v '^[[:space:]]*$' || true)
[[ -n $body ]] || die "$signers não tem nenhuma chave"
if grep -q PLACEHOLDER <<<"$body"; then die "$signers ainda é o PLACEHOLDER, não a chave do dono: use o arquivo publicado"; fi
if [[ $body =~ ^(ssh-|sk-) ]]; then # a bare .pub file: type, base64, comment
  read -r kt kb _ <<<"$body"
  printf '%s namespaces="%s" %s %s\n' "$PRINCIPAL" "$NS" "$kt" "$kb" >"$tmp/signers"
  signers=$tmp/signers
fi

hook() { # race tests only
  if [[ ${IBIRAPAY_VERIFY_TEST:-} == 1 && -n ${IBIRAPAY_VERIFY_TEST_HOOK:-} ]]; then bash "$IBIRAPAY_VERIFY_TEST_HOOK" "$1"; fi
}
check_sig() { # $1 = snapshot file whose $1.sig is checked
  if ! ssh-keygen -Y verify -f "$signers" -I "$PRINCIPAL" -n "$NS" -s "$1.sig" <"$1" >"$tmp/out" 2>&1; then
    cat "$tmp/out" >&2
    die "ASSINATURA INVÁLIDA em $(basename "$1"): não instale este download"
  fi
}

# 1. snapshot of the manifest and its signature, then the signature is checked on the copy
snap=$tmp/snap; mkdir -m 700 "$snap"
cp -- "$dir/SHA256SUMS" "$dir/SHA256SUMS.sig" "$snap/"
hook after-snapshot
check_sig "$snap/SHA256SUMS"

# 2. the tarballs in the directory are exactly the ones the signed manifest lists
listed=$(while read -r _ name; do name=${name#\*}; printf '%s\n' "$name"; done <"$snap/SHA256SUMS" | LC_ALL=C sort)
[[ -n $listed ]] || die "o SHA256SUMS assinado não lista nenhum arquivo"
while IFS= read -r name; do
  [[ ( $name == *.tar.gz || $name == *.deb ) && $name != */* && $name != .* ]] || die "o SHA256SUMS lista '$name', que não é o tarball nem o .deb do release"
  [[ -f $dir/$name && ! -L $dir/$name ]] || die "o SHA256SUMS lista $name, que não está em $dir (ou não é um arquivo comum)"
done <<<"$listed"
present=$(find "$dir" -maxdepth 1 \( -name '*.tar.gz' -o -name '*.deb' \) -printf '%f\n' | LC_ALL=C sort)
if [[ $present != "$listed" ]]; then
  extra=$(comm -13 <(printf '%s\n' "$listed") <(printf '%s\n' "$present") | tr '\n' ' ')
  die "arquivo do release fora do SHA256SUMS assinado em $dir: ${extra:-?}. Só os arquivos assinados valem: apague os outros ou use uma pasta limpa"
fi
# an executable or installer-looking file next to them is not part of the release
odd=$(find "$dir" -maxdepth 1 -type f ! -name SHA256SUMS ! -name SHA256SUMS.sig ! -name '*.tar.gz' ! -name '*.tar.gz.sig' ! -name '*.deb' ! -name '*.deb.sig' \
  \( -perm /111 -o -name '*.sh' -o -name '*.run' -o -name '*.bin' -o -name '*.AppImage' -o -name '*.rpm' -o -name '*.zip' -o -name '*.tgz' -o -name '*.tar*' \) -printf '%f ' | head -c 300)
[[ -z $odd ]] || die "arquivo executável ou instalador ao lado do release: $odd. Tire-o da pasta"

# 3. copy the listed tarballs (and their .sig when present), verify on the copies
while IFS= read -r name; do
  cp -- "$dir/$name" "$snap/$name"
  if [[ -e $dir/$name.sig ]]; then cp -- "$dir/$name.sig" "$snap/$name.sig"; check_sig "$snap/$name"; fi
done <<<"$listed"
hook after-copy
(cd "$snap" && sha256sum -c SHA256SUMS) || die "SHA-256 NÃO CONFERE: arquivo corrompido ou trocado, não instale"

# 4. what was verified is what is still in the directory
for f in SHA256SUMS SHA256SUMS.sig $listed; do
  cmp -s "$snap/$f" "$dir/$f" || die "$f mudou em $dir durante a conferência: não instale, baixe de novo"
done
echo "Arquivos conferidos (assinatura da chave do release e SHA-256):"
(cd "$snap" && sha256sum SHA256SUMS $listed) | sed 's/^/  /'
echo "OK: SHA256SUMS assinado pela chave do release e todos os arquivos conferem."
