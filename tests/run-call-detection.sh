#!/bin/bash
# Anruf-Erkennung, Recorder-Schleife, Verarbeitung und Ersatz-Zusammenfassung.
# Keine echte Aufnahme, kein Push, kein Netz. Laeuft parallel, dauert rund eine Minute.
set -euo pipefail
cd "$(dirname "$0")/.."
TEST_BUILD=$(mktemp -d)
trap 'rm -rf "$TEST_BUILD"' EXIT
swiftc -module-cache-path "$TEST_BUILD/modules" -parse-as-library CallDetection.swift tests/CallDetectionTests.swift -o "$TEST_BUILD/call-detection-tests" &
swiftc -module-cache-path "$TEST_BUILD/modules2" -D CALLNOTES_TESTING -parse-as-library RecordingApps.swift CallDetection.swift calltap.swift tests/WatchLoopTests.swift -o "$TEST_BUILD/watch-loop-tests" -framework CoreAudio -framework AudioToolbox -framework AVFoundation -framework Foundation &
wait
pids=()
"$TEST_BUILD/call-detection-tests" > "$TEST_BUILD/0.log" 2>&1 & pids+=($!)
i=1
for scenario in conversation declined quiet reboot; do
  "$TEST_BUILD/watch-loop-tests" $scenario > "$TEST_BUILD/$i.log" 2>&1 & pids+=($!)
  i=$((i + 1))
done
python3 -m unittest discover -s tests -p "test_processing.py" > "$TEST_BUILD/$i.log" 2>&1 & pids+=($!)
bad=0
for p in "${pids[@]}"; do wait "$p" || bad=1; done
cat "$TEST_BUILD"/*.log
exit $bad
