#!/usr/bin/env bash
# Prints the attestation manifest of a bundle directory (stdout), the same bytes for the same tree:
#   tool/attest-linux.sh <dir> <version X.Y.Z> <build> <commit7> <sdk commit> [excluded path, e.g. ./ibirapay-wallet.png]
# Header lines (version, build, commit, sdk) then one line per entry under <dir>, sorted by path (C locale):
#   F <mode> <sha256> <path>   regular file   L <mode> <target> <path>   symlink   D <mode> - <path>   directory
# <mode> is the COMPLETE octal permission mode (stat %a: setuid/setgid/sticky bits included, e.g. 755 or 4755).
# Used by tool/build-linux.sh (release) to write the attestation and by tool/sign-linux-release.sh to recompute it.
set -euo pipefail
die() { echo "attest-linux: $*" >&2; exit 1; }
dir=${1:-}; ver=${2:-}; build=${3:-}; commit=${4:-}; sdk=${5:-}; skip=${6:-}
[[ -d $dir && -n $ver && $build =~ ^[0-9]+$ && $commit =~ ^[0-9a-f]{7}$ && $sdk =~ ^[0-9a-f]{40}$ ]] || die "uso: tool/attest-linux.sh <dir> <X.Y.Z> <build> <commit7> <sdk40> [excluido]"
printf 'version %s\nbuild %s\ncommit %s\nsdk %s\n' "$ver" "$build" "$commit" "$sdk"
cd "$dir"
while IFS= read -r -d '' p; do
  [[ $p == "$skip" ]] && continue
  [[ $p != *$'\n'* ]] || die "nome de arquivo com quebra de linha: não atestável"
  m=$(stat -c %a "$p")
  if [[ -L $p ]]; then
    t=$(readlink -n "$p"; printf x); t=${t%x}   # the sentinel keeps a trailing newline that $(...) would strip
    [[ $t != *[[:cntrl:]]* ]] || die "destino de link com caractere de controle (quebra de linha injetaria uma linha no atestado): $p"
    printf 'L %s %s %s\n' "$m" "$t" "$p"
  elif [[ -d $p ]]; then printf 'D %s - %s\n' "$m" "$p"
  elif [[ -f $p ]]; then printf 'F %s %s %s\n' "$m" "$(sha256sum <"$p" | cut -d' ' -f1)" "$p"
  else printf 'X %s - %s\n' "$m" "$p"; fi
done < <(find . -mindepth 1 -print0 | LC_ALL=C sort -z)
