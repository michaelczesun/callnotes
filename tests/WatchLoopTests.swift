import CoreAudio
import Foundation

// Die echte Recorder-Schleife (cmdWatch) mit vorgetaeuschten Apps und Pegeln: kein Mikrofon,
// kein Systemton, keine Freigaben. Aufruf mit einem Szenario, damit sie parallel laufen koennen.
@main struct WatchLoopTests {
    static let discord = "com.hnc.Discord.helper.Renderer", chrome = "com.google.Chrome.helper", whatsapp = "net.whatsapp.WhatsApp"
    static var open: [(bundle: String, pid: pid_t)] = []
    static var sound: (String) -> (mic: Float, sys: Float) = { _ in (0, 0) }
    static let lock = NSLock()
    static var failed = 0
    static let dir = FileManager.default.temporaryDirectory.appendingPathComponent("watchloop-" + UUID().uuidString)

    static func set(_ apps: [String], _ s: ((String) -> (mic: Float, sys: Float))? = nil) {
        lock.lock(); defer { lock.unlock() }
        open = apps.map { ($0, pid_t(900_000 + abs($0.hashValue % 1000))) }
        if let s { sound = s }
    }
    /// Abwechselnd reden: 5 s du, 3 s Gegenseite
    static func talking(_ app: String) -> (String) -> (mic: Float, sys: Float) {
        { b in
            let t = Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 8)
            return (t < 4.5 ? 0.2 : 0, b == app && t > 5 && t < 7.5 ? 0.2 : 0)
        }
    }
    static func check(_ ok: Bool, _ what: String) { print(ok ? "PASS: \(what)" : "FAIL: \(what)"); if !ok { failed += 1 } }
    static func wait(_ what: String, _ seconds: Double, _ cond: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if cond() { check(true, what); return }; Thread.sleep(forTimeInterval: 0.2) }
        check(false, what)
    }
    static var call: [String: Any]? {
        (try? Data(contentsOf: dir.appendingPathComponent("state/current-call.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    static var recordings: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("rec").path)) ?? []).sorted() }
    static var processed: [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("processed.txt"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    static func conversation() {
        set([discord], talking(discord))
        Thread.sleep(forTimeInterval: 4)
        check(call == nil, "in den ersten Sekunden keine Frage")
        check(recordings.count == 1, "... aber die Aufnahme laeuft schon mit")
        wait("Gespraech wird gemeldet", 18) { call != nil }
        check(call?["appName"] as? String == "Discord", "mit dem richtigen App-Namen")
        let first = call?["dir"] as? String ?? "-"
        set([])
        wait("Mikro zu: als Pause angezeigt", 5) { call?["idle"] as? Bool == true }
        set([discord])
        wait("Mikro wieder auf: Pause vorbei", 5) { call?["idle"] as? Bool == false }
        check(call?["dir"] as? String == first && recordings.count == 1, "stummgeschaltet und zurueck bleibt EINE Aufnahme")
        set([])
        wait("nach dem Auflegen wird verarbeitet", 16) { processed.count == 1 }
        check(call == nil, "danach ist kein Anruf mehr gemeldet")
        let meta = (try? Data(contentsOf: URL(fileURLWithPath: first + "/meta.json"))).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        check((meta?["callSec"] as? Int ?? 0) > 0, "der Nachlauf ist zum Abschneiden markiert")
    }

    static func declined() {
        set([chrome], talking(chrome))
        wait("Browser-Gespraech wird gemeldet", 22) { call != nil }
        FileManager.default.createFile(atPath: (call?["dir"] as? String ?? "/tmp") + "/abort", contents: nil)
        wait("Nein: Aufnahme sofort weg", 4) { call == nil && recordings.isEmpty }
        Thread.sleep(forTimeInterval: 5)
        check(recordings.isEmpty, "derselbe Anruf wird nicht wieder angefasst")
        set([chrome, whatsapp], talking(whatsapp))
        wait("ein Anruf in einer anderen App kommt trotzdem durch", 22) { call?["appName"] as? String == "WhatsApp" }
    }

    static func quietThings() {
        set([whatsapp]) { _ in (0.2, 0) } // Sprachnachricht aufnehmen
        Thread.sleep(forTimeInterval: 12)
        check(call == nil, "Sprachnachricht: keine Frage")
        set([])
        wait("... und nichts bleibt liegen", 5) { recordings.isEmpty }
        // Vergessener Tab haelt das Mikro, dann kommt ein echter Anruf
        set([chrome]) { _ in (0, 0) }
        Thread.sleep(forTimeInterval: 5)
        set([chrome, whatsapp], talking(whatsapp))
        wait("vergessener Tab stoert den WhatsApp-Anruf nicht", 24) { call?["appName"] as? String == "WhatsApp" }
        check(processed.isEmpty, "nichts davon wurde verarbeitet")
    }

    static func afterReboot() {
        wait("abgebrochene Verarbeitung und gerettetes Gespraech laufen nach", 10) { processed.count == 2 }
        check(Set(processed) == ["2026-01-01_100000_Fertig", "2026-01-01_110000_Discord"], "genau die zwei richtigen")
        check(!recordings.contains("2026-01-01_120000_Chrome"), "nie gemeldete Aufnahme ist verworfen")
        let failedDir = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("failed").path)) ?? []
        check(failedDir == ["2026-01-01_130000_Alt"], "Aufnahme ohne Angaben liegt sichtbar in failed/")
    }

    static func main() throws {
        let fm = FileManager.default, scenario = CommandLine.arguments.dropFirst().first ?? "conversation"
        try fm.createDirectory(at: dir.appendingPathComponent("rec"), withIntermediateDirectories: true)
        if scenario == "reboot" {
            func old(_ n: String, _ files: [String: String]) throws {
                let d = dir.appendingPathComponent("rec/" + n)
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
                for (f, t) in files { try t.write(to: d.appendingPathComponent(f), atomically: true, encoding: .utf8) }
            }
            try old("2026-01-01_100000_Fertig", ["meta.json": "{}"])
            try old("2026-01-01_110000_Discord", ["mic.caf": "x", "session.json": #"{"asked":true,"appName":"Discord","start":"2026-01-01T10:00:00Z"}"#])
            try old("2026-01-01_120000_Chrome", ["mic.caf": "x", "session.json": #"{"asked":false,"appName":"Chrome","start":"2026-01-01T11:00:00Z"}"#])
            try old("2026-01-01_130000_Alt", ["mic.caf": "x"])
        }
        let post = dir.appendingPathComponent("post.sh")
        try "#!/bin/bash\nbasename \"$1\" >> '\(dir.path)/processed.txt'\n".write(to: post, atomically: true, encoding: .utf8)
        let cfg = dir.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: ["apps": [whatsapp, "com.hnc.Discord*", "com.google.Chrome*"], "outDir": dir.path,
                                                    "postScript": post.path, "minSeconds": 3, "stopGraceSeconds": 3,
                                                    "callGraceSeconds": 7, "recoverDelaySeconds": 1]).write(to: cfg)
        Simulation.micUsers = { lock.lock(); defer { lock.unlock() }; return open }
        Simulation.level = { b in lock.lock(); let s = sound; lock.unlock(); return s(b) }
        Thread.detachNewThread {
            switch scenario {
            case "declined": declined()
            case "quiet": quietThings()
            case "reboot": afterReboot()
            default: conversation()
            }
            try? fm.removeItem(at: dir)
            print(failed == 0 ? "Watch loop (\(scenario)): all passed" : "Watch loop (\(scenario)): \(failed) FAILED")
            exit(failed == 0 ? 0 : 1)
        }
        cmdWatch(configPath: cfg.path)
    }
}
