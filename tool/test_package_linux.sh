#!/usr/bin/env bash
# Packages a bundle, installs it into a temp --prefix with HOME pointing at a temp dir, checks files, symlink and .desktop,
# uninstalls and asserts nothing is left. Never touches the real HOME.
#   tool/test_package_linux.sh [bundle-dir]     (no argument: a small fake bundle)
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "ok   $*"; }
check() { local msg=$1; shift; if "$@"; then pass "$msg"; else fail "$msg"; fi; }
refuse() { local msg=$1; shift; if "$@" >/dev/null 2>&1; then fail "$msg (deveria falhar)"; else pass "$msg"; fi; }

bundle=${1:-}
if [[ -z $bundle ]]; then
  pv=$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$repo/pubspec.yaml")
  bundle=$tmp/fake/ibirapay-wallet-linux-$pv-test.abc1234+1
  mkdir -p "$bundle/lib" "$bundle/data/flutter_assets"
  echo x >"$bundle/lib/libbreez_sdk_spark_flutter.so"
  printf '#!/bin/sh\necho fake\n' >"$bundle/ibirapay_wallet"; chmod 755 "$bundle/ibirapay_wallet"
  echo x >"$bundle/lib/libfake.so"; echo x >"$bundle/data/icudtl.dat"; echo x >"$bundle/data/flutter_assets/a"
  echo "(bundle falso: sem ELF, glibc 'nenhuma')"
fi
ver=$(basename "$bundle"); ver=${ver#ibirapay-wallet-linux-}; ver=${ver%+*}
out=$tmp/out
"$repo/tool/package-linux.sh" "$bundle" --out "$out" 2>"$tmp/pkg.err" >"$tmp/pkg.out" || { cat "$tmp/pkg.err" >&2; fail "package-linux.sh"; }
tb=$out/ibirapay-wallet-$ver-linux-x64.tar.gz
check "tarball e SHA256SUMS criados" test -f "$tb" -a -f "$out/SHA256SUMS"
check "sha256sum -c SHA256SUMS" bash -c "cd '$out' && sha256sum -c --quiet SHA256SUMS"
# a second packaging of the same bundle gives the same bytes
"$repo/tool/package-linux.sh" "$bundle" --out "$tmp/out2" >/dev/null 2>&1
check "empacotamento reprodutível (mesmo sha256)" cmp -s "$tb" "$tmp/out2/ibirapay-wallet-$ver-linux-x64.tar.gz"

check "tar só tem a pasta ibirapay-wallet-$ver, sem caminho absoluto ou .." bash -c "! tar -tzf '$tb' | grep -v '^ibirapay-wallet-$ver/' && ! tar -tzf '$tb' | grep -E '(^/|\.\.)'"
for f in install.sh verify-release.sh README.txt VERSION app.sha256 app/ibirapay_wallet app/ibirapay-wallet.png; do
  check "tar contém $f" bash -c "tar -tzf '$tb' | grep -qx 'ibirapay-wallet-$ver/$f'"
done
mkdir "$tmp/x"; tar -C "$tmp/x" -xzf "$tb"
pk=$tmp/x/ibirapay-wallet-$ver
for k in version build channel commit sdk spark_so_sha256; do check "VERSION tem $k=" grep -q "^$k=." "$pk/VERSION"; done
check "VERSION: version bate com o nome do tarball" grep -qx "version=$ver" "$pk/VERSION"
check "VERSION: sha256 da Spark bate com a lib do pacote" bash -c "grep -qx \"spark_so_sha256=\$(sha256sum '$pk/app/lib/libbreez_sdk_spark_flutter.so' | cut -d' ' -f1)\" '$pk/VERSION'"
refuse "--version fora do padrão X.Y.Z é recusado" "$repo/tool/package-linux.sh" "$bundle" --version "$ver" --out "$tmp/o3"
refuse "--version diferente do pubspec é recusado" "$repo/tool/package-linux.sh" "$bundle" --version 9.9.9 --out "$tmp/o3"
refuse "bundle com nome fora do padrão é recusado" "$repo/tool/package-linux.sh" "$tmp/fake" --out "$tmp/o3"
check "README.txt traz glibc medida" grep -q '^  - glibc ' "$pk/README.txt"
check "README.txt traz o comando de conferência" grep -q 'sha256sum -c SHA256SUMS' "$pk/README.txt"
check "README.txt ensina a conferir a assinatura (ssh-keygen -Y verify)" grep -q 'ssh-keygen -Y verify' "$pk/README.txt"
check "README.txt não diz mais que o pacote é sem assinatura" bash -c "! grep -q 'não tem assinatura' '$pk/README.txt'"
check "verify-release.sh vai executável no pacote" test -x "$pk/verify-release.sh"
check "package-linux imprime o comando de assinar" grep -q 'tool/sign-linux-release.sh .*SHA256SUMS' "$tmp/pkg.err"
if grep -q '—' "$pk/README.txt" "$pk/install.sh"; then fail "travessão em README/install"; fi
if [[ -z ${1:-} ]]; then check "bundle falso: glibc nenhuma" grep -q 'glibc ? ' "$pk/README.txt"; else
  echo "     $(grep '^  - glibc ' "$pk/README.txt")"; fi

home=$tmp/home; prefix=$home/.local
mkdir -p "$home"
inst() { HOME=$home env -u XDG_DATA_HOME "$pk/install.sh" "$@"; }
snap() { (cd "$home" && find . | LC_ALL=C sort); }
files_left() { find "$home" \( -type f -o -type l \) -print | grep . ; }

inst --prefix "$prefix" >"$tmp/inst.out" 2>&1 || { cat "$tmp/inst.out" >&2; fail "install.sh"; }
app=$prefix/opt/ibirapay-wallet; link=$prefix/bin/ibirapay-wallet; desk=$prefix/share/applications/com.ibirapay.wallet.desktop
check "executável instalado" test -x "$app/ibirapay_wallet"
check "lib/ e data/ instalados" test -d "$app/lib" -a -d "$app/data/flutter_assets"
check "ícone instalado (png)" test -f "$app/ibirapay-wallet.png"
check "link aponta para o executável instalado" test "$(readlink "$link")" = "$app/ibirapay_wallet"
check "link resolve" test -x "$link"
check ".desktop existe" test -f "$desk"
check "Exec do .desktop é o link e existe" bash -c "grep -qx 'Exec=$link' '$desk' && test -x '$link'"
check "Icon do .desktop existe" bash -c "test -f \"\$(sed -n 's/^Icon=//p' '$desk')\""
if command -v desktop-file-validate >/dev/null; then check "desktop-file-validate" desktop-file-validate "$desk"; else echo "skip desktop-file-validate (não instalado)"; fi
check "nada dentro do HOME fora do prefix" bash -c "! find '$home' -mindepth 1 -not -path '$prefix' -not -path '$prefix/*' | grep ."
check "nada gravável por grupo/outros em $app" bash -c "! find '$app' -perm /022 | grep ."

s1=$(snap)
inst --prefix "$prefix" >/dev/null 2>&1
check "segunda instalação idempotente (mesma árvore)" test "$s1" = "$(snap)"

# integrity gate: a corrupted package must not touch the installed copy
cp -a "$pk" "$tmp/bad"; chmod u+w "$tmp/bad/app/data/icudtl.dat"; echo corrupto >>"$tmp/bad/app/data/icudtl.dat"
refuse "pacote corrompido é recusado" env HOME="$home" "$tmp/bad/install.sh" --prefix "$prefix"
check "instalação anterior intacta após recusa" test "$s1" = "$(snap)"
refuse "--prefix com espaço é recusado" inst --prefix "$tmp/com espaco"
refuse "--prefix relativo é recusado" inst --prefix relativo
# does not overwrite a foreign file in bin/
mkdir -p "$tmp/p2/bin"; echo meu >"$tmp/p2/bin/ibirapay-wallet"
refuse "não sobrescreve arquivo alheio em bin/" inst --prefix "$tmp/p2"
check "arquivo alheio intacto" test "$(cat "$tmp/p2/bin/ibirapay-wallet")" = meu

# a package carrying setuid/setgid and group/other-writable bits is neutralised on install (executable bits stay)
cp -a "$pk" "$tmp/suid"; chmod 4755 "$tmp/suid/app/ibirapay_wallet"; chmod 2755 "$tmp/suid/app/lib/libfake.so" 2>/dev/null || chmod 2755 "$tmp/suid/app/lib/$(ls "$tmp/suid/app/lib" | head -n 1)"
chmod 777 "$tmp/suid/app/data"; chmod 666 "$tmp/suid/app/data/icudtl.dat"
check "fixture: o pacote malicioso tem setuid" bash -c "test \$(stat -c %a '$tmp/suid/app/ibirapay_wallet') = 4755"
mkdir -p "$tmp/h2"; HOME=$tmp/h2 "$tmp/suid/install.sh" --prefix "$tmp/h2/p" >/dev/null 2>&1 || fail "install do pacote com setuid"
ia=$tmp/h2/p/opt/ibirapay-wallet
check "setuid/setgid/sticky e escrita de grupo/outros removidos da instalação" bash -c "! find '$ia' ! -type l -perm /7022 | grep ."
check "o executável continua executável (755)" bash -c "test \$(stat -c %a '$ia/ibirapay_wallet') = 755 && test -x '$ia/ibirapay_wallet'"
check "a pasta data/ continua acessível (755)" bash -c "test \$(stat -c %a '$ia/data') = 755"

# uninstall (the installed copy, as the README says) leaves no installed file; user data is untouched
mkdir -p "$home/.local/share/com.ibirapay.wallet"; echo dado >"$home/.local/share/com.ibirapay.wallet/db"
HOME=$home "$app/install.sh" --uninstall --prefix "$prefix" >/dev/null
check "uninstall: sem opt/ibirapay-wallet, link nem .desktop" bash -c "! test -e '$app' && ! test -L '$link' && ! test -e '$desk'"
check "uninstall: só sobrou o dado do usuário" test "$(files_left)" = "$home/.local/share/com.ibirapay.wallet/db"
rm -rf "$home/.local/share/com.ibirapay.wallet"
check "uninstall: nenhum arquivo nem link sobrou" bash -c "! find '$home' \( -type f -o -type l \) | grep ."
check "uninstall: nada com nome ibirapay sobrou" bash -c "! find '$home' -iname '*ibirapay*' | grep ."
check "uninstall repetido não falha" env HOME="$home" "$pk/install.sh" --uninstall --prefix "$prefix"
# attestation: a symlink target with a newline (also a trailing one) is refused, a plain one is attested
att=$(mktemp -d); mkdir "$att/b"
for tgt in $'a\nF 644 deadbeef x' $'trail\n'; do
  rm -f "$att/b/l"; ln -s "$tgt" "$att/b/l"
  check "atestado recusa destino de link com quebra de linha" bash -c "! '$repo/tool/attest-linux.sh' '$att/b' 1.1.2 5 abcdef1 0123456789012345678901234567890123456789 >/dev/null 2>&1"
done
rm -f "$att/b/l"; ln -s ok-target "$att/b/l"
check "atestado aceita destino de link comum" bash -c "'$repo/tool/attest-linux.sh' '$att/b' 1.1.2 5 abcdef1 0123456789012345678901234567890123456789 | grep -q '^L 777 ok-target ./l\$'"
rm -rf "$att"
echo "PASSOU"
