#!/usr/bin/env python3
# summarize_api.py — Zusammenfassung ueber eine OpenAI-kompatible API (Ollama, Groq, ...).
# Nutzung: summarize_api.py prompt.txt url modell   (Schluessel in CALLNOTES_API_KEY)
# Ausgabe: Zusammenfassung auf stdout; bei Fehler Exit 1 und EINE Zeile Grund auf stderr.
#
# Bis 1.7.0 ist dieser Weg als Ersatz fuer Claude immer gescheitert (21 von 21): die Adresse
# bekam ein zweites /chat/completions angehaengt, und Gratis-Zugaenge lehnen lange Gespraeche
# in einem Stueck ab. Deshalb: Adresse in beiden Schreibweisen, und wenn die API "zu gross"
# meldet, wird das Transkript in Teilen zusammengefasst und dann zusammengefuehrt.
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request

PART_WORDS = int(os.environ.get("CALLNOTES_PART_WORDS", "2800"))  # ~5000 Tokens deutsch
MARKER = re.compile(r"^--- (?:TRANSKRIPT|TRANSCRIPT) ---$", re.M)
MAX_WAIT = 90  # s je Wartezeit, wenn das Minuten-Kontingent leer ist


class TooLarge(Exception):
    pass


def endpoint(url):
    url = url.rstrip("/")
    return url if url.endswith("/chat/completions") else url + "/chat/completions"


def ask(url, model, key, prompt, tries=6):
    # User-Agent noetig: manche API-Firewalls blocken den urllib-Standard mit 403
    headers = {"Content-Type": "application/json", "User-Agent": "CallNotes"}
    if key:
        headers["Authorization"] = f"Bearer {key}"
    body = json.dumps({"model": model, "temperature": 0.2,
                       "messages": [{"role": "user", "content": prompt}]}).encode()
    for attempt in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, data=body, headers=headers), timeout=180) as r:
                d = json.load(r)
            text = ((d.get("choices") or [{}])[0].get("message", {}).get("content") or "").strip()
            if not text:
                raise RuntimeError("leere Antwort")
            return text
        except urllib.error.HTTPError as e:
            detail = e.read().decode("utf-8", "replace")
            try:
                detail = json.loads(detail)["error"]["message"]
            except (ValueError, KeyError, TypeError):
                pass
            if e.code == 413:
                raise TooLarge(detail)
            if e.code == 429 and attempt < tries - 1:
                try:
                    wait = float(e.headers.get("retry-after") or 30)
                except ValueError:
                    wait = 30.0
                time.sleep(min(MAX_WAIT, wait + 1))
                continue
            raise RuntimeError(f"HTTP {e.code}: {detail[:160]}")
    raise RuntimeError("Kontingent dauerhaft erschoepft")


def split(transcript, words):
    """An Zeilengrenzen teilen, damit kein Satz und kein Sprecher zerrissen wird."""
    parts, cur, n = [], [], 0
    for line in transcript.splitlines():
        k = len(line.split())
        if cur and n + k > words:
            parts.append("\n".join(cur))
            cur, n = [], 0
        cur.append(line)
        n += k
    if cur:
        parts.append("\n".join(cur))
    return parts


def summarize(url, model, key, prompt):
    try:
        return ask(url, model, key, prompt)
    except TooLarge:
        pass
    m = MARKER.search(prompt)
    if not m:
        raise RuntimeError("Gespraech zu lang fuer diese API")
    task, transcript = prompt[: m.start()], prompt[m.end():].strip()
    german = "TRANSKRIPT" in m.group(0)
    parts = split(transcript, PART_WORDS)
    notes = []
    for i, part in enumerate(parts, 1):
        q = (f"Teil {i} von {len(parts)} eines Telefonat-Transkripts. Halte in knappen Stichpunkten fest: Themen, "
             "Ergebnisse, Zahlen, Namen, Termine und wer was zugesagt hat. Nichts erfinden, keine Einleitung.\n\n"
             if german else
             f"Part {i} of {len(parts)} of a phone call transcript. Note in short bullets: topics, results, numbers, "
             "names, dates and who committed to what. Invent nothing, no preamble.\n\n") + part
        notes.append(f"[{i}/{len(parts)}]\n" + ask(url, model, key, q))
    hint = ("(Das Gespraech war lang: statt des Wortlauts folgen Stichpunkte je Abschnitt.)\n"
            if german else "(Long call: notes per section follow instead of the full wording.)\n")
    return ask(url, model, key, task + m.group(0) + "\n" + hint + "\n\n".join(notes))


def main():
    if len(sys.argv) < 4:
        sys.exit("Nutzung: summarize_api.py prompt.txt url modell")
    prompt = open(sys.argv[1], encoding="utf-8").read()
    try:
        text = summarize(endpoint(sys.argv[2]), sys.argv[3], os.environ.get("CALLNOTES_API_KEY", ""), prompt)
    except TooLarge as e:
        sys.exit(f"Gespraech zu lang fuer diese API: {e}"[:220])
    except (RuntimeError, OSError, ValueError) as e:
        sys.exit(" ".join(str(e).split())[:220])
    # manche Modelle packen die Antwort in einen Codeblock
    m = re.match(r"^```[a-z]*\n(.*?)\n?```$", text, re.S)
    print(m.group(1).strip() if m else text)


if __name__ == "__main__":
    main()
