#!/usr/bin/env bash
# Turns the raw bundle from tool/build-linux.sh into a downloadable package:
#   tool/package-linux.sh <bundle-dir> [--version V] [--out DIR]
# Output (default DIR = dist/): ibirapay-wallet-<V>-linux-x64.tar.gz and SHA256SUMS next to it.
# V = <X.Y.Z>-<channel>.<sha7> from the bundle dir name (ibirapay-wallet-linux-<V>+<build>); --version X.Y.Z[+N] (must equal
# pubspec.yaml) shortens it to X.Y.Z, but VERSION inside still records channel, commit, SDK commit and the Spark .so sha256.
# The tarball holds one top dir: install.sh, verify-release.sh (the user-side signature check), README.txt (glibc floor
# and system libs measured from the bundle's ELF files), VERSION (key=value provenance), app.sha256 (checked by install.sh) and app/ (the bundle
# plus the icon). SHA256SUMS is NOT enough on its own: sign it afterwards with tool/sign-linux-release.sh (printed at the end).
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "package-linux: $*" >&2; exit 1; }

bundle=""; version=""; out="$repo/dist"
while (($#)); do
  case $1 in
    --version) [[ $# -ge 2 ]] || die "--version pede um valor"; version=$2; shift 2 ;;
    --out) [[ $# -ge 2 ]] || die "--out pede um diretório"; out=$2; shift 2 ;;
    -*) die "uso: tool/package-linux.sh <bundle-dir> [--version V] [--out DIR]" ;;
    *) [[ -z $bundle ]] || die "só um bundle por vez"; bundle=$1; shift ;;
  esac
done
[[ -d $bundle ]] || die "uso: tool/package-linux.sh <bundle-dir> [--version V] [--out DIR]"
bundle=$(cd "$bundle" && pwd)
bn=$(basename "$bundle")
# Provenance comes from the bundle name that tool/build-linux.sh gives it: ibirapay-wallet-linux-X.Y.Z-<channel>.<sha7>+<build>.
# It goes into VERSION (checked again by tool/sign-linux-release.sh). --version only changes the label used in file names.
re='^ibirapay-wallet-linux-([0-9]+\.[0-9]+\.[0-9]+)-([0-9A-Za-z_-]+)\.([0-9a-f]{7})\+([0-9]+)$'
[[ $bn =~ $re ]] || die "o nome '$bn' não é de um bundle do tool/build-linux.sh (ibirapay-wallet-linux-X.Y.Z-canal.sha+build)"
bver=${BASH_REMATCH[1]}; channel=${BASH_REMATCH[2]}; commit=${BASH_REMATCH[3]}; build=${BASH_REMATCH[4]}
pub=$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\)\(+\([0-9]*\)\)\{0,1\}.*/\1 \3/p' "$repo/pubspec.yaml" | head -n 1)
pubver=${pub% *}; pubbuild=${pub#* }
[[ -n $pubver ]] || die "pubspec.yaml sem 'version: X.Y.Z'"
[[ $bver == "$pubver" ]] || die "o bundle é da versão $bver e o pubspec.yaml diz $pubver"
sdk=$(sed -n '/^  breez_sdk_spark_flutter:/,/^  [^ ]/s/^ *ref: *//p' "$repo/pubspec.yaml" | head -n 1)
[[ $sdk =~ ^[0-9a-f]{40}$ ]] || die "pubspec.yaml sem o ref (commit) do breez_sdk_spark_flutter"
if [[ -z $version ]]; then version=$bver-$channel.$commit
else
  [[ $version =~ ^([0-9]+\.[0-9]+\.[0-9]+)(\+([0-9]+))?$ ]] || die "--version só aceita X.Y.Z ou X.Y.Z+N, recebi '$version'"
  [[ ${BASH_REMATCH[1]} == "$pubver" && ( -z ${BASH_REMATCH[3]} || ${BASH_REMATCH[3]} == "$pubbuild" ) ]] || die "--version $version difere do pubspec.yaml ($pubver+$pubbuild)"
  version=${BASH_REMATCH[1]}
fi
[[ -x $bundle/ibirapay_wallet && -d $bundle/lib && -d $bundle/data/flutter_assets ]] || die "$bundle não parece um bundle do Flutter (ibirapay_wallet, lib/, data/flutter_assets)"
[[ -f $bundle/lib/libbreez_sdk_spark_flutter.so ]] || die "falta lib/libbreez_sdk_spark_flutter.so no bundle (a carteira não funciona sem ela)"
icon=$repo/assets/logo.png
[[ -f $icon ]] || die "falta $icon"

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
name=ibirapay-wallet-$version
top=$stage/$name
mkdir -p "$top"
cp -a "$bundle" "$top/app"
cp "$icon" "$top/app/ibirapay-wallet.png"
cp "$repo/tool/install-linux.sh" "$top/install.sh"
cp "$repo/tool/verify-linux-release.sh" "$top/verify-release.sh"
chmod -R go-w "$top"
chmod 755 "$top/install.sh" "$top/verify-release.sh"

# Measured, not guessed: highest GLIBC/GLIBCXX symbol version any ELF file asks for, and the system libs it links.
elfs=()
while IFS= read -r -d '' f; do
  if readelf -h "$f" >/dev/null 2>&1; then elfs+=("$f"); fi
done < <(find "$top/app" -type f -print0)
vmax() { # $1 = GLIBC | GLIBCXX
  local f
  for f in "${elfs[@]}"; do objdump -T "$f" 2>/dev/null || true; done | grep -o "$1"'_[0-9][0-9.]*' | sort -Vu | tail -n 1 || true
}
glibc=$(vmax GLIBC); glibcxx=$(vmax GLIBCXX)
glibc=${glibc#GLIBC_}; glibcxx=${glibcxx#GLIBCXX_}
sys=$(for f in "${elfs[@]}"; do readelf -d "$f" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p'; done | sort -u | while read -r so; do
  [[ -e $top/app/lib/$so ]] || echo "$so"
done | tr '\n' ' ' || true)
echo "package-linux: ${#elfs[@]} arquivos ELF, glibc mínima ${glibc:-nenhuma}, libs do sistema: $sys" >&2

(cd "$top/app" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) >"$top/app.sha256"
spark_sha=$(sha256sum "$top/app/lib/libbreez_sdk_spark_flutter.so" | cut -d' ' -f1)
printf 'version=%s\nbuild=%s\nchannel=%s\ncommit=%s\nsdk=%s\nspark_so_sha256=%s\n' "$version" "$build" "$channel" "$commit" "$sdk" "$spark_sha" >"$top/VERSION"

cat >"$top/README.txt" <<README
IBIRAPAY Carteira $version para Linux (x86_64)
==========================================

Carteira IBIRAPAY para computador: Bitcoin pela Lightning, USDT e USDC. Você guarda as chaves. Este pacote não precisa de root e não instala nada fora da sua pasta pessoal.

INSTALAR
  Ubuntu e Debian: use o arquivo .deb (dois cliques abre a Central de Programas; ou: sudo apt install ./ibirapay-wallet_${version}_amd64.deb).
  Outras distribuições (ou sem root): este tarball. Se você já instalou pelo tarball, remova-o antes de instalar o .deb
  (~/.local/opt/ibirapay-wallet/install.sh --uninstall): a cópia do tarball ficaria na frente no PATH e no menu.
  tar xzf $name-linux-x64.tar.gz
  cd $name
  ./install.sh

  Instala em ~/.local/opt/ibirapay-wallet, cria o comando ~/.local/bin/ibirapay-wallet e a entrada "IBIRAPAY Carteira" no menu de
  aplicativos. Pode rodar de novo para atualizar. Para instalar em outro lugar: ./install.sh --prefix /caminho/absoluto

REMOVER
  ~/.local/opt/ibirapay-wallet/install.sh --uninstall
  Remove o programa, o link e a entrada do menu. Os seus dados NÃO são apagados (veja DADOS).

REQUISITOS (medidos nos arquivos deste pacote)
  - PC x86_64 (64 bits), com X11 ou Wayland e OpenGL.
  - glibc ${glibc:-?} ou mais nova. Para ver a sua: ldd --version
  - libstdc++ com GLIBCXX ${glibcxx:-?} (GCC 5 ou mais novo).
  - GTK 3 e libsecret. Debian/Ubuntu: sudo apt install libgtk-3-0 libsecret-1-0 (em Ubuntu 24.04+ o primeiro se chama
    libgtk-3-0t64). Fedora: sudo dnf install gtk3 libsecret.
  - O comando install (pacote coreutils, já vem na distribuição), usado para criar os arquivos de segredo.
  - Bibliotecas do sistema que o programa liga: $sys
  O install.sh avisa se alguma faltar.

COMO ABRIR
  Pelo menu ("IBIRAPAY Carteira") ou, no terminal, ibirapay-wallet (precisa de ~/.local/bin no PATH).

DADOS
  Ficam em ~/.local/share/com.ibirapay.wallet (ou em \$XDG_DATA_HOME/com.ibirapay.wallet): a carteira
  (as 12 palavras cifradas com a sua senha), o verificador da senha e os dados da Spark. Desinstalar não apaga essa pasta.
  Se a pasta for perdida, só as 12 palavras (no papel) recuperam a carteira.

LIMITES DA VERSÃO PARA COMPUTADOR
  - Não lê QR Code com a câmera: sem câmera nem leitor de código de barras nesta versão.
  - SENHA: no primeiro uso você cria uma senha de no mínimo 12 caracteres e difícil de adivinhar (4 ou 5 palavras ao acaso
    servem). Ela cifra as 12 palavras no disco e é pedida para abrir, enviar, ver as 12 palavras e apagar a carteira. A senha NÃO
    pode ser recuperada: se a esquecer, use "Esqueci a senha" (apaga a carteira deste computador) e restaure com as 12 palavras.
  - O Linux não tem como bloquear captura de tela. Ao mostrar as 12 palavras o app avisa: feche gravadores de tela e
    compartilhamento de tela antes de olhar.
  - Os outros segredos ficam em arquivos com permissão 0600 dentro da pasta de dados, não num cofre do sistema. Quem acessar a sua
    conta de usuário lê esses arquivos (as palavras estão cifradas pela senha, mas um programa malicioso que já rode na sua
    conta pode ler a memória ou o teclado): use disco criptografado, bloqueie a tela e mantenha o computador livre de programas suspeitos.

CONFERIR O DOWNLOAD
  Baixe na mesma pasta o .tar.gz, o SHA256SUMS e o SHA256SUMS.sig. Baixe também a chave pública de assinatura, o arquivo
  linux-release-signers do repositório da IBIRAPAY (nunca da mesma página de onde veio o tarball: quem troca o tarball
  troca o resto). Só precisa de ssh-keygen (OpenSSH) e sha256sum, que já vêm na distribuição:
    ssh-keygen -Y verify -f linux-release-signers -I ibirapay-linux-release -n ibirapay-release -s SHA256SUMS.sig < SHA256SUMS
    sha256sum -c SHA256SUMS
  O primeiro deve dizer 'Good "ibirapay-release" signature' e o segundo "$name-linux-x64.tar.gz: OK". A assinatura prova
  que o SHA256SUMS é do dono do release; o SHA-256 prova que o tarball é o que ele assinou. Se qualquer um falhar,
  não instale. O verify-release.sh deste pacote faz os dois passos (./verify-release.sh PASTA linux-release-signers),
  mas só vale a cópia do repositório ou a de um pacote que você já conferiu pelos comandos acima. Dentro do pacote,
  o install.sh ainda confere cada arquivo com app.sha256 antes de instalar.
README

chmod -R go-w "$top"   # VERSION, README.txt and app.sha256 were written after the first chmod (umask 002 would leave them group-writable)
mkdir -p "$out"
out=$(cd "$out" && pwd)
tarball=$name-linux-x64.tar.gz
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$repo" log -1 --format=%ct 2>/dev/null || echo 0)}
tar -C "$stage" --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$epoch" -cf - "$name" | gzip -n -9 >"$out/$tarball"
# The Debian/Ubuntu package: the same app/, a second format (only for a clean X.Y.Z release label; a test build gets the tarball only).
deb=""
if [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  deb=$("$repo/tool/package-deb.sh" --stage "$top" --out "$out" ${glibc:+--glibc "$glibc"}) || die "o .deb não foi gerado"
  deb=$(basename "$deb")
fi
(cd "$out" && sha256sum "$tarball" ${deb:+"$deb"} >SHA256SUMS && sha256sum -c --quiet SHA256SUMS)
echo "$out/$tarball"
[[ -z $deb ]] || echo "$out/$deb"
echo "$out/SHA256SUMS"
echo "package-linux: falta assinar (no seu terminal, pede a senha da chave a cada arquivo):" >&2
echo "  $repo/tool/sign-linux-release.sh $out/SHA256SUMS $out/$tarball ${deb:+$out/$deb}" >&2
