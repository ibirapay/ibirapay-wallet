#!/usr/bin/env bash
# Signs the Linux release files with an OpenSSH Ed25519 key (detached signature, namespace ibirapay-release):
#   tool/sign-linux-release.sh dist/SHA256SUMS dist/ibirapay-wallet-<V>-linux-x64.tar.gz dist/ibirapay-wallet_<V>_amd64.deb
# Writes <file>.sig next to each file (SHA256SUMS.sig, <tarball>.sig, <deb>.sig), then verifies each one with ssh-keygen -Y verify
# against tool/linux-release-signers before saying OK. Run it in YOUR terminal: ssh-keygen asks the key passphrase on
# the tty (once per file: SHA256SUMS, the tarball and the .deb). The script refuses to run without a tty, never takes a passphrase from argv or
# env, and drops SSH_ASKPASS. A SHA256SUMS that does not match the files next to it is not signed.
#
# What it does, in order. (1) Snapshot: every input (SHA256SUMS, the tarballs it lists, tarball arguments) is copied to a
# private 0700 temp dir first; everything after reads and signs only those copies, so swapping a file in dist/ meanwhile
# changes nothing that is signed. The snapshot is re-hashed right before signing, and the exact same bytes plus the .sig files
# are then published back (temp name + rename), and re-checked after publishing. (2) Release gate on each tarball AND each .deb (a .deb
# installs as root: only control, fixed fields, system-library Depends, root:root files, fixed paths, the app tree equal to the attestation, and
# finally the file must equal byte for byte what tool/package-deb.sh builds from that tree). The gate on a tarball: the repo is
# a clean main equal to origin/main; version in the file name equals VERSION inside; channel main (no test channel, no
# unverified-spark), commit == HEAD, SDK commit of pubspec.yaml; the Spark .so is listed in tool/spark-so.sha256; the top level
# is exactly install.sh, verify-release.sh, README.txt, VERSION, app.sha256, app/ and the first three plus the icon and
# app.sha256 equal what the repo regenerates. (3) Attestation: tool/build-linux.sh (release) wrote a manifest with the sha256
# of EVERY file of the bundle it built to ${IBIRAPAY_ATTEST_DIR:-~/.local/state/ibirapay-attest}/wallet-linux/<commit>+<build>.sha256
# (owner-only, outside dist/ and the repo, with the full octal mode of every entry). The tarball's app/ is recomputed with tool/attest-linux.sh and must match it byte for
# byte (extra, missing, changed files and changed permission bits all refuse; setuid/setgid/sticky and group/other-writable
# entries are refused outright, in the tarball and in the attestation); the directory and file must be owned by you with no group/other access.
# WHAT THE ATTESTATION PROVES: the signature is bound to the output of the release build that ran on THIS machine from the
# exact HEAD, so someone who can only modify dist/ or the tarball cannot get a signature. WHAT IT DOES NOT PROVE: nothing about
# a compromised build machine, toolchain or dependencies (it records what the build produced, it does not judge it), and the
# build is not reproducible. README.txt and the free text of VERSION inside the tarball are not authenticated.
#
# One-time key creation (owner, own terminal, pick a passphrase; keep the private key out of every repo and backup
# that others can read):
#   mkdir -p ~/.config/ibirapay-release && chmod 700 ~/.config/ibirapay-release
#   ssh-keygen -t ed25519 -f ~/.config/ibirapay-release/linux-release -C 'ibirapay-linux-release'
# Then replace the PLACEHOLDER line of tool/linux-release-signers with the output of (reviewed PR):
#   echo "ibirapay-linux-release namespaces=\"ibirapay-release\" $(cut -d' ' -f1,2 ~/.config/ibirapay-release/linux-release.pub)"
# Env: IBIRAPAY_RELEASE_KEY = private key (default ~/.config/ibirapay-release/linux-release);
#      IBIRAPAY_RELEASE_SIGNERS = signers file (default tool/linux-release-signers, tests only);
#      IBIRAPAY_ATTEST_DIR = where the build attestations live (default ~/.local/state/ibirapay-attest);
#      IBIRAPAY_SIGN_TEST_NO_TTY=1 = skip the tty check (tests only, with a throwaway key without passphrase), and only with it
#      IBIRAPAY_SIGN_TEST_HOOK=script is run as "script <stage>" at after-snapshot, after-validate, after-publish (race tests).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "sign-linux-release: $*" >&2; exit 1; }
NS=ibirapay-release
PRINCIPAL=ibirapay-linux-release
KEY=${IBIRAPAY_RELEASE_KEY:-$HOME/.config/ibirapay-release/linux-release}
SIGNERS=${IBIRAPAY_RELEASE_SIGNERS:-$here/linux-release-signers}

(($#)) || die "uso: tool/sign-linux-release.sh <SHA256SUMS, tarball ou .deb>..."
if [[ ! -t 0 && ${IBIRAPAY_SIGN_TEST_NO_TTY:-} != 1 ]]; then die "sem terminal: a senha da chave é digitada no seu terminal, nunca por pipe, argumento ou variável"; fi
unset SSH_ASKPASS SSH_ASKPASS_REQUIRE
command -v ssh-keygen >/dev/null || die "falta o ssh-keygen (OpenSSH)"
[[ -f $KEY ]] || die "não achei a chave $KEY (crie com o comando do cabeçalho deste script ou defina IBIRAPAY_RELEASE_KEY)"
[[ -f $SIGNERS ]] || die "falta o arquivo de assinantes $SIGNERS"
body=$(grep -v '^[[:space:]]*#' "$SIGNERS" | grep -v '^[[:space:]]*$' || true)
[[ -n $body ]] || die "$SIGNERS não tem nenhum assinante"
if grep -q PLACEHOLDER <<<"$body"; then die "$SIGNERS ainda tem a linha PLACEHOLDER: ponha a chave pública do dono (veja o cabeçalho deste script)"; fi

repo=$(cd "$here/.." && pwd)
ATTEST_DIR=${IBIRAPAY_ATTEST_DIR:-$HOME/.local/state/ibirapay-attest}
work=$(mktemp -d); chmod 700 "$work"; trap 'rm -rf "$work"' EXIT
snap=$work/snap; mkdir -m 700 "$snap"

hook() { # race tests only
  if [[ ${IBIRAPAY_SIGN_TEST_NO_TTY:-} == 1 && -n ${IBIRAPAY_SIGN_TEST_HOOK:-} ]]; then IBIRAPAY_SNAPSHOT_DIR=$snap bash "$IBIRAPAY_SIGN_TEST_HOOK" "$1"; fi
}

# --- 1. snapshot: copy first, trust only the copies from here on
nd=0; declare -A dirsnap want dest   # original dir -> snapshot dir; snapshot file -> sha256 / original path
snapshot() { # $1 = original file; sets SNAP_OUT to the snapshot copy
  local o=$1 d b s
  d=$(cd "$(dirname "$o")" && pwd -P); b=$(basename "$o")
  if [[ -z ${dirsnap[$d]:-} ]]; then dirsnap[$d]=$snap/d$((nd++)); mkdir -m 700 "${dirsnap[$d]}"; fi
  s=${dirsnap[$d]}/$b
  if [[ ! -e $s ]]; then
    cp -- "$o" "$s" || die "não consegui copiar $o"
    chmod 400 "$s"
    want[$s]=$(sha256sum <"$s" | cut -d' ' -f1); dest[$s]=$d/$b
  fi
  SNAP_OUT=$s
}
rehash() { # $1 = what failed, if anything differs
  local s
  for s in "${!want[@]}"; do
    [[ $(sha256sum <"$s" | cut -d' ' -f1) == "${want[$s]}" ]] || die "$1: o snapshot de ${dest[$s]} mudou"
  done
}

tarballs=(); debs=(); tosign=()
for f in "$@"; do
  [[ -f $f ]] || die "$f não é um arquivo"
  if [[ $(basename "$f") == SHA256SUMS ]]; then
    snapshot "$f"; sums=$SNAP_OUT
    while read -r _ name; do
      name=${name#\*}
      [[ $name != */* ]] || die "$f lista '$name', que não é um arquivo do release: não vou assinar"
      case $name in
        ibirapay-wallet-*-linux-x64.tar.gz) snapshot "$(dirname "$f")/$name"; tarballs+=("$SNAP_OUT") ;;
        ibirapay-wallet_*_amd64.deb) snapshot "$(dirname "$f")/$name"; debs+=("$SNAP_OUT") ;;
        *) die "$f lista '$name', que não é o tarball nem o .deb do release: não vou assinar" ;;
      esac
    done <"$sums"
    (cd "$(dirname "$sums")" && sha256sum -c --quiet SHA256SUMS) || die "$f não confere com os arquivos ao lado: não vou assinar"
    tosign+=("$sums")
  elif [[ $f == *.tar.gz ]]; then snapshot "$f"; tarballs+=("$SNAP_OUT"); tosign+=("$SNAP_OUT")
  elif [[ $f == *.deb ]]; then snapshot "$f"; debs+=("$SNAP_OUT"); tosign+=("$SNAP_OUT")
  else die "$f: só se assina SHA256SUMS, o tarball ou o .deb do release"
  fi
done
hook after-snapshot

# --- 2. gate: the repo must be a clean main equal to origin/main, every snapshot tarball must pass check_tarball
if [[ -n $(git -C "$repo" status --porcelain) ]]; then die "o repositório tem mudanças não commitadas: assine só a partir do main limpo"; fi
git -C "$repo" fetch -q origin || die "git fetch origin falhou"
[[ $(git -C "$repo" rev-parse --abbrev-ref HEAD) == main ]] || die "assine só a partir do main"
[[ $(git -C "$repo" rev-parse HEAD) == $(git -C "$repo" rev-parse origin/main) ]] || die "main local difere de origin/main: git pull (ou o commit não foi enviado)"
head7=$(git -C "$repo" rev-parse --short=7 HEAD)
pubsdk=$(sed -n '/^  breez_sdk_spark_flutter:/,/^  [^ ]/s/^ *ref: *//p' "$repo/pubspec.yaml" | head -n 1)
pubver=$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$repo/pubspec.yaml" | head -n 1)

private_ok() { # owned by me, no group/other access at all
  [[ -O $1 ]] && (( 8#$(stat -c %a "$1") & 8#077 )) && return 1
  [[ -O $1 ]]
}

spark_gate() { # base appdir sdk: the Spark library in the package is a reviewed build
  local base=$1 app=$2 sdk=$3
  [[ -f $app/lib/libbreez_sdk_spark_flutter.so && ! -L $app/lib/libbreez_sdk_spark_flutter.so && ! -L $app/lib && ! -L $app ]] || die "$base: sem a biblioteca da Spark (ou ela é um link)"
  "$here/check-spark-so.sh" "$app/lib/libbreez_sdk_spark_flutter.so" "$sdk" || die "$base: a biblioteca da Spark empacotada não é um build revisado"
}

attest_gate() { # base workdir appdir commit build sdk: appdir is byte for byte what the release build of this commit produced here
  local base=$1 x=$2 app=$3 cm=$4 bld=$5 sdk=$6 att t m rest
  # the attestation of the release build of this commit
  att=$ATTEST_DIR/wallet-linux/$cm+$bld.sha256
  [[ -d $ATTEST_DIR/wallet-linux ]] || die "$base: sem a pasta de atestados $ATTEST_DIR/wallet-linux (o build-linux.sh de release a cria)"
  private_ok "$ATTEST_DIR" && private_ok "$ATTEST_DIR/wallet-linux" || die "$base: a pasta de atestados precisa ser sua e sem acesso de grupo/outros (chmod 700 $ATTEST_DIR $ATTEST_DIR/wallet-linux)"
  [[ -f $att && ! -L $att ]] || die "$base: falta o atestado $att: só se assina o que o build de release deste commit produziu nesta máquina"
  private_ok "$att" || die "$base: o atestado $att precisa ser seu e sem acesso de grupo/outros (chmod 600)"
  while read -r t m rest; do # the attestation itself must not carry unsafe modes (links aside)
    if [[ $t == F || $t == D ]] && (( 8#$m & 8#7022 )); then die "$base: o atestado $att tem modo inseguro ($m) em ${rest##* }"; fi
  done <"$att"
  "$here/attest-linux.sh" "$app" "$pubver" "$bld" "$cm" "$sdk" ./ibirapay-wallet.png >"$x/attest.expected"
  if ! cmp -s "$x/attest.expected" "$att"; then
    diff "$att" "$x/attest.expected" | head -n 8 >&2 || true
    die "$base: o conteúdo de app/ NÃO bate com o atestado do build ($att): arquivo trocado, a mais ou a menos"
  fi
}

check_tarball() {
  local tb=$1 base nv x top v ch cm sdk bld listing want_top att exp unsafe t m rest
  base=$(basename "$tb")
  [[ $base =~ ^ibirapay-wallet-(.+)-linux-x64\.tar\.gz$ ]] || die "$base: nome fora do padrão ibirapay-wallet-<versão>-linux-x64.tar.gz"
  nv=${BASH_REMATCH[1]}
  listing=$(tar -tzf "$tb") || die "$base: não consegui ler o tarball"
  if grep -Eq '(^/|(^|/)\.\.(/|$))' <<<"$listing" || grep -qv "^ibirapay-wallet-$nv/" <<<"$listing"; then die "$base: caminho suspeito ou fora da pasta ibirapay-wallet-$nv/"; fi
  x=$(mktemp -d "$work/x.XXXXXX")
  tar -C "$x" --no-same-owner -xzpf "$tb" || die "$base: falha ao extrair"   # -p: exact modes, not masked by umask
  # no setuid/setgid/sticky and nothing group/other-writable (symlink modes are meaningless)
  unsafe=$(find "$x" ! -type l -perm /7022 -printf '%m %P\n' | head -n 5)
  [[ -z $unsafe ]] || die "$base: setuid/setgid/sticky ou gravável por grupo/outros no pacote: $(tr '\n' ';' <<<"$unsafe")"
  top=$x/ibirapay-wallet-$nv
  [[ -f $top/VERSION ]] || die "$base: sem VERSION"
  field() { sed -n "s/^$1=//p" "$top/VERSION" | head -n 1; }
  v=$(field version); ch=$(field channel); cm=$(field commit); sdk=$(field sdk); bld=$(field build)
  [[ $v == "$nv" ]] || die "$base: a versão do nome ($nv) difere da do VERSION interno ($v)"
  if [[ $nv == *unverified* || $ch == *unverified* ]]; then die "$base: marcado como unverified (biblioteca da Spark não verificada)"; fi
  [[ $ch == main ]] || die "$base: canal '$ch', só o canal main pode ser assinado (build de teste não é release)"
  [[ $cm == "$head7" ]] || die "$base: commit $cm difere do HEAD deste repositório"
  [[ $sdk == "$pubsdk" ]] || die "$base: commit do SDK da Spark ($sdk) difere do pubspec.yaml ($pubsdk)"
  [[ $nv == "$pubver" || $nv == "$pubver-main.$cm" ]] || die "$base: versão $nv difere do pubspec.yaml ($pubver)"
  [[ $bld =~ ^[0-9]+$ ]] || die "$base: build inválido no VERSION"
  spark_gate "$base" "$top/app" "$sdk"

  # the top level: exactly the known files; the scripts and the icon are the repo's own, app.sha256 is regenerated
  want_top=$'README.txt\nVERSION\napp\napp.sha256\ninstall.sh\nverify-release.sh'
  [[ $(find "$top" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort) == "$want_top" ]] || die "$base: a pasta do pacote não tem exatamente $(tr '\n' ' ' <<<"$want_top")"
  [[ -f $top/install.sh && ! -L $top/install.sh ]] && cmp -s "$top/install.sh" "$repo/tool/install-linux.sh" || die "$base: install.sh difere do tool/install-linux.sh do repositório"
  [[ -f $top/verify-release.sh && ! -L $top/verify-release.sh ]] && cmp -s "$top/verify-release.sh" "$repo/tool/verify-linux-release.sh" || die "$base: verify-release.sh difere do tool/verify-linux-release.sh do repositório"
  [[ -f $top/app/ibirapay-wallet.png && ! -L $top/app/ibirapay-wallet.png ]] && cmp -s "$top/app/ibirapay-wallet.png" "$repo/assets/logo.png" || die "$base: o ícone difere de assets/logo.png"
  (cd "$top/app" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) >"$x/app.sha256.expected"
  cmp -s "$x/app.sha256.expected" "$top/app.sha256" || die "$base: app.sha256 não corresponde ao conteúdo de app/"

  attest_gate "$base" "$x" "$top/app" "$cm" "$bld" "$sdk"
  rm -rf "$x"
}
# The .deb runs as root at install time, so it gets the strictest reading: it is only ever a second FORMAT of an attested app/.
check_deb() {
  local db=$1 base nv x members ctl fields want_fields dat listing bad v ch cm sdk bld d e dep deps depre
  base=$(basename "$db")
  [[ $base =~ ^ibirapay-wallet_([0-9]+\.[0-9]+\.[0-9]+)_amd64\.deb$ ]] || die "$base: nome fora do padrão ibirapay-wallet_<X.Y.Z>_amd64.deb"
  nv=${BASH_REMATCH[1]}
  [[ $nv == "$pubver" ]] || die "$base: versão $nv difere do pubspec.yaml ($pubver)"
  command -v dpkg-deb >/dev/null && command -v ar >/dev/null || die "$base: precisa de dpkg-deb e ar para conferir o .deb"
  x=$(mktemp -d "$work/x.XXXXXX")
  members=$(ar t "$db" 2>/dev/null) || die "$base: não é um pacote .deb (ar)"
  [[ $(wc -l <<<"$members") == 3 ]] && grep -qx debian-binary <<<"$members" && grep -Eqx 'control\.tar\.(xz|gz|zst)' <<<"$members" && grep -Eqx 'data\.tar\.(xz|gz|zst)' <<<"$members" \
    || die "$base: os membros do .deb não são exatamente debian-binary, control.tar e data.tar ($(tr '\n' ' ' <<<"$members"))"
  # control: the one file 'control'. A preinst/postinst/prerm/postrm (or conffiles/triggers) would run as root: refused outright.
  ctl=$x/ctl; mkdir "$ctl"
  dpkg-deb -e "$db" "$ctl" || die "$base: não consegui ler a área de controle"
  [[ $(find "$ctl" -mindepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' ') == "control " ]] || die "$base: o pacote traz scripts de mantenedor ou arquivos além de 'control' ($(find "$ctl" -mindepth 1 -printf '%f ')): recusado"
  [[ -f $ctl/control && ! -L $ctl/control ]] || die "$base: control inválido"
  # no folded (indented) line except under Description, and no blank line: dpkg reads a field across continuation lines, this script
  # reads its first line, and a second paragraph would be a second package record
  awk '/^[^ \t]/ {f=$1} /^[ \t]/ && f != "Description:" {exit 1}' "$ctl/control" || die "$base: campo dobrado em várias linhas fora do Description no control (Depends em duas linhas?): recusado"
  if grep -q '^[[:space:]]*$' "$ctl/control"; then die "$base: linha em branco no control: recusado"; fi
  fields=$(sed -n 's/^\([A-Za-z][A-Za-z0-9-]*\):.*/\1/p' "$ctl/control" | LC_ALL=C sort | tr '\n' ' ')
  want_fields="Architecture Depends Description Homepage Installed-Size Maintainer Package Priority Section Version "
  [[ $fields == "$want_fields" ]] || die "$base: campos do control fora do esperado ($fields), esperado ($want_fields)"
  cf() { sed -n "s/^$1: //p" "$ctl/control" | head -n 1; }
  [[ $(cf Package) == ibirapay-wallet && $(cf Architecture) == amd64 && $(cf Version) == "$nv" ]] || die "$base: Package/Architecture/Version do control não são ibirapay-wallet/amd64/$nv"
  [[ $(cf Installed-Size) =~ ^[0-9]+$ ]] || die "$base: Installed-Size inválido"
  depre=$("$here/package-deb.sh" --print-depends-regex)
  IFS=, read -r -a deps <<<"$(cf Depends)"
  for dep in "${deps[@]}"; do
    dep=${dep# }
    [[ $dep =~ $depre ]] || die "$base: Depends '$dep' fora do permitido (só bibliotecas do sistema)"
  done
  # data: only the known paths, only files, directories and our one symlink, nothing unsafe
  dat=$x/data; mkdir "$dat"
  dpkg-deb --fsys-tarfile "$db" >"$x/data.tar" || die "$base: não consegui ler a área de dados"
  listing=$(tar -tf "$x/data.tar") || die "$base: data.tar ilegível"
  if grep -Eq '(^|/)\.\.(/|$)' <<<"$listing"; then die "$base: caminho com .. no pacote"; fi
  bad=$(grep -Ev '^\./$|^\./(opt|usr|usr/bin|usr/share|usr/share/applications|usr/share/doc|usr/share/doc/ibirapay-wallet|usr/share/metainfo|usr/share/icons|usr/share/icons/hicolor|usr/share/icons/hicolor/512x512|usr/share/icons/hicolor/512x512/apps)/$|^\./opt/ibirapay-wallet(/.*)?$|^\./usr/bin/ibirapay-wallet$|^\./usr/share/applications/com\.ibirapay\.wallet\.desktop$|^\./usr/share/metainfo/com\.ibirapay\.wallet\.metainfo\.xml$|^\./usr/share/icons/hicolor/512x512/apps/com\.ibirapay\.wallet\.png$|^\./usr/share/doc/ibirapay-wallet/(VERSION|copyright)$' <<<"$listing" | head -n 5 || true)
  [[ -z $bad ]] || die "$base: caminhos fora do esperado no pacote: $(tr '\n' ' ' <<<"$bad")"
  bad=$(tar -tvf "$x/data.tar" | grep -Ev '^[-dl]' | head -n 3 || true)
  [[ -z $bad ]] || die "$base: o pacote tem hardlink, dispositivo ou fifo: $(tr '\n' ' ' <<<"$bad")"
  # dpkg installs every file with the owner recorded in the archive: all of it must be root:root (a package built by a normal
  # user keeps the same bytes and modes but would hand /opt/ibirapay-wallet and the menu entry to that user)
  bad=$(tar --numeric-owner -tvf "$x/data.tar" | awk '$2 != "0/0"' | head -n 3 || true)
  [[ -z $bad ]] || die "$base: dono não-root no pacote (tem de ser root:root): $(tr '\n' ';' <<<"$bad")"
  tar -C "$dat" --no-same-owner -xpf "$x/data.tar" || die "$base: falha ao extrair"
  bad=$(find "$dat" ! -type l -perm /7022 -printf '%m %P\n' | head -n 5)
  [[ -z $bad ]] || die "$base: setuid/setgid/sticky ou gravável por grupo/outros no pacote: $(tr '\n' ';' <<<"$bad")"
  [[ -L $dat/usr/bin/ibirapay-wallet && $(readlink "$dat/usr/bin/ibirapay-wallet") == /opt/ibirapay-wallet/ibirapay_wallet ]] || die "$base: /usr/bin/ibirapay-wallet não é o link esperado"
  [[ -f $dat/usr/share/applications/com.ibirapay.wallet.desktop && ! -L $dat/usr/share/applications/com.ibirapay.wallet.desktop ]] \
    && "$here/package-deb.sh" --print-desktop | cmp -s - "$dat/usr/share/applications/com.ibirapay.wallet.desktop" || die "$base: o .desktop difere do que o tool/package-deb.sh gera"
  # the icon the Software Center shows is the app's own logo, and the store metadata is a plain file (its bytes are re-checked below,
  # by the rebuild); both must be regular files
  [[ -f $dat/usr/share/icons/hicolor/512x512/apps/com.ibirapay.wallet.png && ! -L $dat/usr/share/icons/hicolor/512x512/apps/com.ibirapay.wallet.png ]] \
    && cmp -s "$dat/usr/share/icons/hicolor/512x512/apps/com.ibirapay.wallet.png" "$repo/assets/logo.png" || die "$base: o ícone do tema difere de assets/logo.png"
  [[ -f $dat/usr/share/metainfo/com.ibirapay.wallet.metainfo.xml && ! -L $dat/usr/share/metainfo/com.ibirapay.wallet.metainfo.xml ]] || die "$base: falta o metainfo da loja de aplicativos"
  d=$dat/opt/ibirapay-wallet
  [[ -d $d && ! -L $d && -f $dat/usr/share/doc/ibirapay-wallet/VERSION && ! -L $dat/usr/share/doc/ibirapay-wallet/VERSION ]] || die "$base: faltam /opt/ibirapay-wallet ou o VERSION do pacote"
  field() { sed -n "s/^$1=//p" "$dat/usr/share/doc/ibirapay-wallet/VERSION" | head -n 1; }
  v=$(field version); ch=$(field channel); cm=$(field commit); sdk=$(field sdk); bld=$(field build)
  [[ $v == "$nv" ]] || die "$base: a versão do nome ($nv) difere da do VERSION interno ($v)"
  [[ $ch == main && $ch != *unverified* ]] || die "$base: canal '$ch', só o canal main pode ser assinado (build de teste não é release)"
  [[ $cm == "$head7" ]] || die "$base: commit $cm difere do HEAD deste repositório"
  [[ $sdk == "$pubsdk" ]] || die "$base: commit do SDK da Spark ($sdk) difere do pubspec.yaml ($pubsdk)"
  [[ $bld =~ ^[0-9]+$ ]] || die "$base: build inválido no VERSION"
  spark_gate "$base" "$d" "$sdk"
  [[ -f $d/ibirapay-wallet.png && ! -L $d/ibirapay-wallet.png ]] && cmp -s "$d/ibirapay-wallet.png" "$repo/assets/logo.png" || die "$base: o ícone difere de assets/logo.png"
  attest_gate "$base" "$x" "$d" "$cm" "$bld" "$sdk"
  # Two readers, one file: this script read the package with GNU tar, dpkg installs it with its own reader, and an archive crafted for the
  # difference could show one tree here and unpack another as root. So the package must be BYTE FOR BYTE what tool/package-deb.sh makes
  # from the attested content it was just shown to hold (same commit time, the Depends line validated above): then no reader matters.
  mkdir -p "$x/rb/stage" "$x/rb/out"
  cp -a "$d" "$x/rb/stage/app"; cp "$dat/usr/share/doc/ibirapay-wallet/VERSION" "$x/rb/stage/VERSION"
  SOURCE_DATE_EPOCH=$(git -C "$repo" log -1 --format=%ct) "$here/package-deb.sh" --stage "$x/rb/stage" --out "$x/rb/out" --depends "$(cf Depends)" >/dev/null 2>"$x/rb/err" \
    || die "$base: não consegui reconstruir o pacote para comparar: $(head -c 300 "$x/rb/err")"
  cmp -s "$x/rb/out/$base" "$db" || die "$base: NÃO é byte a byte o que o tool/package-deb.sh gera deste conteúdo (outra compressão, outra ordem, cabeçalhos extras?): recusado"
  rm -rf "$x"
}
for tb in "${tarballs[@]}"; do check_tarball "$tb"; done
for db in "${debs[@]}"; do check_deb "$db"; done
hook after-validate

# --- 3. sign the snapshot (re-hashed first), then publish exactly those bytes
rehash "antes de assinar"
for f in "${tosign[@]}"; do
  ssh-keygen -Y sign -n "$NS" -f "$KEY" "$f" || die "a assinatura de $(basename "$f") falhou"
  [[ -s $f.sig ]] || die "ssh-keygen não gerou $f.sig"
  ssh-keygen -Y verify -f "$SIGNERS" -I "$PRINCIPAL" -n "$NS" -s "$f.sig" <"$f" >/dev/null 2>&1 || die "$(basename "$f").sig não confere com $SIGNERS: a chave usada não é a registrada lá (nada foi publicado)"
done
rehash "depois de assinar"

publish() { # $1 = snapshot file, $2 = destination path; temp name in the destination dir, then rename
  local t
  t=$(mktemp "$(dirname "$2")/.$(basename "$2").XXXXXX") || die "não consegui escrever em $(dirname "$2")"
  cp -- "$1" "$t" && chmod 644 "$t" && mv -f -- "$t" "$2" || { rm -f "$t"; die "falha ao publicar $2"; }
}
published=()
for s in "${!want[@]}"; do publish "$s" "${dest[$s]}"; published+=("$s"); done
for s in "${tosign[@]}"; do publish "$s.sig" "${dest[$s]}.sig"; done
for s in "${published[@]}"; do
  signed=0; for t in "${tosign[@]}"; do [[ $t == "$s" ]] && signed=1; done
  if (( ! signed )); then rm -f -- "${dest[$s]}.sig"; fi
done
hook after-publish
for s in "${!want[@]}"; do
  if [[ $(sha256sum <"${dest[$s]}" | cut -d' ' -f1) != "${want[$s]}" ]]; then
    for t in "${tosign[@]}"; do rm -f -- "${dest[$t]}.sig"; done
    die "${dest[$s]} mudou depois de publicado: apaguei os .sig, confira o diretório"
  fi
done
for s in "${tosign[@]}"; do
  ssh-keygen -Y verify -f "$SIGNERS" -I "$PRINCIPAL" -n "$NS" -s "${dest[$s]}.sig" <"${dest[$s]}" >/dev/null 2>&1 || { rm -f -- "${dest[$s]}.sig"; die "${dest[$s]}.sig não confere depois de publicado"; }
  echo "assinado e conferido: ${dest[$s]}.sig"
done
