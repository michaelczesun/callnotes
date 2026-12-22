#!/bin/bash
# install.sh — CallNotes / calltap komplett einrichten:
#   1. Abhaengigkeiten pruefen  2. Apps bauen  3. Config anlegen
#   4. launchd-Daemon installieren + starten  5. TCC-Freigaben ausloesen
set -euo pipefail
cd "$(dirname "$0")"
REPO="$(pwd)"
CFG_DIR="$HOME/.config/callnotes"
CFG="$CFG_DIR/config.json"
PLIST="$HOME/Library/LaunchAgents/at.dasgeht.callwatch.plist"
UID_NUM=$(id -u)

echo "== CallNotes install =="

# 1) Abhaengigkeiten
missing=()
command -v whisper-cli >/dev/null || missing+=("whisper-cpp (brew install whisper-cpp)")
command -v ffmpeg >/dev/null || missing+=("ffmpeg (brew install ffmpeg)")
command -v python3 >/dev/null || missing+=("python3")
command -v swiftc >/dev/null || missing+=("Xcode Command Line Tools (xcode-select --install)")
if [ ${#missing[@]} -gt 0 ]; then
  printf 'FEHLT:\n'; printf '  - %s\n' "${missing[@]}"; exit 1
fi

# 2) Bauen
CALLNOTES_NO_RESTART=1 bash build.sh
# Migration: alte Kopie im Benutzer-Programme-Ordner entfernen (CallNotes wohnt
# seit 1.2.x in /Applications — eine liegengebliebene alte App zeigt alte Bugs)
rm -rf "$HOME/Applications/CallNotes.app" 2>/dev/null || true

# 3) Config anlegen (bestehende bleibt unangetastet), postScript auf dieses Repo zeigen
# launchd-Logs liegen bewusst intern: zeigt ~/CallNotes auf eine externe Platte, startet
# launchd die Dienste sonst gar nicht (Exit 78).
mkdir -p "$HOME/Library/Logs/CallNotes" "$CFG_DIR" "$HOME/CallNotes/rec" "$HOME/CallNotes/log" "$HOME/CallNotes/audio" "$HOME/CallNotes/failed"
if [ ! -f "$CFG" ]; then
  cp config.example.json "$CFG"
  echo "Config angelegt: $CFG (Speicherorte aendern: CallNotes.app oder direkt editieren)"
fi
chmod 600 "$CFG" 2>/dev/null || true
python3 - "$CFG" "$REPO/process-call.sh" <<'PY'
import json, sys
cfg, post = sys.argv[1:3]
d = json.load(open(cfg))
d["postScript"] = post
d.pop("_hinweis", None)
json.dump(d, open(cfg, "w"), indent=2, ensure_ascii=False, sort_keys=True)
PY

# Whisper-Modell: fehlt es, direkt laden — OHNE Modell nimmt CallNotes zwar auf,
# aber die Verarbeitung scheitert danach still (haeufigster Erstnutzer-Stolperstein).
MODEL=$(python3 -c "import json,os;print(os.path.expanduser(json.load(open('$CFG')).get('whisperModel','')))")
if [ -n "$MODEL" ] && [ ! -f "$MODEL" ]; then
  MODELNAME=$(basename "$MODEL")
  echo "Lade Whisper-Modell '$MODELNAME' (~550 MB, einmalig) — das dauert ein paar Minuten …"
  mkdir -p "$(dirname "$MODEL")"
  DL_OK=0
  for i in 1 2 3 4 5; do
    if curl -L -C - -f -o "$MODEL" \
      "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODELNAME"; then DL_OK=1; break; fi
    echo "  Download unterbrochen — neuer Versuch ($i/5) …"; sleep 2
  done
  # Erfolg am curl-Exit festmachen, NICHT nur an [ -f ] — sonst gilt eine
  # liegengebliebene Teildatei faelschlich als fertiges Modell.
  if [ "$DL_OK" = 1 ] && [ -f "$MODEL" ]; then
    echo "Whisper-Modell bereit: $MODEL"
  else
    rm -f "$MODEL"  # Teildatei entfernen, damit der naechste Lauf sauber neu laedt
    echo "WARNUNG: Whisper-Modell-Download fehlgeschlagen. Ohne Modell scheitert die Verarbeitung!"
    echo "  Manuell nachholen: curl -L -o \"$MODEL\" \\"
    echo "    \"https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODELNAME\""
    echo "  (Auf 8-GB-Macs reicht auch ggml-small.bin — dann in den Einstellungen den Modellpfad anpassen.)"
  fi
fi

# 4) Sprecher-Diarisierung (mehrere Teilnehmer erkennen): venv + Modelle
VENV="$HOME/.local/share/callnotes/venv"
DIAMODELS="$HOME/.local/share/callnotes/models"
if [ ! -x "$VENV/bin/python3" ]; then
  echo "Richte Diarisierungs-Umgebung ein (sherpa-onnx) …"
  /usr/bin/python3 -m venv "$VENV" && "$VENV/bin/pip" install -q --upgrade pip && "$VENV/bin/pip" install -q sherpa-onnx numpy \
    || echo "WARNUNG: venv/sherpa-onnx fehlgeschlagen — Diarisierung deaktiviert (1:1-Anrufe gehen trotzdem)."
fi
mkdir -p "$DIAMODELS"
# Sprachpausen-Erkennung (silero VAD, ~0,6 MB): Parakeet dekodiert damit stueckweise
# (sonst Speicher voll bei langen Calls), die Sprecher-Erkennung nutzt dieselben Abschnitte.
if [ ! -f "$DIAMODELS/silero_vad.onnx" ]; then
  echo "Lade Sprachpausen-Modell (~1 MB) …"
  for i in 1 2 3 4 5; do
    curl -sL -f -o "$DIAMODELS/silero_vad.onnx" \
      "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx" && break
    rm -f "$DIAMODELS/silero_vad.onnx"; sleep 2
  done
  [ -f "$DIAMODELS/silero_vad.onnx" ] || echo "WARNUNG: VAD-Download fehlgeschlagen (Fallback: Energie-Schaetzung)."
fi
if [ ! -f "$DIAMODELS/3dspeaker_speech_eres2net_sv_en_voxceleb_16k.onnx" ]; then
  echo "Lade Sprecher-Embedding-Modell (~26 MB) …"
  for i in 1 2 3 4 5; do
    curl -sL -C - -f -o "$DIAMODELS/3dspeaker_speech_eres2net_sv_en_voxceleb_16k.onnx" \
      "https://github.com/k2-fsa/sherpa-onnx/releases/download/speaker-recongition-models/3dspeaker_speech_eres2net_sv_en_voxceleb_16k.onnx" && break
    sleep 2
  done
  [ -f "$DIAMODELS/3dspeaker_speech_eres2net_sv_en_voxceleb_16k.onnx" ] || echo "WARNUNG: Embedding-Download fehlgeschlagen."
fi

# Optional: Parakeet TDT v3 (~700 MB) — schnellste lokale Transkription, 25 EU-Sprachen
if [ "${1:-}" = "--with-parakeet" ] && [ ! -d "$DIAMODELS/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8" ]; then
  echo "Lade Parakeet TDT v3 (~700 MB) …"
  for i in 1 2 3 4 5 6; do
    curl -sL -C - -o "$DIAMODELS/parakeet.tar.bz2" \
      "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v3-int8.tar.bz2" && break
    sleep 2
  done
  tar xjf "$DIAMODELS/parakeet.tar.bz2" -C "$DIAMODELS" && rm -f "$DIAMODELS/parakeet.tar.bz2" \
    && echo "Parakeet bereit — in den Einstellungen 'Parakeet' als Transkription waehlen." \
    || echo "WARNUNG: Parakeet-Download fehlgeschlagen."
fi

# 5) launchd: Recorder-Daemon + Menueleisten-App
# bootout braucht einen Moment; bootstrap direkt danach liefert sonst "Input/output error"
sed "s|__HOME__|$HOME|g" launchd.plist.template > "$PLIST"
launchctl bootout "gui/$UID_NUM/at.dasgeht.callwatch" 2>/dev/null || true
sleep 2
launchctl bootstrap "gui/$UID_NUM" "$PLIST" 2>/dev/null \
  || { sleep 3; launchctl bootstrap "gui/$UID_NUM" "$PLIST" || true; }

UI_PLIST="$HOME/Library/LaunchAgents/at.dasgeht.callnotes-ui.plist"
sed "s|__HOME__|$HOME|g" launchd-ui.plist.template > "$UI_PLIST"
launchctl bootout "gui/$UID_NUM/at.dasgeht.callnotes-ui" 2>/dev/null || true
pkill -f "CallNotes.app/Contents/MacOS/CallNotes" 2>/dev/null || true
sleep 2
launchctl bootstrap "gui/$UID_NUM" "$UI_PLIST" 2>/dev/null \
  || { sleep 3; launchctl bootstrap "gui/$UID_NUM" "$UI_PLIST" || true; }

sleep 2
if launchctl print "gui/$UID_NUM/at.dasgeht.callwatch" 2>/dev/null | grep -q 'state = running'; then
  echo "Daemon laeuft (at.dasgeht.callwatch). Log: ~/Library/Logs/CallNotes/callwatch.log"
else
  echo "WARNUNG: Daemon nicht im Zustand 'running' — Log pruefen: ~/Library/Logs/CallNotes/callwatch.log"
fi
echo "Menueleisten-App gestartet (Telefon-Symbol oben rechts)."

echo
echo "WICHTIG: Beim ersten Start fragt macOS nach Freigaben fuer 'calltap'"
echo "(Mikrofon + Systemaudio-Aufnahme) — beide erlauben. Falls kein Dialog kam:"
echo "Systemeinstellungen > Datenschutz & Sicherheit > Mikrofon bzw."
echo "'Bildschirm- & Systemaudioaufnahme' > calltap aktivieren."
echo
echo "Einstellungen (Speicherorte, externe Platte): /Applications/CallNotes.app"
echo "Fertig."
