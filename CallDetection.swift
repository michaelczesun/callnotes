// CallDetection.swift — entscheidet, WANN aus "eine App nutzt das Mikrofon" ein Anruf wird.
// Reine Logik ohne CoreAudio, damit sie testbar ist (tests/run-call-detection.sh).
//
// Hintergrund (22.12.2026): bis 1.7.0 galt jeder Mikro-Zugriff einer gelisteten App sofort
// als Anruf. Das Popup kam deshalb auch bei Test-Browsern, Sprachnachrichten und Tabs, die
// nur das Mikro offen halten. Jetzt laeuft jede Aufnahme erst verdeckt mit; gefragt wird,
// sobald es nach einem Gespraech klingt. Der Anfang ist dann trotzdem dabei. Klingt es nie
// danach, wird nichts gespeichert.
import Darwin
import Foundation

// MARK: - Klingt es nach einem Gespraech?

/// Zaehlt pro Sekunde, wer zu hoeren war. Kalibriert an 68 echten Aufnahmen (40 Gespraeche,
/// 28 andere): 0 Gespraeche verpasst, 5 unnoetige Fragen statt 28.
struct CallEvidence {
    /// Spitzenpegel, ab dem eine Sekunde als "zu hoeren" gilt (-45 dBFS). Manche Mikros kommen
    /// sehr leise an: mit -35 dB wurden 7 echte Anrufe verpasst.
    static let audible: Float = 0.00562
    static let ownAloneNeeded = 4
    static let remoteNeeded = 2
    /// Notnagel: so lange Mikro offen und so viel gesprochen -> auch ohne saubere Trennung fragen.
    static let fallbackAfter = 300
    static let fallbackOwn = 20

    private(set) var own = 0        // Sekunden mit eigener Stimme
    private(set) var ownAlone = 0   // ... waehrend die Gegenseite still war (kein Lautsprecher-Echo)
    private(set) var remote = 0     // Sekunden mit Gegenseite
    private(set) var seconds = 0

    private var bins: [(mic: Bool, sys: Bool)] = []  // letzte zwei abgeschlossene Sekunden
    private var current = 0
    private var mic: Float = 0
    private var sys: Float = 0

    /// Pegel seit dem letzten Aufruf; `at` = Sekunden seit Aufnahmebeginn.
    mutating func feed(mic m: Float, sys s: Float, at t: TimeInterval) {
        let sec = Int(t)
        while current < sec { closeSecond() }
        mic = max(mic, m)
        sys = max(sys, s)
    }

    private mutating func closeSecond() {
        let bin = (mic: mic > Self.audible, sys: sys > Self.audible)
        if bin.mic { own += 1 }
        if bin.sys { remote += 1 }
        // Die vorige Sekunde ist erst jetzt beurteilbar: Nachbarn auf beiden Seiten bekannt.
        if let last = bins.last, last.mic, !last.sys, !bin.sys, !(bins.count > 1 && bins[bins.count - 2].sys) {
            ownAlone += 1
        }
        bins.append(bin)
        if bins.count > 2 { bins.removeFirst() }
        mic = 0; sys = 0
        current += 1
        seconds = current
    }

    /// Browser halten das Mikro auch ohne Anruf offen (Diktat, Tests, vergessene Tabs):
    /// dort muss die Gegenseite in jedem Fall zu hoeren gewesen sein.
    func looksLikeCall(browser: Bool) -> Bool {
        if ownAlone >= Self.ownAloneNeeded && remote >= Self.remoteNeeded { return true }
        guard seconds >= Self.fallbackAfter, own >= Self.fallbackOwn else { return false }
        return !browser || remote >= Self.remoteNeeded
    }
}

func isBrowser(_ base: String) -> Bool {
    let browsers = ["com.google.Chrome", "com.apple.Safari", "com.apple.WebKit", "org.mozilla.firefox",
                    "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
                    "org.chromium.Chromium", "com.operasoftware.Opera", "com.vivaldi.Vivaldi"]
    return browsers.contains { base == $0 || base.hasPrefix($0 + ".") }
}

// MARK: - Welche App?

struct MicCandidate: Equatable {
    let key: String     // Basis-Bundle der App (com.google.Chrome), sonst Prozessname
    let bundle: String  // Bundle des Prozesses, der das Mikro haelt
    let pid: pid_t
}

/// Mehrere Apps koennen das Mikro gleichzeitig halten (vergessener Browser-Tab + WhatsApp-Anruf).
/// Frueher gewann einfach die erste in der Prozessliste.
struct MicPicker {
    struct Running {
        let key: String
        let asked: Bool        // Anruf schon gemeldet -> dabei bleiben
        let heardRemote: Bool  // Gegenseite schon gehoert -> das ist die richtige App
        let started: Date
    }
    static let retryOther: TimeInterval = 20

    private var since: [String: Date] = [:]
    private var tried: [String: Date] = [:]

    mutating func pick(_ all: [MicCandidate], running: Running?, declined: Set<String>, now: Date) -> MicCandidate? {
        let keys = Set(all.map(\.key))
        since = since.filter { keys.contains($0.key) }
        for k in keys where since[k] == nil { since[k] = now }
        let usable = all.filter { !declined.contains($0.key) }
        func newest(_ c: [MicCandidate]) -> MicCandidate? {
            c.max { (since[$0.key] ?? .distantPast) < (since[$1.key] ?? .distantPast) }
        }
        guard let r = running else {
            let c = newest(usable)
            if let c { tried[c.key] = now }
            return c
        }
        let own = usable.first { $0.key == r.key }
        if r.asked { return own }
        let others = usable.filter { $0.key != r.key }
        guard let own else {
            let c = newest(others)
            if let c { tried[c.key] = now }
            return c
        }
        if r.heardRemote || others.isEmpty { return own }
        // Noch keine Gegenseite: eine spaeter dazugekommene App ist wahrscheinlicher der Anruf ...
        if let n = newest(others), let s = since[n.key], s > r.started { tried[n.key] = now; return n }
        // ... sonst reihum probieren, bis bei einer die Gegenseite zu hoeren ist.
        if now.timeIntervalSince(r.started) >= Self.retryOther,
           let n = others.min(by: { (tried[$0.key] ?? .distantPast) < (tried[$1.key] ?? .distantPast) }) {
            tried[n.key] = now
            return n
        }
        return own
    }
}

// MARK: - Test-Browser (KI-Tests, Puppeteer, Playwright)

/// Ein per Skript gestarteter Browser ist nie ein Anruf. Erkennbar am Startbefehl des
/// Hauptprozesses oder daran, dass ihn eine KI-Sitzung gestartet hat.
enum Automation {
    static let flags = ["--headless", "--enable-automation", "--use-fake-device-for-media-stream",
                        "--use-fake-ui-for-media-stream", "--remote-debugging-pipe"]
    static let paths = ["chrome-headless-shell", "Chrome for Testing", "/ms-playwright/", "/puppeteer/"]
    static let starters: Set<String> = ["claude", "codex", "opencode", "chromedriver", "geckodriver", "safaridriver"]

    static func isTest(arguments: [String]) -> Bool {
        guard let exe = arguments.first else { return false }
        if paths.contains(where: { exe.contains($0) }) { return true }
        if starters.contains((exe as NSString).lastPathComponent) { return true }
        return arguments.dropFirst().contains { a in flags.contains { a == $0 || a.hasPrefix($0 + "=") } }
    }

    /// Prozess und seine Vorfahren pruefen (das Mikro haelt ein Helper, die Schalter hat der Hauptprozess).
    static func isTest(pid: pid_t, info: (pid_t) -> (parent: pid_t, arguments: [String])? = processInfo) -> Bool {
        var p = pid
        for _ in 0..<10 {
            guard p > 1, let i = info(p) else { return false }
            if isTest(arguments: i.arguments) { return true }
            p = i.parent
        }
        return false
    }

    static func processInfo(_ pid: pid_t) -> (parent: pid_t, arguments: [String])? {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0 else { return nil }
        return (kp.kp_eproc.e_ppid, arguments(pid))
    }

    /// Startbefehl ueber KERN_PROCARGS2: argc, Programmpfad, Nullbytes, dann argv.
    static func arguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
        var parts: [String] = []
        var i = 4
        func next() -> String {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            return String(decoding: buf[start..<i], as: UTF8.self)
        }
        let exe = next()
        while i < size, buf[i] == 0 { i += 1 }
        while parts.count < argc, i < size { parts.append(next()); i += 1 }
        // argv[0] ist frei waehlbar, der echte Programmpfad nicht
        return [exe] + parts.dropFirst()
    }
}

// MARK: - Zeitachse

/// Wie viele Frames fehlen bis zur Uhrzeit `now`? mach-Zeit statt Datum: sie steht im
/// Ruhezustand des Macs, sonst wuerde nach dem Aufwachen stundenlang Stille geschrieben.
enum Timeline {
    static let tolerance = 0.25 // s; kleinere Abweichungen sind normales Puffer-Zittern

    static let secondsPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1_000_000_000
    }()

    static func missingFrames(origin: UInt64, now: UInt64, written: Int64, rate: Double,
                              tick: Double = secondsPerTick) -> Int64 {
        guard origin > 0, now > origin, rate > 0 else { return 0 }
        let missing = Double(now - origin) * tick - Double(written) / rate
        return missing > tolerance ? Int64(missing * rate) : 0
    }
}
