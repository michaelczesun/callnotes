#!/bin/bash
# stable-signing.sh — eigenes Signatur-Zertifikat fuer CallNotes anlegen (einmalig, freiwillig).
#
# Ohne Zertifikat signiert build.sh "ad hoc": die Kennung der App ist dann der Hash der Datei,
# jedes Update ist fuer macOS ein fremdes Programm und alle Freigaben (Mikrofon, Systemaudio,
# Ordner, Notizen) werden neu abgefragt. Mit einem festen Zertifikat bleibt die Kennung gleich.
#
# Es entsteht ein selbst erstelltes Zertifikat in einem EIGENEN Schluesselbund unter
# ~/.config/callnotes/signing. Es verlaesst den Mac nicht, der Login-Schluesselbund bleibt
# unberuehrt, und es wird nirgends als vertrauenswuerdig eingetragen.
# Rueckgaengig: Ordner loeschen und build.sh neu laufen lassen.
set -euo pipefail
DIR="${CALLNOTES_SIGNING:-$HOME/.config/callnotes/signing}"
KC="$DIR/callnotes.keychain-db"
if [ -f "$DIR/identity" ]; then echo "Already set up / schon eingerichtet: $DIR"; exit 0; fi

umask 077
mkdir -p "$DIR"
before=$(security list-keychains -d user)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
/usr/bin/openssl rand -hex 24 > "$DIR/password"
PW=$(cat "$DIR/password")
cat > "$TMP/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = CallNotes Local Signing
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 7300 \
  -config "$TMP/cert.cnf" -keyout "$TMP/key.pem" -out "$TMP/cert.pem" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout "pass:$PW"
security create-keychain -p "$PW" "$KC"
security set-keychain-settings "$KC"            # nicht von selbst sperren
security unlock-keychain -p "$PW" "$KC"
security import "$TMP/id.p12" -k "$KC" -P "$PW" -T /usr/bin/codesign >/dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$PW" "$KC" >/dev/null
/usr/bin/openssl x509 -in "$TMP/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' > "$TMP/identity"

# Erst als eingerichtet markieren, wenn eine Probe-Signatur wirklich klappt.
cp /usr/bin/true "$TMP/probe"
codesign --force --keychain "$KC" -s "$(cat "$TMP/identity")" --identifier at.dasgeht.probe "$TMP/probe"
codesign --verify "$TMP/probe"
mv "$TMP/identity" "$DIR/identity"
[ "$before" = "$(security list-keychains -d user)" ] || echo "Note: keychain search list changed / Suchliste geaendert"
echo "OK: $DIR"
