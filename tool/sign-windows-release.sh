#!/usr/bin/env bash
# Signs the Windows release (installer + zip) with the release key, which lives in the owner's YubiKey (FIDO2, ssh-keygen -Y sign).
#   tool/sign-windows-release.sh <dir with SHA256SUMS, setup.exe and zip> <build attestation>
# Run it in YOUR terminal on the machine the YubiKey is plugged into (PIN + touch). It writes <dir>/SHA256SUMS.sig, the only proof of
# authenticity the Windows download has (the installer is not Authenticode-signed): users verify it with ssh-keygen -Y verify and
# the public key of tool/linux-release-signers, the same key and namespace as the Linux release (README, "Windows").
#
# Copy first, from the Windows build machine: the dir that tool\package-windows.ps1 wrote (SHA256SUMS + the two files) and the
# attestation tool\build-windows.ps1 left in %LOCALAPPDATA%\ibirapay-attest\wallet-windows\<sha>+<build>.sha256.
#
# What it refuses (nothing is signed unless ALL of it holds), always on private copies of the files:
#  - a repository that is not a clean main equal to origin/main (the release is built from there);
#  - SHA256SUMS that lists anything but the installer and the zip of THIS release (names ibirapay-wallet-X.Y.Z-main.<sha>-windows-x64*,
#    X.Y.Z = pubspec.yaml, <sha> = HEAD; a test or unverified name never matches), or does not match the files;
#  - an attestation that is not for HEAD / channel main / this version / the SDK commit pinned in pubspec.yaml, or whose Spark DLL
#    is not listed in tool/spark-dll.sha256;
#  - a zip whose files are not exactly the attested bundle (+ the repo's installer/LEIA-ME.txt), or with unsafe entry names.
# The installer itself is built from that same bundle by Inno Setup and cannot be re-derived here: it is covered by being listed in
# the SHA256SUMS the owner signs on the build machine's word, which is why the zip is the part checked byte for byte.
#
# Env: IBIRAPAY_RELEASE_KEY = key (default ~/.config/ibirapay-release/linux-release), IBIRAPAY_RELEASE_SIGNERS = signers file,
#      IBIRAPAY_SIGN_TEST_NO_TTY=1 (tests only).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
die() { echo "sign-windows-release: $*" >&2; exit 1; }
NS=ibirapay-release
PRINCIPAL=ibirapay-linux-release
KEY=${IBIRAPAY_RELEASE_KEY:-$HOME/.config/ibirapay-release/linux-release}
SIGNERS=${IBIRAPAY_RELEASE_SIGNERS:-$here/linux-release-signers}
repo=$(cd "$here/.." && pwd)

(($# == 2)) || die "uso: tool/sign-windows-release.sh <pasta com SHA256SUMS, instalador e zip> <atestado do build>"
src=$1; attest=$2
[[ -d $src ]] || die "$src não é uma pasta"
[[ -f $attest ]] || die "$attest não é um arquivo"
if [[ ! -t 0 && ${IBIRAPAY_SIGN_TEST_NO_TTY:-} != 1 ]]; then die "sem terminal: o PIN da chave é digitado no seu terminal, nunca por pipe, argumento ou variável"; fi
unset SSH_ASKPASS SSH_ASKPASS_REQUIRE
command -v ssh-keygen >/dev/null || die "falta o ssh-keygen (OpenSSH)"
command -v python3 >/dev/null || die "falta o python3"
[[ -f $KEY ]] || die "não achei a chave $KEY (defina IBIRAPAY_RELEASE_KEY)"
[[ -f $SIGNERS ]] || die "falta o arquivo de assinantes $SIGNERS"
body=$(grep -v '^[[:space:]]*#' "$SIGNERS" | grep -v '^[[:space:]]*$' || true)
[[ -n $body ]] || die "$SIGNERS não tem nenhum assinante"
if grep -q PLACEHOLDER <<<"$body"; then die "$SIGNERS ainda tem a linha PLACEHOLDER"; fi

# --- the repository: a clean main equal to origin/main
[[ -z $(git -C "$repo" status --porcelain) ]] || die "o repositório tem mudanças não commitadas: assine só a partir do main limpo"
git -C "$repo" fetch -q origin || die "git fetch origin falhou"
[[ $(git -C "$repo" rev-parse --abbrev-ref HEAD) == main ]] || die "assine só a partir do main"
head=$(git -C "$repo" rev-parse HEAD)
[[ $head == $(git -C "$repo" rev-parse origin/main) ]] || die "main local difere de origin/main: git pull"
head7=${head:0:7}
pubver=$(sed -n 's/^version: \([0-9]*\.[0-9]*\.[0-9]*\).*/\1/p' "$repo/pubspec.yaml" | head -n 1)
pubsdk=$(sed -n '/^  breez_sdk_spark_flutter:/,/^  [^ ]/s/^ *ref: *//p' "$repo/pubspec.yaml" | head -n 1)
[[ -n $pubver && $pubsdk =~ ^[0-9a-f]{40}$ ]] || die "não consegui ler a versão e o commit do SDK em pubspec.yaml"

# --- private copies: everything below looks at these, never at the originals again
work=$(mktemp -d); chmod 700 "$work"; trap 'rm -rf "$work"' EXIT
snap=$work/snap; mkdir -m 700 "$snap"
sums_o=$src/SHA256SUMS
[[ -f $sums_o && ! -L $sums_o ]] || die "falta $sums_o (ou é um link)"
cp -- "$sums_o" "$snap/SHA256SUMS"; cp -- "$attest" "$snap/attest"
setup= zip=
n=0
while read -r h name; do
  name=${name#\*}
  [[ $h =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS: hash malformado em '$name'"
  [[ $name != */* && $name != *..* ]] || die "SHA256SUMS lista '$name', fora desta pasta: não vou assinar"
  if [[ $name == "ibirapay-wallet-$pubver-main.$head7-windows-x64-setup.exe" ]]; then setup=$name
  elif [[ $name == "ibirapay-wallet-$pubver-main.$head7-windows-x64.zip" ]]; then zip=$name
  else die "SHA256SUMS lista '$name', que não é o instalador nem o zip da versão $pubver do commit $head7: não vou assinar"
  fi
  n=$((n+1))
done <"$snap/SHA256SUMS"
[[ $n -eq 2 && -n $setup && -n $zip ]] || die "SHA256SUMS tem de listar exatamente o instalador e o zip (achei $n linha(s))"
for f in "$setup" "$zip"; do
  [[ -f $src/$f && ! -L $src/$f ]] || die "falta $src/$f (ou é um link)"
  cp -- "$src/$f" "$snap/$f"
done
(cd "$snap" && sha256sum -c --quiet SHA256SUMS) || die "SHA256SUMS não confere com os arquivos: não vou assinar"

# --- the attestation and the zip, compared by python (zip entries are untrusted input)
python3 -I - "$snap/attest" "$snap/$zip" "$repo" "$head" "$pubver" "$pubsdk" "$pubver-main.$head7" <<'PY' || die "o conteúdo não passou na conferência (veja acima): não vou assinar"
import hashlib, re, sys, zipfile
attest, zpath, repo, head, ver, sdk, label = sys.argv[1:8]
def fail(m): sys.exit(m)
hdr, want = {}, {}
for l in open(attest, encoding="ascii").read().splitlines():
    m = re.fullmatch(r"(commit|build|channel|version|spark_sdk)=(\S+)", l)
    if m: hdr[m[1]] = m[2]; continue
    m = re.fullmatch(r"([0-9a-f]{64})  (\S.*)", l)
    if m:
        if m[2] in want: fail("atestado repete " + m[2])
        want[m[2]] = m[1]; continue
    if l.strip(): fail("linha malformada no atestado: " + l)
if hdr.get("channel") != "main": fail("o atestado não é de um build de release (channel=%s)" % hdr.get("channel"))
if hdr.get("commit") != head: fail("o atestado é do commit %s, não de %s" % (hdr.get("commit"), head))
if hdr.get("version") != ver: fail("o atestado é da versão %s, pubspec.yaml diz %s" % (hdr.get("version"), ver))
if hdr.get("spark_sdk") != sdk: fail("o atestado é do SDK %s, pubspec.yaml fixa %s" % (hdr.get("spark_sdk"), sdk))
if not re.fullmatch(r"\d+", hdr.get("build", "")): fail("atestado sem número de build")
dll = want.get("breez_sdk_spark_flutter.dll")
if not dll: fail("o atestado não lista breez_sdk_spark_flutter.dll")
ok = False
for l in open(repo + "/tool/spark-dll.sha256", encoding="ascii").read().splitlines():
    l = l.strip()
    if not l or l.startswith("#"): continue
    f = l.split()
    if len(f) == 2 and f[0] == sdk and f[1] == dll: ok = True
if not ok: fail("a DLL do Spark do atestado (%s) não está em tool/spark-dll.sha256 para o SDK %s" % (dll[:12], sdk[:12]))
top = "ibirapay-wallet-%s-windows-x64/" % label
got = {}
with zipfile.ZipFile(zpath) as z:
    raw = open(zpath, "rb").read()
    eocd = raw.rfind(b"PK\x05\x06")
    if eocd < 0 or z.comment or eocd + 22 != len(raw): fail("o zip tem bytes depois do fim ou comentário: não é o que o empacotador gerou")
    for i in z.infolist():
        n = i.filename
        if n.startswith("/") or ".." in n.split("/") or "\\" in n or ":" in n or not n.startswith(top): fail("entrada de zip insegura ou fora da pasta do release: " + n)
        if i.is_dir(): continue
        if (i.external_attr >> 16) & 0o170000 == 0o120000: fail("link simbólico no zip: " + n)
        rel = n[len(top):]
        if rel in got: fail("entrada repetida no zip: " + n)
        got[rel] = hashlib.sha256(z.read(i)).hexdigest()
leia = hashlib.sha256(open(repo + "/installer/LEIA-ME.txt", "rb").read()).hexdigest()
if got.pop("LEIA-ME.txt", None) != leia: fail("LEIA-ME.txt do zip não é o do repositório")
if got != want:
    d = sorted(set(got.items()) ^ set(want.items()))
    fail("o zip não é o bundle atestado (%d diferença(s), primeira: %s)" % (len(d), d[0][0]))
PY
echo "sign-windows-release: o zip é exatamente o bundle atestado do commit $head7"

# --- sign SHA256SUMS (PIN + touch), verify what ssh-keygen wrote, publish next to the original only if the original is unchanged
cp -- "$snap/SHA256SUMS" "$work/SHA256SUMS"
ssh-keygen -Y sign -n "$NS" -f "$KEY" "$work/SHA256SUMS" || die "a assinatura falhou"
[[ -s $work/SHA256SUMS.sig ]] || die "ssh-keygen não gerou a assinatura"
ssh-keygen -Y verify -f "$SIGNERS" -I "$PRINCIPAL" -n "$NS" -s "$work/SHA256SUMS.sig" <"$snap/SHA256SUMS" >/dev/null 2>&1 || die "a assinatura não confere com $SIGNERS: a chave usada não é a registrada lá (nada foi publicado)"
cmp -s "$sums_o" "$snap/SHA256SUMS" || die "$sums_o mudou durante a assinatura: nada foi publicado"
for f in "$setup" "$zip"; do cmp -s "$src/$f" "$snap/$f" || die "$src/$f mudou durante a assinatura: nada foi publicado"; done
cp -- "$work/SHA256SUMS.sig" "$src/SHA256SUMS.sig.tmp" && mv -f -- "$src/SHA256SUMS.sig.tmp" "$src/SHA256SUMS.sig"
echo "sign-windows-release: $src/SHA256SUMS.sig"
echo "Publique o instalador, o zip, SHA256SUMS e SHA256SUMS.sig. Quem baixa confere com: README, \"Windows\"."
