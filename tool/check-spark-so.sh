#!/usr/bin/env bash
# Is this Spark .so a reviewed build of this SDK commit?   tool/check-spark-so.sh <so> <sdk-commit-40hex> [manifest]
# Exit 0 only when tool/spark-so.sha256 (or the manifest argument) lists "<commit> <sha256 of the .so>". Anything else
# (no entry for the commit, other hash, malformed manifest, missing file) exits 1 with the reason and how to fix it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "check-spark-so: $*" >&2; exit 1; }
so=${1:-}; sdk=${2:-}; manifest=${3:-$here/spark-so.sha256}
[[ -f $so && $sdk =~ ^[0-9a-f]{40}$ ]] || die "uso: tool/check-spark-so.sh <so> <commit do SDK, 40 hex> [manifesto]"
[[ -f $manifest ]] || die "falta o manifesto $manifest"
got=$(sha256sum "$so" | cut -d' ' -f1)
listed=""
while read -r c h extra; do
  [[ -z $c || $c == \#* ]] && continue
  [[ $c =~ ^[0-9a-f]{40}$ && $h =~ ^[0-9a-f]{64}$ && -z $extra ]] || die "linha malformada em $manifest: '$c $h $extra'"
  if [[ $c == "$sdk" ]]; then
    listed+=" ${h:0:12}"
    if [[ $h == "$got" ]]; then exit 0; fi
  fi
done <"$manifest"
how="Se este build é legítimo: confira o BUILD-INFO.txt, adicione a linha '$sdk $got' a tool/spark-so.sha256 num PR revisado, faça o merge no main e refaça o release."
if [[ -z $listed ]]; then die "o manifesto não tem nenhuma linha para o commit $sdk do SDK. A biblioteca $so tem sha256 $got. $how"; fi
die "a biblioteca $so tem sha256 $got, que NÃO é nenhum dos revisados para o commit $sdk (revisados:$listed...). $how"
