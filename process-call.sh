#!/bin/bash
# process-call.sh v2.0.0 — verarbeitet eine calltap-Anrufaufnahme vollautomatisch:
#   2 Spuren (mic.caf/system.caf) -> whisper.cpp -> Dialog-Transkript mit Sprechern
#   -> Claude-Zusammenfassung (optional) -> Notiz -> m4a-Archiv -> Spiegel-Kopie -> Push.
# Wird vom calltap-watch-Daemon aufgerufen; manuell: process-call.sh <rec-dir>
# Konfiguration: ~/.config/callnotes/config.json (Override: CALLNOTES_CONFIG)
set -uo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin"

# Im Hintergrund rechnen: taskpolicy -b (CPU und Platte gedrosselt, PRIO_DARWIN_BG) +
# nice. Transkription und Sprecher-Erkennung weichen jeder Arbeit am Mac aus, statt ihn
# minutenlang zaeh zu machen. (Bis 1.6.0 nur QoS "utility": auf 8-GB-Macs zu spuerbar.)
if [ -z "${CALLNOTES_QOS:-}" ] && command -v taskpolicy >/dev/null 2>&1; then
  export CALLNOTES_QOS=1
  exec taskpolicy -b nice -n 10 /bin/bash "$0" "$@"
fi

REC="${1:?Nutzung: process-call.sh <aufnahme-verzeichnis>}"
REC="${REC%/}"
CFG="${CALLNOTES_CONFIG:-$HOME/.config/callnotes/config.json}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

[ -f "$CFG" ] || { echo "FEHLER: Config fehlt: $CFG (install.sh ausfuehren)"; exit 1; }

# --- Config laden -------------------------------------------------------------
eval "$(python3 - "$CFG" <<'PY'
import json, os, shlex, sys
d = json.load(open(sys.argv[1]))
def p(k, v): print(f"{k}={shlex.quote(v)}")
def path(key, dflt=""): return os.path.expanduser(d.get(key) or dflt)
p("BASE", path("outDir", "~/CallNotes"))
p("NOTES_DIR", path("notesDir", "~/CallNotes/notes"))
p("AUDIO_DIR", path("audioDir", "~/CallNotes/audio"))
p("MIRROR_DIR", path("mirrorDir"))
p("MODEL_CFG", path("whisperModel"))
p("CLAUDE_CFG", path("claudeBin"))
p("NTFY_URL", d.get("ntfyUrl") or "")
p("LANG_CFG", d.get("language") or "de")
p("SELF_LABEL", d.get("speakerSelf") or "")
p("PEER_LABEL", d.get("speakerPeer") or "")
p("CONTEXT", d.get("context") or "")
p("MOC_ON", "1" if d.get("notesMoc", True) else "0")
p("DIARIZE", "1" if d.get("diarize", True) else "0")
# 0.6 war bis 1.4.0 der Default der alten pyannote-Erkennung (andere Bedeutung) -> wie "nicht gesetzt"
_thr = d.get("diarizeThreshold")
p("DIA_THRESHOLD", str(0.4 if (not _thr or _thr == 0.6) else _thr))
p("VENV_PY", path("venvPython", "~/.local/share/callnotes/venv/bin/python3"))
p("TRANSCRIBER", d.get("transcriber") or "local")
p("GROQ_KEY_CFG", d.get("groqApiKey") or "")
p("SUMMARIZER", d.get("summarizer") or "claude")
p("SUM_URL", (d.get("summarizerUrl") or "").rstrip("/"))
p("SUM_MODEL", d.get("summarizerModel") or "")
p("SUM_KEY", d.get("summarizerApiKey") or "")
p("SECTIONS", ",".join(d.get("noteSections") or ["kurzfassung", "besprochen", "todos"]))
dest = d.get("destinations") or {}
p("DEST_NOTES", "1" if dest.get("appleNotes") else "0")
p("DEST_NC", "1" if dest.get("nextcloud") else "0")
p("DEST_NOTION", "1" if dest.get("notion") else "0")
p("NC_URL_CFG", d.get("nextcloudUrl") or "")
p("NC_USER_CFG", d.get("nextcloudUser") or "")
p("NC_PASS_CFG", d.get("nextcloudAppPass") or "")
p("NOTION_TOKEN", d.get("notionToken") or "")
p("NOTION_PARENT", d.get("notionParent") or "")
PY
)"

MODEL="${WHISPER_MODEL:-$MODEL_CFG}"
CLAUDE_BIN="${CLAUDE_BIN:-${CLAUDE_CFG:-$HOME/.local/bin/claude}}"
command -v "$CLAUDE_BIN" >/dev/null 2>&1 || CLAUDE_BIN="$(command -v claude || true)"
MERGE="$SCRIPT_DIR/merge-transcript.py"
MOC="$NOTES_DIR/anrufe-moc.md"
SECRETS="$HOME/.config/callnotes/secrets.env"
[ -f "$SECRETS" ] || SECRETS="$HOME/.config/dasgeht/secrets.env"

# Sprach-Weiche: Notiz-Skelett, Sprecher-Labels und Status-Phasen folgen der
# Transkriptions-Sprache (language). App-Status und Push folgen separat uiLanguage.
if [ "$LANG_CFG" = "de" ]; then
  [ -n "$SELF_LABEL" ] || SELF_LABEL="Ich"
  [ -n "$PEER_LABEL" ] || PEER_LABEL="Gesprächspartner"
  SPEAKER_PREFIX="Sprecher"
  T_TRANSCRIPT="Transkript"; T_CALL="Telefonat"
  T_AUDIO_NOTE="Audio-Archiv"; T_LEFT="links"; T_RIGHT="rechts"
else
  [ -n "$SELF_LABEL" ] || SELF_LABEL="Me"
  [ -n "$PEER_LABEL" ] || PEER_LABEL="Caller"
  SPEAKER_PREFIX="Speaker"
  T_TRANSCRIPT="Transcript"; T_CALL="Call"
  T_AUDIO_NOTE="Audio archive"; T_LEFT="left"; T_RIGHT="right"
fi

# UI messages are independent of the spoken-language / note settings.
UI_STRINGS=$(python3 "$SCRIPT_DIR/callnotes-ui.py" --config "$CFG" shell-strings) || exit 1
eval "$UI_STRINGS"

# Groq-Key: Config zuerst, sonst Tresor (secrets.env)
GROQ_KEY="$GROQ_KEY_CFG"
if [ -z "$GROQ_KEY" ] && [ -f "$SECRETS" ]; then
  GROQ_KEY=$(grep -m1 -E '^(GROQ_API_KEY|FABLE_GROQ_KEY)=' "$SECRETS" | cut -d= -f2- || true)
fi

say() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
ntfy() { [ -n "$NTFY_URL" ] && curl -s -m 10 -d "$1" -H "Title: ${2:-CallNotes}" "$NTFY_URL" >/dev/null 2>&1 || true; }

# Resolve language again at notification time, including a mid-processing UI change.
notify_ui() {
  local NOTIFY_TITLE="" NOTIFY_BODY="" values
  values=$(python3 "$SCRIPT_DIR/callnotes-ui.py" --config "$CFG" notify "$@") || return 1
  eval "$values"
  ntfy "$NOTIFY_BODY" "$NOTIFY_TITLE"
}

# Verarbeitungs-Status fuer die Menueleisten-App
STATE_DIR="$BASE/state"
phase() {
  mkdir -p "$STATE_DIR"
  printf '{"stamp": "%s", "phase": "%s"}\n' "${STAMP:-}" "$1" > "$STATE_DIR/processing.json" 2>/dev/null || true
}
phase_done() { rm -f "$STATE_DIR/processing.json"; }

seconds() { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1" 2>/dev/null | cut -d. -f1 | grep -E '^[0-9]+$' || echo 0; }

# Stereo-m4a ins Archiv (L = selbst, R = Gegenseite); $1 = Zieldatei. Die kuerzere Spur wird
# mit Stille aufgefuellt (join endet sonst mit ihr, der Rest waere weg). Erfolg nur, wenn die
# Datei vollstaendig ist: danach werden die Rohdaten geloescht.
archive_m4a() {
  local a="$REC/mic.caf" b="$REC/system.caf" part="$1.part.m4a" da=0 db=0 want got rc
  mkdir -p "$(dirname "$1")" || return 1
  [ -s "$a" ] && da=$(seconds "$a")
  [ -s "$b" ] && db=$(seconds "$b")
  want=$(( da > db ? da : db ))
  [ "$CALL_SEC" -gt 0 ] && [ "$CALL_SEC" -lt "$want" ] && want=$CALL_SEC
  [ "$want" -gt 0 ] || return 1
  if [ "$da" -gt 0 ] && [ "$db" -gt 0 ]; then
    ffmpeg -hide_banner -loglevel error -y -i "$a" -i "$b" \
      -filter_complex "[0:a]aresample=48000,pan=mono|c0=c0,apad[l];[1:a]aresample=48000,pan=mono|c0=c0,apad[r];[l][r]join=inputs=2:channel_layout=stereo[a]" \
      -map "[a]" -t "$want" -c:a aac -b:a 96k "$part" 2>/dev/null
  else
    [ "$da" -gt 0 ] || a="$b"
    ffmpeg -hide_banner -loglevel error -y -i "$a" -t "$want" -ar 48000 -c:a aac -b:a 96k "$part" 2>/dev/null
  fi
  rc=$?
  got=$(seconds "$part")
  if [ $rc -eq 0 ] && [ "$got" -ge $(( want - 2 )) ] && mv -f "$part" "$1"; then return 0; fi
  say "  Audio-Archiv unvollstaendig (${got}s von ${want}s, Code $rc)"
  rm -f "$part"
  return 1
}

fail() {
  say "FEHLER: $1"
  phase_done
  mkdir -p "$BASE/failed"
  # Grund mit der Aufnahme mitwandern lassen, damit die App ihn zeigen kann
  [ -d "$REC" ] && printf '%s\n' "$1" > "$REC/fail-reason.txt" 2>/dev/null
  case "$REC" in "$BASE/failed/"*) : ;; *) [ -d "$REC" ] && mv "$REC" "$BASE/failed/" 2>/dev/null ;; esac
  notify_ui failed "$1" "$BASE/failed/$(basename "$REC")"
  exit 1
}

if [ ! -d "$REC" ]; then
  # Nach dem Warten an der Sperre: ein anderer Lauf hat dieselbe Aufnahme schon verarbeitet.
  [ -n "${CALLNOTES_LOCKED:-}" ] && { say "Schon erledigt: $(basename "$REC")"; exit 0; }
  say "FEHLER: Verzeichnis fehlt: $REC"; exit 1
fi
if [ "$TRANSCRIBER" = "local" ]; then
  [ -n "$MODEL" ] && [ -f "$MODEL" ] || fail "$(python3 "$SCRIPT_DIR/callnotes-ui.py" --language "$UI_LANGUAGE" failure model "$MODEL")"
fi

# Nur eine Verarbeitung gleichzeitig (Sprachmodell braucht ~1 GB). Echte Dateisperre: der
# Kernel gibt sie auch nach Absturz oder Neustart frei. Der fruehere Ordner mit PID-Datei
# konnte ewig haengen (PID neu vergeben) oder doppelt laufen (PID noch nicht geschrieben).
if [ -z "${CALLNOTES_LOCKED:-}" ]; then
  export CALLNOTES_LOCKED=1
  exec /usr/bin/lockf -k "$BASE/.process.lockfile" /bin/bash "$0" "$@"
fi
say "Verarbeite $REC"

# --- Meta lesen ---------------------------------------------------------------
META="$REC/meta.json"
APP="unbekannt"; DUR=0
CALL_SEC=0  # > 0: hier war das Gespraech zu Ende, danach nur Nachlauf des Recorders
if [ -f "$META" ]; then
  APP=$(python3 -c "import json;print(json.load(open('$META')).get('appName','unbekannt'))" 2>/dev/null || echo unbekannt)
  DUR=$(python3 -c "import json;print(int(json.load(open('$META')).get('durationSec',0)))" 2>/dev/null || echo 0)
  CALL_SEC=$(python3 -c "import json;print(int(json.load(open('$META')).get('callSec',0)))" 2>/dev/null || echo 0)
fi
# yyyy-MM-dd_HHmmss (neue Aufnahmen) bzw. yyyy-MM-dd_HHmm (alte) — beides matchen
STAMP="$(basename "$REC" | grep -oE '^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4,6}' || basename "$REC" | cut -c1-15)"
DATE_PART="${STAMP:0:10}"
TIME_PART="${STAMP:11:4}"
[ ${#DATE_PART} -eq 10 ] || DATE_PART=$(date +%Y-%m-%d)
[ ${#TIME_PART} -eq 4 ] || TIME_PART=$(date +%H%M)
TIME_NICE="${TIME_PART:0:2}:${TIME_PART:2:2}"
DUR_MIN=$(( (DUR + 59) / 60 ))
TRIM=""; [ "$CALL_SEC" -gt 0 ] && TRIM="-t $CALL_SEC"

# Notiz steht schon, nur das Audio kam beim letzten Mal nicht ins Archiv (z. B. Platte nicht
# angesteckt)? Dann bloss das nachholen, keine zweite Notiz.
if [ -s "$REC/note.txt" ]; then
  if archive_m4a "$AUDIO_DIR/${STAMP}_${APP}.m4a"; then
    rm -rf "$REC"
    say "FERTIG: Audio nachtraeglich archiviert"
    phase_done
    exit 0
  fi
  fail "$T_FAIL_ARCHIVE"
fi

# --- Spuren -> 16kHz-WAV -> Whisper-JSON ---------------------------------------
transcribe() { # $1=caf $2=outbase(label) $3=wav behalten (optional "keep")
  local caf="$REC/$1" wav="$REC/$2.16k.wav"
  [ -s "$caf" ] || { say "  Spur $1 fehlt/leer — uebersprungen"; return 1; }
  # shellcheck disable=SC2086 -- TRIM ist absichtlich ungequotet ("" oder "-t N")
  ffmpeg -hide_banner -loglevel error -y -i "$caf" $TRIM -ar 16000 -ac 1 -c:a pcm_s16le "$wav" || return 1
  # Praktisch stumme Spur nicht transkribieren (Whisper halluziniert sonst)
  local vol
  vol=$(ffmpeg -i "$wav" -af volumedetect -f null - 2>&1 | grep -o 'max_volume: [-0-9.]*' | grep -o '[-0-9.]*' || echo -99)
  if python3 -c "import sys;sys.exit(0 if float('$vol' or -99) < -50 else 1)" 2>/dev/null; then
    say "  Spur $1 ist stumm (max ${vol}dB) — uebersprungen"
    rm -f "$wav"; return 1
  fi
  # Parakeet TDT v3 (lokal via sherpa-onnx, sehr schnell, 25 EU-Sprachen) — Fallback whisper
  if [ "$TRANSCRIBER" = "parakeet" ] && [ -x "$VENV_PY" ]; then
    "$VENV_PY" "$SCRIPT_DIR/transcribe_parakeet.py" "$wav" "$REC/$2.json" 2>>"$REC/parakeet.log"
    local prc=$?
    if [ $prc -ne 0 ]; then
      rm -f "$REC/$2.json"
      # Ehrlicher Grund statt pauschal "Modell fehlt": 137 = vom System gekillt (Speicher)
      case $prc in
        137) say "  Parakeet vom System abgebrochen (Speicher voll) — Fallback whisper" ;;
        *) if grep -q "Parakeet-Modell" "$REC/parakeet.log" 2>/dev/null; then
             say "  Parakeet-Modell fehlt (./install.sh --with-parakeet) — Fallback whisper"
           else
             say "  Parakeet fehlgeschlagen (Code $prc, Details parakeet.log) — Fallback whisper"
           fi ;;
      esac
    else
      tail -1 "$REC/parakeet.log" 2>/dev/null | sed 's/^/  Parakeet: /'
    fi
  fi
  # Groq-Cloud-Whisper (optional, schneller bei langen Calls) — Fallback lokal
  if [ "$TRANSCRIBER" = "groq" ] && [ -n "$GROQ_KEY" ]; then
    if curl -s -m 180 -f "https://api.groq.com/openai/v1/audio/transcriptions" \
        -H "Authorization: Bearer $GROQ_KEY" \
        -F "model=whisper-large-v3-turbo" -F "language=$LANG_CFG" -F "temperature=0" \
        -F "response_format=verbose_json" -F "file=@$wav" -o "$REC/$2.groq.json" 2>>"$REC/groq.log"; then
      python3 - "$REC/$2.groq.json" "$REC/$2.json" <<'PY'
import json, sys
src, dst = sys.argv[1:3]
d = json.load(open(src))
segs = [{"offsets": {"from": int(s["start"] * 1000), "to": int(s["end"] * 1000)},
         "text": s.get("text", "")} for s in d.get("segments", [])]
json.dump({"transcription": segs}, open(dst, "w"), ensure_ascii=False)
PY
      rm -f "$REC/$2.groq.json"
    else
      say "  Groq nicht erreichbar — lokal (whisper.cpp)"
    fi
  fi
  [ -s "$REC/$2.json" ] || whisper-cli -m "$MODEL" -l "$LANG_CFG" -np -oj -of "$REC/$2" -f "$wav" >/dev/null 2>&1
  [ "$3" = "keep" ] || rm -f "$wav"
  [ -s "$REC/$2.json" ]
}

# Speicher kritisch (Mac lagert schon massiv aus)? Dann nicht noch ~1 GB fuer das
# Sprachmodell dazuholen, sondern warten (max. 20 Min., danach trotzdem).
WAITED=0
while [ "$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 1)" -ge 4 ] && [ $WAITED -lt 40 ]; do
  [ $WAITED -eq 0 ] && say "Speicher knapp — Verarbeitung wartet, bis der Mac wieder Luft hat …"
  sleep 30; WAITED=$((WAITED + 1))
done

phase "$T_PH_TRANS"
say "Transkribiere ($TRANSCRIBER, $LANG_CFG) …"
transcribe mic.caf mic ""; MIC_OK=$?
transcribe system.caf system keep; SYS_OK=$?
[ $MIC_OK -ne 0 ] && [ $SYS_OK -ne 0 ] && fail "$T_FAIL_TRACKS"

# --- Sprecher-Diarisierung der Gegenseite (mehrere Teilnehmer?) ------------------
DIA_JSON="$REC/diarization.json"
N_SPEAKERS=1
if [ "$DIARIZE" = "1" ] && [ $SYS_OK -eq 0 ] && [ -x "$VENV_PY" ] && [ -s "$REC/system.16k.wav" ]; then
  phase "$T_PH_DIA"
  say "Sprecher-Erkennung (Stimm-Fingerabdruck je Abschnitt) …"
  "$VENV_PY" "$SCRIPT_DIR/diarize.py" "$REC/system.16k.wav" "$DIA_THRESHOLD" > "$DIA_JSON" 2>>"$REC/diarize.log" || rm -f "$DIA_JSON"
  if [ -s "$DIA_JSON" ]; then
    N_SPEAKERS=$(python3 -c "import json;print(json.load(open('$DIA_JSON')).get('speakers',1))" 2>/dev/null || echo 1)
    say "  Gegenseite: $N_SPEAKERS Sprecher erkannt"
  fi
fi
rm -f "$REC/system.16k.wav"

# --- Dialog mergen --------------------------------------------------------------
DIALOG="$REC/dialog.md"
if [ "$N_SPEAKERS" -gt 1 ]; then
  python3 "$MERGE" "$REC/mic.json" "$REC/system.json" "$SELF_LABEL" "$PEER_LABEL" "$DIA_JSON" "$SPEAKER_PREFIX" > "$DIALOG" 2>/dev/null
else
  python3 "$MERGE" "$REC/mic.json" "$REC/system.json" "$SELF_LABEL" "$PEER_LABEL" > "$DIALOG" 2>/dev/null
fi
[ -s "$DIALOG" ] || fail "$T_FAIL_MERGE"
WORDS=$(wc -w < "$DIALOG" | tr -d ' ')
say "Transkript: $WORDS Woerter"

# (Fast) nichts gesprochen, z. B. ein Test oder ein Tab, der nur das Mikro offen hielt:
# keine Notiz, kein Apple-Notes-Eintrag, kein Push. Das Audio kommt trotzdem ins Archiv,
# damit nichts verloren geht. Wer im Popup "Ja" gedrueckt hat, bekommt ab dem ersten Wort
# eine Notiz. (dialog.md zaehlt Zeitstempel und Namen mit, deshalb hier die Woerter selbst.)
MIN_WORDS=10; [ -f "$REC/confirmed" ] && MIN_WORDS=1
SPOKEN=$(python3 -c "
import json, re, sys
n = 0
for f in sys.argv[1:]:
    try:
        n += sum(len(re.findall(r'\w+', s.get('text', ''))) for s in json.load(open(f)).get('transcription', []))
    except (OSError, ValueError):
        pass
print(n)
" "$REC/mic.json" "$REC/system.json" 2>/dev/null || echo 1)
if [ "${SPOKEN:-1}" -lt "$MIN_WORDS" ]; then
  ARCHIV="$AUDIO_DIR/${STAMP}_${APP}.m4a"
  if archive_m4a "$ARCHIV"; then
    rm -rf "$REC"
    say "Kaum Sprache ($SPOKEN Woerter) — keine Notiz, Audio im Archiv: $ARCHIV"
  else
    say "Kaum Sprache ($SPOKEN Woerter) — keine Notiz, Rohaufnahme bleibt in $REC"
  fi
  phase_done
  exit 0
fi

# Teilnehmer-Namen, die waehrend des Calls im Popup eingetragen wurden
PARTICIPANTS=""
if [ -f "$REC/participants.json" ]; then
  PARTICIPANTS=$(python3 -c "import json;print(', '.join(json.load(open('$REC/participants.json')).get('names',[])))" 2>/dev/null || echo "")
fi

# --- KI-Zusammenfassung (Claude Code, OpenAI-kompatible API oder aus) --------------
SUMMARY="$REC/summary.md"

# Jede OpenAI-kompatible Chat-API: OpenAI, Groq, OpenRouter, Ollama (lokal), …
# Lange Gespraeche werden bei Bedarf in Teilen zusammengefasst (siehe summarize_api.py).
summarize_openai() {
  CALLNOTES_API_KEY="$SUM_KEY" python3 "$SCRIPT_DIR/summarize_api.py" "$REC/prompt.txt" "$SUM_URL" "$SUM_MODEL" \
    > "$SUMMARY" 2>"$REC/summarizer.log" && return 0
  say "  $SUM_MODEL: $(tail -1 "$REC/summarizer.log" 2>/dev/null | cut -c1-220)"
  return 1
}

# Ein Claude-Lauf. $1 = Token aus `claude setup-token` (leer = normales Login).
run_claude() {
  (
    if [ -n "$1" ]; then
      export CLAUDE_CODE_OAUTH_TOKEN="$1"
      unset ANTHROPIC_API_KEY   # sonst liefe es ueber API-Guthaben statt ueber das Abo
    fi
    exec "$CLAUDE_BIN" -p --model sonnet < "$REC/prompt.txt" > "$SUMMARY" 2>>"$REC/claude.log"
  ) &
  local pid=$! w=0
  while kill -0 $pid 2>/dev/null && [ $w -lt 300 ]; do sleep 1; w=$((w+1)); done
  kill -0 $pid 2>/dev/null && { kill -9 $pid 2>/dev/null; say "  Claude-Timeout (300s)"; }
  wait $pid 2>/dev/null && grep -q '^#' "$SUMMARY"
}

# Auth-Fehler von `claude -p` landen auf stdout (also in $SUMMARY), nicht nur im claude.log.
claude_auth_failed() {
  grep -qi "authenticate\|OAuth\|session expired\|not logged in\|log in" "$REC/claude.log" "$SUMMARY" 2>/dev/null
}

# Das normale Login haelt nur rund einen Monat, der Token ein Jahr. Deshalb zuerst der Token,
# und nur wenn der abgelehnt wird, das Login.
ask_claude() {
  local token="${CLAUDE_CODE_OAUTH_TOKEN:-}"
  if [ -z "$token" ] && [ -f "$SECRETS" ]; then
    token=$(grep -m1 -E '^(export )?CLAUDE_CODE_OAUTH_TOKEN=' "$SECRETS" | cut -d= -f2- | tr -d "\"' \r" || true)
  fi
  if [ -n "$token" ]; then
    run_claude "$token" && return 0
    claude_auth_failed || return 1
    say "  Claude-Token abgelehnt — versuche das normale Login (neuer Token: claude setup-token)"
    unset CLAUDE_CODE_OAUTH_TOKEN
    : > "$REC/claude.log"
  fi
  run_claude ""
}

make_summary() {
  [ "$SUMMARIZER" = "off" ] && return 1
  if [ "$SUMMARIZER" = "openai" ]; then
    [ -n "$SUM_URL" ] && [ -n "$SUM_MODEL" ] || { say "  KI-Zusammenfassung: URL/Modell fehlen (Einstellungen)"; return 1; }
  else
    [ -n "$CLAUDE_BIN" ] && command -v "$CLAUDE_BIN" >/dev/null 2>&1 || return 1
  fi
  local extra=""
  local structure=""
  if [ "$LANG_CFG" = "de" ]; then
    if [ "$N_SPEAKERS" -gt 1 ]; then
      extra="Auf der Gegenseite wurden $N_SPEAKERS verschiedene Stimmen erkannt (\"$SPEAKER_PREFIX 1..$N_SPEAKERS\", nummeriert nach erster Wortmeldung)."
      [ -n "$PARTICIPANTS" ] && extra="$extra Laut $SELF_LABEL waren dabei: $PARTICIPANTS."
      extra="$extra Haenge ANS ENDE deiner Antwort eine einzelne Zeile an: ZUORDNUNG: $SPEAKER_PREFIX 1=<Name oder ?>; $SPEAKER_PREFIX 2=<Name oder ?>; ... — nutze Namen NUR wenn sie sich klar aus Anreden/Selbstvorstellungen im Transkript ergeben, sonst ?."
    elif [ -n "$PARTICIPANTS" ]; then
      extra="Gespraechspartner laut $SELF_LABEL: $PARTICIPANTS."
    fi
    case ",$SECTIONS," in *,kurzfassung,*) structure="$structure
## Kurzfassung
2-4 Saetze: mit wem (falls erkennbar), worum ging es, Ergebnis.
";; esac
    case ",$SECTIONS," in *,besprochen,*) structure="$structure
## Besprochen
- die wesentlichen Punkte, kompakt
";; esac
    case ",$SECTIONS," in *,todos,*) structure="$structure
## Zusagen & To-dos
- [ ] (selbst) was $SELF_LABEL zugesagt hat / tun muss
- [ ] (gegenseite) was der andere zugesagt hat
(nur echte Zusagen; wenn keine: \"- keine\")

## Offene Punkte
- was unklar blieb oder Follow-up braucht (wenn nichts: \"- keine\")
";; esac
    case ",$SECTIONS," in *,followup,*) structure="$structure
## Follow-up-Mail (Entwurf)
Kurzer, freundlicher Mail-Entwurf an die Gegenseite: Dank, Vereinbartes, naechste Schritte. Kein Betreff-Gedoens, direkt der Text.
";; esac
    {
      cat <<PROMPT
Du bekommst das Transkript eines Telefonats. "$SELF_LABEL" = die Person, deren Notiz das ist;
"$PEER_LABEL" bzw. "$SPEAKER_PREFIX N" = die Personen am anderen Ende.${CONTEXT:+ Kontext: $CONTEXT}
$extra
Whisper-Fehler (Namen, Zahlen, Fachbegriffe) im Kontext still korrigieren; akustisch
Unklares als [unklar] markieren, NIE raten.

Antworte NUR mit Markdown in exakt dieser Struktur (keine Vorrede, kein Codeblock):

# Telefonat <Name der Gegenseite oder Thema> — $TITLE_DATE
$structure
Halte dich strikt ans Transkript, erfinde nichts dazu.

--- TRANSKRIPT ---
PROMPT
      cat "$DIALOG"
    } > "$REC/prompt.txt"
  else
    if [ "$N_SPEAKERS" -gt 1 ]; then
      extra="$N_SPEAKERS distinct voices were detected on the far end (\"$SPEAKER_PREFIX 1..$N_SPEAKERS\", numbered by first utterance)."
      [ -n "$PARTICIPANTS" ] && extra="$extra According to $SELF_LABEL the participants were: $PARTICIPANTS."
      extra="$extra Append ONE single line at the END of your answer: MAPPING: $SPEAKER_PREFIX 1=<name or ?>; $SPEAKER_PREFIX 2=<name or ?>; ... — use a name ONLY when it clearly follows from greetings/self-introductions in the transcript, otherwise ?."
    elif [ -n "$PARTICIPANTS" ]; then
      extra="Participants according to $SELF_LABEL: $PARTICIPANTS."
    fi
    case ",$SECTIONS," in *,kurzfassung,*) structure="$structure
## Summary
2-4 sentences: who (if identifiable), what it was about, outcome.
";; esac
    case ",$SECTIONS," in *,besprochen,*) structure="$structure
## Discussed
- the key points, concise
";; esac
    case ",$SECTIONS," in *,todos,*) structure="$structure
## Commitments & to-dos
- [ ] (self) what $SELF_LABEL committed to / must do
- [ ] (other side) what the other party committed to
(only real commitments; if none: \"- none\")

## Open items
- anything unclear or needing follow-up (if nothing: \"- none\")
";; esac
    case ",$SECTIONS," in *,followup,*) structure="$structure
## Follow-up email (draft)
Short, friendly draft to the other party: thanks, what was agreed, next steps. No subject line, just the body.
";; esac
    {
      cat <<PROMPT
You are given the transcript of a phone call. "$SELF_LABEL" = the person this note belongs to;
"$PEER_LABEL" / "$SPEAKER_PREFIX N" = the people on the other end.${CONTEXT:+ Context: $CONTEXT}
$extra
Silently correct obvious transcription errors (names, numbers, jargon) from context; mark
acoustically unclear parts as [unclear], NEVER guess.

Reply ONLY with Markdown in exactly this structure (no preamble, no code block):

# Call with <name of the other party or topic> — $TITLE_DATE
$structure
Stick strictly to the transcript; invent nothing.

--- TRANSCRIPT ---
PROMPT
      cat "$DIALOG"
    } > "$REC/prompt.txt"
  fi

  if [ "$SUMMARIZER" = "openai" ]; then
    summarize_openai || return 1
  else
    if ! ask_claude; then
      # Grund benennen (haeufigster Fall: CLI-Login abgelaufen) und LAUT warnen,
      # statt still eine Notiz ohne Zusammenfassung zu bauen.
      local why="Claude-Zusammenfassung fehlgeschlagen" why_code="failed"
      claude_auth_failed \
        && { why="Claude-Login abgelaufen — im Terminal 'claude' neu einloggen"; why_code="login"; }
      say "  $why"
      # Fallback: konfigurierte KI-API (z.B. Groq), damit trotzdem eine Zusammenfassung entsteht.
      if [ -n "$SUM_URL" ] && [ -n "$SUM_MODEL" ] && [ -n "$SUM_KEY" ]; then
        say "  Fallback-Zusammenfassung via $SUM_MODEL …"
        if summarize_openai && grep -q '^#' "$SUMMARY"; then
          notify_ui summary "$why_code" "$SUM_MODEL"
          return 0
        fi
        say "  Fallback-KI hat auch keine Zusammenfassung geliefert"
      fi
      notify_ui summary "$why_code" ""
      return 1
    fi
  fi
  grep -q '^#' "$SUMMARY" || return 1
}

phase "$T_PH_AI"
say "Zusammenfassung ($SUMMARIZER) …"
if [ "$LANG_CFG" = "de" ]; then
  TITLE_DATE="${DATE_PART:8:2}.${DATE_PART:5:2}."
else
  TITLE_DATE="${DATE_PART:5:2}/${DATE_PART:8:2}"
fi
AI_TITLE=1
if ! make_summary; then
  AI_TITLE=0
  [ "$SUMMARIZER" = "off" ] && say "  KI-Zusammenfassung deaktiviert — Notiz mit Transkript" || say "  KI nicht verfuegbar — Notiz ohne Zusammenfassung"
  if [ "$LANG_CFG" = "de" ]; then
    {
      echo "# Telefonat via $APP — $DATE_PART $TIME_NICE"
      echo
      echo "## Kurzfassung"
      echo "_Automatische Zusammenfassung nicht verfuegbar — Transkript unten._"
    } > "$SUMMARY"
  else
    {
      echo "# Call via $APP — $DATE_PART $TIME_NICE"
      echo
      echo "## Summary"
      echo "_Automatic summary unavailable — transcript below._"
    } > "$SUMMARY"
  fi
fi

# Schreibt die KI etwas vor die Ueberschrift ("Das Transkript ist zu kurz ..."), wuerde das
# sonst Titel, Dateiname und Push-Text.
if grep -q '^# ' "$SUMMARY"; then
  sed -n '/^# /,$p' "$SUMMARY" > "$SUMMARY.tmp" && mv "$SUMMARY.tmp" "$SUMMARY"
  # Das Datum im Titel kommt vom Anruf, nicht von der KI (die schrieb schon "??.??" hin).
  if [ "$AI_TITLE" = "1" ]; then
    sed -E -e '1s#[[:space:]]*(—|–|-)[[:space:]]*<?[0-9?TMD]{1,4}[./-][0-9?TMD./-]*>?[[:space:]]*$##' \
           -e "1s#[[:space:]]*\$# — $TITLE_DATE#" "$SUMMARY" > "$SUMMARY.tmp" && mv "$SUMMARY.tmp" "$SUMMARY"
  fi
fi

# KI-Namensvorschlaege ("ZUORDNUNG:/MAPPING: Sprecher 1=Stefan; ...") extrahieren + aus Notiz strippen
SUGGESTIONS=$(grep -oE '(ZUORDNUNG|MAPPING):.*' "$SUMMARY" | head -1 | sed -E 's/^(ZUORDNUNG|MAPPING): *//')
grep -vE '^(ZUORDNUNG|MAPPING):' "$SUMMARY" > "$SUMMARY.tmp" && mv "$SUMMARY.tmp" "$SUMMARY"

# --- Notiz bauen ------------------------------------------------------------------
mkdir -p "$NOTES_DIR"
TITLE=$(head -1 "$SUMMARY" | sed 's/^# *//')
SLUG=$(echo "$TITLE" | sed -E 's/—.*$//; s/ä/ae/g; s/ö/oe/g; s/ü/ue/g; s/Ä/ae/g; s/Ö/oe/g; s/Ü/ue/g; s/ß/ss/g' \
  | iconv -f UTF-8 -t ASCII//TRANSLIT 2>/dev/null | tr '[:upper:]' '[:lower:]' \
  | sed -E 's/telefonat//; s/call with//; s/\bcall\b//; s/unbekannt//; s/unknown//; s/[^a-z0-9]+/-/g; s/^-+|-+$//g; s/-+/-/g' | cut -c1-40 | sed 's/-$//')
[ -n "$SLUG" ] || SLUG="$APP"
NOTE="$NOTES_DIR/${DATE_PART}-${TIME_PART}-anruf-${SLUG}.md"
# nie eine bestehende Notiz ueberschreiben (zweiter Anruf in derselben Minute)
n=2
while [ -e "$NOTE" ]; do
  NOTE="$NOTES_DIR/${DATE_PART}-${TIME_PART}-anruf-${SLUG}-$n.md"
  n=$((n+1))
done
M4A_NAME="${STAMP}_${APP}.m4a"

{
  echo "---"
  echo "type: Note"
  echo "tags: [call, telefonat, log]"
  echo "app: $APP"
  echo "dauer: ${DUR_MIN}min"
  echo "updated: $DATE_PART"
  echo "---"
  echo
  cat "$SUMMARY"
  echo
  echo "## $T_TRANSCRIPT"
  echo
  cat "$DIALOG"
  echo
  echo "---"
  echo "$T_AUDIO_NOTE: \`$AUDIO_DIR/$M4A_NAME\` ($T_LEFT = $SELF_LABEL, $T_RIGHT = $PEER_LABEL)"
  if [ "$MOC_ON" = "1" ]; then
    echo
    echo "[[anrufe-moc]]"
  fi
} > "$NOTE"
# Platte voll oder Ordner weg? Dann NICHT weitermachen: am Ende werden die Rohdaten geloescht.
if [ $? -ne 0 ] || ! grep -q "^$T_AUDIO_NOTE: " "$NOTE" 2>/dev/null; then
  fail "$T_FAIL_NOTE"
fi
printf '%s\n' "$NOTE" > "$REC/note.txt"

# MOC pflegen (anlegen falls fehlt, neuen Eintrag oben in die Liste)
if [ "$MOC_ON" = "1" ]; then
  if [ "$LANG_CFG" = "de" ]; then
    MOC_TITLE="Anrufe MOC"; MOC_DESC="Automatische Telefonat-Notizen (CallNotes)."; MOC_LIST="Anrufe"
  else
    MOC_TITLE="Calls MOC"; MOC_DESC="Automatic call notes (CallNotes)."; MOC_LIST="Calls"
  fi
  if [ ! -f "$MOC" ]; then
    {
      echo "---"
      echo "type: MOC"
      echo "tags: [moc, call]"
      echo "updated: $DATE_PART"
      echo "---"
      echo
      echo "# $MOC_TITLE"
      echo
      echo "$MOC_DESC"
      echo
      echo "## $MOC_LIST"
    } > "$MOC"
  fi
  NOTE_BASE=$(basename "$NOTE" .md)
  python3 - "$MOC" "$NOTE_BASE" "$TITLE" "$DATE_PART" "$MOC_LIST" <<'PY'
import sys
moc, base, title, date, list_header = sys.argv[1:6]
with open(moc, encoding="utf-8") as f:
    lines = f.read().splitlines()
entry = f"- [[{base}]] — {title}"
if not any(base in l for l in lines):
    try:
        i = next(i for i, l in enumerate(lines)
                 if l.strip() in (f"## {list_header}", "## Anrufe", "## Calls")) + 1
    except StopIteration:
        lines.append(f"## {list_header}"); i = len(lines)
    lines.insert(i, entry)
lines = [f"updated: {date}" if l.startswith("updated:") else l for l in lines]
with open(moc, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")
PY
fi
say "Notiz: $NOTE"

phase "$T_PH_STORE"
# --- Audio-Archiv (Stereo-m4a: L=selbst, R=Gegenseite), Rohdaten weg ---------------
M4A="$AUDIO_DIR/$M4A_NAME"
archive_m4a "$M4A"; ARCHIVED=$?

# --- Mehrere Sprecher: Hoer-Schnipsel je Stimme + Zuordnungs-Auftrag fuer die UI ---
if [ "$N_SPEAKERS" -gt 1 ] && [ -s "$DIA_JSON" ] && [ -s "$REC/system.caf" ]; then
  REVIEW="$BASE/review/$STAMP"
  PENDING_DIR="$BASE/state/pending"
  mkdir -p "$REVIEW" "$PENDING_DIR"
  python3 - "$DIA_JSON" "$REC/system.caf" "$REVIEW" "$PENDING_DIR/$STAMP.json" "$NOTE" "$APP" "$STAMP" "$SUGGESTIONS" "$PARTICIPANTS" "$SPEAKER_PREFIX" <<'PY'
import json, subprocess, sys, os
dia_p, caf, review, pending_p, note, app, stamp, suggestions, participants, prefix = sys.argv[1:11]
dia = json.load(open(dia_p))
segs = dia.get("segments", [])
# Sprecher-Nummerierung wie im Transkript: nach erster Wortmeldung
first = {}
for s in segs:
    first.setdefault(s["speaker"], s["start"])
order = {spk: i + 1 for i, (spk, _) in enumerate(sorted(first.items(), key=lambda kv: kv[1]))}
# Claude-Vorschlaege parsen: "Sprecher 1=Stefan; Sprecher 2=?"
sugg = {}
for part in (suggestions or "").split(";"):
    if "=" in part:
        k, v = part.split("=", 1)
        v = v.strip()
        if v and v != "?":
            sugg[k.strip()] = v
speakers = []
for spk, num in sorted(order.items(), key=lambda kv: kv[1]):
    mine = [s for s in segs if s["speaker"] == spk]
    longest = max(mine, key=lambda s: s["end"] - s["start"])
    start = longest["start"]
    dur = min(longest["end"] - start, 8.0)
    clip = os.path.join(review, f"speaker_{num}.m4a")
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
                    "-ss", str(start), "-t", str(max(dur, 1.5)), "-i", caf,
                    "-ar", "44100", "-ac", "1", "-c:a", "aac", "-b:a", "80k", clip], check=False)
    label = f"{prefix} {num}"
    speakers.append({"label": label, "clip": clip,
                     "suggestion": sugg.get(label, ""),
                     "totalSec": round(sum(s["end"] - s["start"] for s in mine), 1)})
names = [n.strip() for n in (participants or "").split(",") if n.strip()]
json.dump({"stamp": stamp, "app": app, "note": note, "speakers": speakers,
           "participants": names}, open(pending_p, "w"), ensure_ascii=False, indent=2)
print(f"Zuordnung vorbereitet: {len(speakers)} Sprecher -> {pending_p}")
PY
  say "Sprecher-Schnipsel + Zuordnungs-Auftrag erstellt (CallNotes-Menueleiste)"
fi

# --- Ablage-Ziele (waehlbar in CallNotes-Einstellungen) -----------------------------
# Apple Notes: Notiz zusaetzlich in Notes-Ordner "CallNotes" (Automation-Freigabe beim 1. Mal)
if [ "$DEST_NOTES" = "1" ]; then
  HTML_BODY=$(python3 - "$NOTE" <<'PY'
import html, sys
text = open(sys.argv[1], encoding="utf-8").read()
body = text.split("---", 2)[-1].strip()  # ohne Frontmatter
print(html.escape(body).replace("\n", "<br>"))
PY
)
  # Ohne "with timeout" gibt AppleScript nach 60 s auf; Notizen braucht bei langen
  # Gespraechen und wenig Speicher manchmal laenger.
  if NOTES_ERR=$(osascript - "$TITLE" "$HTML_BODY" 2>&1 >/dev/null <<'OSA'
on run argv
  set t to item 1 of argv
  set b to item 2 of argv
  with timeout of 300 seconds
    tell application "Notes"
      if not (exists folder "CallNotes") then make new folder with properties {name:"CallNotes"}
      tell folder "CallNotes" to make new note with properties {body:("<h1>" & t & "</h1>" & b)}
    end tell
  end timeout
end run
OSA
  ); then
    say "Apple Notes: abgelegt"
  else
    say "Apple Notes fehlgeschlagen: $(printf '%s' "$NOTES_ERR" | tail -1 | cut -c1-160)"
  fi
fi

# Nextcloud (WebDAV): Creds aus den Einstellungen, Fallback secrets.env
if [ "$DEST_NC" = "1" ]; then
  NCU="$NC_URL_CFG"; NCN="$NC_USER_CFG"; NCP="$NC_PASS_CFG"
  if [ -z "$NCU" ] && [ -f "$SECRETS" ]; then
    # shellcheck disable=SC1090
    source "$SECRETS" 2>/dev/null || true
    NCU="${NEXTCLOUD_URL:-}"; NCN="${NEXTCLOUD_USER:-}"; NCP="${NEXTCLOUD_APPPASS:-}"
  fi
  if [ -n "$NCU" ] && [ -n "$NCN" ] && [ -n "$NCP" ]; then
    NC_BASE="${NCU%/}"
    case "$NC_BASE" in */remote.php/dav*) : ;; *) NC_BASE="$NC_BASE/remote.php/dav/files/$NCN" ;; esac
    curl -s -m 30 -u "$NCN:$NCP" -X MKCOL "$NC_BASE/CallNotes" >/dev/null 2>&1
    curl -s -m 60 -u "$NCN:$NCP" -T "$NOTE" "$NC_BASE/CallNotes/$(basename "$NOTE")" >/dev/null 2>&1 \
      && say "Nextcloud: abgelegt" || say "Nextcloud fehlgeschlagen (URL/Login pruefen, nicht kritisch)"
  else
    say "Nextcloud aktiviert, aber URL/Login fehlen (Einstellungen)"
  fi
fi

# Notion: neue Unterseite unter der konfigurierten Seite
if [ "$DEST_NOTION" = "1" ] && [ -n "$NOTION_TOKEN" ] && [ -n "$NOTION_PARENT" ]; then
  python3 - "$NOTE" "$TITLE" "$NOTION_TOKEN" "$NOTION_PARENT" <<'PY' && say "Notion: abgelegt" || say "Notion fehlgeschlagen (Token/Seiten-ID + Freigabe der Seite fuer die Integration pruefen)"
import json, re, sys, urllib.request
note, title, token, parent = sys.argv[1:5]
raw = re.sub(r"[^0-9a-fA-F]", "", parent)
if len(raw) != 32:
    sys.exit(1)
pid = f"{raw[0:8]}-{raw[8:12]}-{raw[12:16]}-{raw[16:20]}-{raw[20:32]}"
body = open(note, encoding="utf-8").read().split("---", 2)[-1].strip()
blocks = []
for para in body.split("\n"):
    if not para.strip():
        continue
    blocks.append({"object": "block", "type": "paragraph", "paragraph":
                   {"rich_text": [{"type": "text", "text": {"content": para[:1900]}}]}})
    if len(blocks) >= 95:
        blocks.append({"object": "block", "type": "paragraph", "paragraph":
                       {"rich_text": [{"type": "text", "text": {"content": "… (gekuerzt, Volltext in CallNotes)"}}]}})
        break
payload = {"parent": {"page_id": pid},
           "properties": {"title": {"title": [{"type": "text", "text": {"content": title}}]}},
           "children": blocks}
req = urllib.request.Request("https://api.notion.com/v1/pages",
                             data=json.dumps(payload).encode(),
                             headers={"Authorization": f"Bearer {token}",
                                      "Notion-Version": "2022-06-28",
                                      "Content-Type": "application/json",
                                      "User-Agent": "CallNotes"})
urllib.request.urlopen(req, timeout=30).read()
PY
fi

# --- Spiegel-Kopie (z.B. externe Festplatte), holt auch Verpasstes nach ------------
bash "$SCRIPT_DIR/callnotes-sync.sh" 2>&1 | while read -r l; do say "  $l"; done

# --- Aufraeumen + Push ---------------------------------------------------------------
if [ $ARCHIVED -eq 0 ]; then
  rm -rf "$REC"
else
  # Notiz ist da, nur das Audio nicht: sichtbar nach failed/, "Erneut versuchen" holt es nach.
  mkdir -p "$BASE/failed"
  printf '%s\n' "$T_FAIL_ARCHIVE" > "$REC/fail-reason.txt"
  mv "$REC" "$BASE/failed/" 2>/dev/null
  say "  $T_FAIL_ARCHIVE"
fi

notify_ui complete "$APP" "$DUR_MIN" "$N_SPEAKERS" "$TITLE"
phase_done
say "FERTIG: $TITLE"
