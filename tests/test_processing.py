"""process-call.sh und summarize_api.py mit kuenstlichen Aufnahmen und einer lokalen Schein-API.

Transkription wird durch vorgegebene Texte ersetzt (Schein-Python im "venv"), Push durch eine
curl-Funktion. Es gibt keine Netzzugriffe und keine echten Aufnahmen."""
import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HAVE_FFMPEG = bool(shutil.which("ffmpeg", path="/opt/homebrew/bin:/usr/local/bin:" + os.environ.get("PATH", "")))


class FakeAPI:
    """Antwortet wie eine OpenAI-kompatible API; `rule(prompt, n)` -> (status, text, header)."""

    def __init__(self, rule):
        self.calls = []
        api = self

        class H(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                prompt = body["messages"][0]["content"]
                api.calls.append((self.path, prompt))
                status, text, headers = rule(prompt, len(api.calls))
                out = {"choices": [{"message": {"content": text}}]} if status == 200 else {"error": {"message": text}}
                self.send_response(status)
                for k, v in headers.items():
                    self.send_header(k, v)
                self.end_headers()
                self.wfile.write(json.dumps(out).encode())

            def log_message(self, *a):
                pass

        self.server = http.server.HTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_port}/v1"

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def summarize(url, prompt, **env):
    with tempfile.NamedTemporaryFile("w", suffix=".txt", encoding="utf-8") as f:
        f.write(prompt)
        f.flush()
        return subprocess.run([sys.executable, str(ROOT / "summarize_api.py"), f.name, url, "m"], text=True,
                              capture_output=True, env=dict(os.environ, CALLNOTES_API_KEY="k", **env))


class SummaryAPI(unittest.TestCase):
    def serve(self, rule):
        api = FakeAPI(rule)
        self.addCleanup(api.close)
        return api

    def test_both_url_spellings_hit_the_same_endpoint(self):
        api = self.serve(lambda p, n: (200, "# Titel", {}))
        for url in (api.url, api.url + "/", api.url + "/chat/completions"):
            self.assertEqual(summarize(url, "x").stdout.strip(), "# Titel")
        self.assertEqual({c[0] for c in api.calls}, {"/v1/chat/completions"})

    def test_code_block_is_unwrapped(self):
        api = self.serve(lambda p, n: (200, "```markdown\n# Titel\nText\n```", {}))
        self.assertEqual(summarize(api.url, "x").stdout, "# Titel\nText\n")

    def test_long_call_is_summarized_in_parts(self):
        api = self.serve(lambda p, n: (413, "Request too large", {}) if len(p.split()) > 400 else (200, f"# Titel {n}", {}))
        lines = "\n".join(f"**A** [00:{i:02d}]: eins zwei drei vier fuenf sechs sieben acht" for i in range(60))
        r = summarize(api.url, "Aufgabe\n--- TRANSKRIPT ---\n" + lines, CALLNOTES_PART_WORDS="200")
        self.assertEqual(r.returncode, 0, r.stderr)
        parts = [p for _, p in api.calls if p.startswith("Teil ")]
        self.assertEqual(len(parts), 3)
        self.assertEqual(sum(p.count("**A**") for p in parts), 60, "keine Zeile verloren oder doppelt")
        self.assertIn("Aufgabe", api.calls[-1][1])
        self.assertIn("[3/3]", api.calls[-1][1])

    def test_waits_when_the_minute_quota_is_used_up(self):
        api = self.serve(lambda p, n: (429, "slow down", {"retry-after": "0"}) if n == 1 else (200, "# ok", {}))
        self.assertEqual(summarize(api.url, "x").stdout.strip(), "# ok")
        self.assertEqual(len(api.calls), 2)

    def test_reason_is_reported(self):
        api = self.serve(lambda p, n: (404, "The model `m` does not exist", {}))
        r = summarize(api.url, "x")
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stderr.strip(), "HTTP 404: The model `m` does not exist")


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg fehlt")
class Processing(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="callnotes-test-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        # Schein-Transkription: gibt statt des Sprachmodells den Text aus <spur>.text zurueck
        venv = self.dir / "python"
        venv.write_text('#!/bin/bash\ncase "$1" in\n*transcribe_parakeet.py) cp "${2%.16k.wav}.text" "$3" ;;\n'
                        '*diarize.py) echo \'{"speakers": 1, "segments": []}\' ;;\nesac\n')
        venv.chmod(0o755)
        self.cfg = {"outDir": str(self.dir), "notesDir": str(self.dir / "notes"), "audioDir": str(self.dir / "audio"),
                    "transcriber": "parakeet", "venvPython": str(venv), "language": "de", "uiLanguage": "de",
                    "summarizer": "off", "notesMoc": False, "ntfyUrl": "https://notification.invalid",
                    "speakerSelf": "Ich", "speakerPeer": "Du"}

    def recording(self, mic="Hallo, hier ist ein ganz normaler Satz mit genug Woertern.", peer="Ja, das klingt gut, machen wir so.",
                  mic_s=6, sys_s=6, name="2026-12-22_180000_Discord", **meta):
        rec = self.dir / "rec" / name
        rec.mkdir(parents=True)
        for f, text, secs in (("mic", mic, mic_s), ("system", peer, sys_s)):
            subprocess.run(["/usr/bin/env", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "ffmpeg", "-v", "error", "-f", "lavfi",
                            "-i", f"sine=frequency=300:duration={secs}", "-ar", "48000", str(rec / f"{f}.caf")], check=True)
            seg = [{"offsets": {"from": 1000, "to": 2000}, "text": text}] if text else []
            (rec / f"{f}.text").write_text(json.dumps({"transcription": seg}), encoding="utf-8")
        (rec / "meta.json").write_text(json.dumps({"appName": "Discord", "durationSec": max(mic_s, sys_s), **meta}))
        return rec

    def run_it(self, rec, **cfg):
        path = self.dir / "config.json"
        path.write_text(json.dumps({**self.cfg, **cfg}))
        push = self.dir / "push.txt"
        env = dict(os.environ, CALLNOTES_CONFIG=str(path), CALLNOTES_CAPTURE=str(push), CALLNOTES_QOS="1")
        env.pop("CALLNOTES_LOCKED", None)
        harness = 'curl() { printf "%s\\n" "$@" >> "$CALLNOTES_CAPTURE"; }; export -f curl; exec /bin/bash "$1" "$2"'
        r = subprocess.run(["/bin/bash", "-c", harness, "x", str(ROOT / "process-call.sh"), str(rec)], env=env, capture_output=True, text=True)
        self.log = r.stdout + r.stderr
        self.push = push.read_text() if push.exists() else ""
        return r.returncode

    def notes(self):
        return sorted((self.dir / "notes").glob("*.md")) if (self.dir / "notes").exists() else []

    def seconds(self, f):
        out = subprocess.run(["/usr/bin/env", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", "ffprobe", "-v", "error", "-show_entries",
                              "format=duration", "-of", "csv=p=0", str(f)], capture_output=True, text=True, check=True).stdout
        return float(out)

    def test_normal_call(self):
        rec = self.recording()
        self.assertEqual(self.run_it(rec), 0, self.log)
        self.assertEqual(len(self.notes()), 1)
        self.assertIn("machen wir so", self.notes()[0].read_text())
        self.assertFalse(rec.exists())
        self.assertIn("Anruf-Notiz fertig", self.push)

    def test_shorter_track_does_not_cut_the_archive(self):
        self.run_it(self.recording(mic_s=9, sys_s=3))
        self.assertAlmostEqual(self.seconds(next((self.dir / "audio").glob("*.m4a"))), 9, delta=0.5)

    def test_tail_after_hanging_up_is_cut(self):
        self.run_it(self.recording(mic_s=12, sys_s=12, callSec=5))
        self.assertAlmostEqual(self.seconds(next((self.dir / "audio").glob("*.m4a"))), 5, delta=0.5)

    def test_hardly_any_speech_makes_no_note(self):
        rec = self.recording(mic="Test eins", peer="")
        self.assertEqual(self.run_it(rec), 0, self.log)
        self.assertEqual(self.notes(), [])
        self.assertEqual(self.push, "")
        self.assertEqual(len(list((self.dir / "audio").glob("*.m4a"))), 1, "Audio bleibt trotzdem erhalten")

    def test_confirmed_call_always_gets_a_note(self):
        rec = self.recording(mic="Test eins", peer="")
        (rec / "confirmed").touch()
        self.run_it(rec)
        self.assertEqual(len(self.notes()), 1)

    def test_unwritable_notes_folder_keeps_the_recording(self):
        blocked = self.dir / "blocked"
        blocked.mkdir()
        blocked.chmod(0o500)
        self.addCleanup(blocked.chmod, 0o700)
        rec = self.recording()
        self.assertEqual(self.run_it(rec, notesDir=str(blocked)), 1)
        kept = self.dir / "failed" / rec.name
        self.assertTrue((kept / "mic.caf").exists() and (kept / "dialog.md").exists(), self.log)
        self.assertIn("Notiz konnte nicht geschrieben werden", self.push)

    def test_missing_archive_disk_is_caught_up_without_a_second_note(self):
        blocked = self.dir / "platte"
        blocked.mkdir()
        blocked.chmod(0o500)
        self.addCleanup(blocked.chmod, 0o700)
        rec = self.recording()
        self.run_it(rec, audioDir=str(blocked / "audio"))
        kept = self.dir / "failed" / rec.name
        self.assertTrue(kept.exists(), self.log)
        self.assertEqual(len(self.notes()), 1)
        blocked.chmod(0o700)
        self.assertEqual(self.run_it(kept, audioDir=str(blocked / "audio")), 0, self.log)
        self.assertFalse(kept.exists())
        self.assertEqual(len(list((blocked / "audio").glob("*.m4a"))), 1)
        self.assertEqual(len(self.notes()), 1)

    def test_started_twice_runs_once(self):
        rec = self.recording()
        path = self.dir / "config.json"
        path.write_text(json.dumps(self.cfg))
        env = dict(os.environ, CALLNOTES_CONFIG=str(path), CALLNOTES_CAPTURE=str(self.dir / "push.txt"), CALLNOTES_QOS="1")
        harness = 'curl() { printf "%s\\n" "$@" >> "$CALLNOTES_CAPTURE"; }; export -f curl; exec /bin/bash "$1" "$2"'
        runs = [subprocess.Popen(["/bin/bash", "-c", harness, "x", str(ROOT / "process-call.sh"), str(rec)], env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) for _ in range(3)]
        logs = [r.communicate()[0] for r in runs]
        self.assertEqual([r.returncode for r in runs], [0, 0, 0], "\n---\n".join(logs))
        self.assertEqual(len(self.notes()), 1)
        self.assertEqual("".join(logs).count("Schon erledigt"), 2)
        self.assertNotIn("fehlgeschlagen", (self.dir / "push.txt").read_text())

    def test_text_before_the_heading_does_not_become_the_title(self):
        api = FakeAPI(lambda p, n: (200, "Das Transkript ist zu kurz.\n\n# Telefonat Anna — 22.12.\n\n## Kurzfassung\nGut.", {}))
        self.addCleanup(api.close)
        self.run_it(self.recording(), summarizer="openai", summarizerUrl=api.url, summarizerModel="m", summarizerApiKey="k")
        self.assertIn("anna", self.notes()[0].name, self.log)
        self.assertNotIn("zu kurz", self.notes()[0].read_text())

    def claude(self, valid_token, login_ok):
        """Schein-Claude: schreibt mit, womit er aufgerufen wurde, und nimmt nur das Erlaubte an."""
        f = self.dir / "claude"
        f.write_text('#!/bin/bash\ncat >/dev/null\nT="${CLAUDE_CODE_OAUTH_TOKEN:-login}"\n'
                     f'echo "$T ${{ANTHROPIC_API_KEY:-keinkey}}" >> "{self.dir}/aufrufe"\n'
                     f'if [ "$T" = "{valid_token}" ] || {{ [ "$T" = login ] && {"true" if login_ok else "false"}; }}; then\n'
                     '  printf "# Telefonat Anna — 22.12.\\n\\n## Kurzfassung\\nPasst.\\n"\n'
                     'else echo "Failed to authenticate: this login reached its time limit"; exit 1; fi\n')
        f.chmod(0o755)
        home = self.dir / "home"
        (home / ".config/callnotes").mkdir(parents=True, exist_ok=True)
        (home / ".config/callnotes/secrets.env").write_text('CLAUDE_CODE_OAUTH_TOKEN="jahres-token"\n')
        return {"HOME": str(home), "ANTHROPIC_API_KEY": "guthaben", "CLAUDE_BIN": str(f)}

    def summarize(self, env):
        with unittest.mock.patch.dict(os.environ, env):
            os.environ.pop("CLAUDE_CODE_OAUTH_TOKEN", None)
            self.assertEqual(self.run_it(self.recording(), summarizer="claude"), 0, self.log)
        return self.notes()[0].read_text(), (self.dir / "aufrufe").read_text().split("\n")[:-1]

    def test_token_keeps_summaries_going_when_the_login_expired(self):
        note, calls = self.summarize(self.claude("jahres-token", login_ok=False))
        self.assertIn("Passt.", note, self.log)
        self.assertEqual(calls, ["jahres-token keinkey"])
        self.assertNotIn("jahres-token", self.log + note)

    def test_rejected_token_falls_back_to_the_login(self):
        note, calls = self.summarize(self.claude("anderer", login_ok=True))
        self.assertIn("Passt.", note, self.log)
        self.assertEqual(calls, ["jahres-token keinkey", "login guthaben"])

    def test_note_is_written_when_both_are_rejected(self):
        note, calls = self.summarize(self.claude("anderer", login_ok=False))
        self.assertIn("nicht verfuegbar", note, self.log)
        self.assertIn("machen wir so", note)
        self.assertIn("Claude-Login abgelaufen", self.log)

    def test_date_in_the_title_comes_from_the_call(self):
        for given, lang, want in (("Telefonat Anna — ??.??", "de", "# Telefonat Anna — 22.12."),
                                  ("Telefonat Anna — 03.01.", "de", "# Telefonat Anna — 22.12."),
                                  ("Telefonat Anna — <TT.MM.>", "de", "# Telefonat Anna — 22.12."),
                                  ("Telefonat Angebot A-12", "de", "# Telefonat Angebot A-12 — 22.12."),
                                  ("Call with Anna — 01/03", "en", "# Call with Anna — 12/22")):
            with self.subTest(given):
                api = FakeAPI(lambda p, n: (200, f"# {given}\n\n## Kurzfassung\nGut.", {}))
                before = set(self.notes())
                self.run_it(self.recording(), summarizer="openai", summarizerUrl=api.url, summarizerModel="m",
                            summarizerApiKey="k", language=lang, uiLanguage=lang)
                api.close()
                new = [n for n in self.notes() if n not in before]
                self.assertEqual(len(new), 1, self.log)
                self.assertIn(want, new[0].read_text().splitlines())


if __name__ == "__main__":
    unittest.main()
