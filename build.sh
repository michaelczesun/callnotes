#!/bin/bash
# build.sh — baut die zwei Apps:
#   calltap.app   -> ~/Applications (Recorder/Daemon, headless) — bewusst im Benutzer-
#                 ordner: die Mikrofon-/Systemaudio-TCC-Freigaben haengen daran, ein
#                 Umzug wuerde sie riskieren. Sichtbar bist du hier eh nie.
#   CallNotes.app -> /Applications (Menueleisten-App) — im normalen Programme-Ordner,
#                 damit sie ueber Spotlight/Finder auffindbar ist.
set -euo pipefail
cd "$(dirname "$0")"

USER_APPS="${CALLNOTES_USER_APPS:-$HOME/Applications}"
APPS="${CALLNOTES_APPS:-/Applications}"
mkdir -p "$USER_APPS"

# Nie unter einem laufenden Anruf austauschen: macOS erkennt den laufenden Recorder danach
# nicht mehr wieder, fragt alle Freigaben neu ab, und die Verarbeitung steht bis zum Klick.
busy() {
  [ "${CALLNOTES_FORCE:-0}" = "1" ] && return 1
  pgrep -f "calltap.app/Contents/MacOS/calltap watch" >/dev/null || return 1
  local out
  out=$(python3 -c 'import json,os,sys; print(os.path.expanduser(json.load(open(sys.argv[1])).get("outDir") or "~/CallNotes"))' \
    "${CALLNOTES_CONFIG:-$HOME/.config/callnotes/config.json}" 2>/dev/null) || return 1
  [ -e "$out/state/current-call.json" ] || [ -e "$out/state/mic-active.json" ] || [ -e "$out/state/processing.json" ]
}
stop_if_busy() {
  busy || return 0
  echo "CallNotes is recording or processing a call. Run this again afterwards (CALLNOTES_FORCE=1 overrides)."
  echo "CallNotes nimmt gerade auf oder verarbeitet einen Anruf. Danach nochmal starten."
  exit 1
}
stop_if_busy

# Mit eigenem Zertifikat (stable-signing.sh) bleibt CallNotes fuer macOS dasselbe Programm,
# die Freigaben ueberleben Updates. Ohne: ad hoc wie bisher.
SIGNING="${CALLNOTES_SIGNING:-$HOME/.config/callnotes/signing}"
sign() {   # sign <app> <kennung>
  if [ -f "$SIGNING/identity" ]; then
    security unlock-keychain -p "$(cat "$SIGNING/password")" "$SIGNING/callnotes.keychain-db"
    codesign --force --keychain "$SIGNING/callnotes.keychain-db" -s "$(cat "$SIGNING/identity")" --identifier "$2" "$1"
  else
    codesign --force -s - --identifier "$2" "$1"
  fi
}
NEW=$(mktemp -d); trap 'rm -rf "$NEW"' EXIT

# App-Icon bei Bedarf erzeugen
[ -f assets/AppIcon.icns ] || swift assets/make-assets.swift

# --- calltap.app ---------------------------------------------------------------
APP="$USER_APPS/calltap.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Alte Binary LOESCHEN statt ueberschreiben: macOS cached die Signatur pro Datei —
# ein in-place ueberschriebenes Binary wird beim naechsten Start mit
# "Code Signature Invalid" gekillt (Menueleisten-App waere nach Updates weg).
swiftc -O -parse-as-library calltap.swift RecordingApps.swift CallDetection.swift -o "$NEW/calltap" \
  -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Foundation
swiftc -O -parse-as-library SettingsApp.swift RecordingApps.swift AppText.swift -o "$NEW/CallNotes" \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework Foundation
stop_if_busy   # waehrend des Bauens kann ein Anruf begonnen haben
rm -f "$APP/Contents/MacOS/calltap"
cp "$NEW/calltap" "$APP/Contents/MacOS/calltap"
cp calltap-Info.plist "$APP/Contents/Info.plist"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null || true
sign "$APP" at.dasgeht.calltap
echo "OK: $APP"

# --- CallNotes.app (Menueleiste) -------------------------------------------------
APP2="$APPS/CallNotes.app"
mkdir -p "$APP2/Contents/MacOS" "$APP2/Contents/Resources"
rm -f "$APP2/Contents/MacOS/CallNotes"   # neue Datei = frische Signatur (s.o.)
cp "$NEW/CallNotes" "$APP2/Contents/MacOS/CallNotes"
cp CallNotes-Info.plist "$APP2/Contents/Info.plist"
cp assets/AppIcon.icns "$APP2/Contents/Resources/AppIcon.icns" 2>/dev/null || true
sign "$APP2" at.dasgeht.callnotes
echo "OK: $APP2"
[ -f "$SIGNING/identity" ] || echo "Tip: ./stable-signing.sh once, then macOS stops asking for all permissions after every update."

# Laufende Dienste gleich auf die neue Version bringen (install.sh macht das selbst).
if [ "${CALLNOTES_NO_RESTART:-0}" != "1" ]; then
  for label in at.dasgeht.callwatch at.dasgeht.callnotes-ui; do
    launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1 && launchctl kickstart -k "gui/$(id -u)/$label" || true
  done
fi
