import Foundation

// Wann ist ein Mikro-Zugriff ein Anruf? (CallDetection.swift)
@main struct CallDetectionTests {
    static var failed = 0
    static func check(_ ok: Bool, _ what: String) {
        print(ok ? "PASS: \(what)" : "FAIL: \(what)")
        if !ok { failed += 1 }
    }

    /// Sekundenmuster: m = du, s = Gegenseite, b = beide, . = still
    static func evidence(_ pattern: String) -> CallEvidence {
        var e = CallEvidence()
        for (i, c) in pattern.enumerated() {
            for step in 0..<3 {
                e.feed(mic: "mb".contains(c) ? 0.1 : 0.0005, sys: "sb".contains(c) ? 0.1 : 0, at: Double(i) + Double(step) * 0.33)
            }
        }
        e.feed(mic: 0, sys: 0, at: Double(pattern.count)) // letzte Sekunde abschliessen
        return e
    }
    static func rep(_ s: String, _ n: Int) -> String { String(repeating: s, count: n) }

    static func main() {
        // --- Klingt es nach einem Gespraech? ---
        check(evidence("ss..mmmmm.ss..").looksLikeCall(browser: true), "normales Gespraech wird erkannt")
        check(evidence("ss..mmmmm.ss..").looksLikeCall(browser: false), "... auch in einer Telefon-App")
        check(!evidence(rep("m", 60)).looksLikeCall(browser: false), "Sprachnachricht aufnehmen (nur du) ist kein Anruf")
        check(!evidence("." + rep("s", 60) + ".").looksLikeCall(browser: false), "Sprachnachricht abhoeren (nur Gegenseite) ist kein Anruf")
        check(!evidence("." + rep("b", 60) + ".").looksLikeCall(browser: false), "Lautsprecher-Echo zaehlt nicht als eigene Stimme")
        check(!evidence(rep(".", 200)).looksLikeCall(browser: true), "offenes, stilles Mikro ist kein Anruf")
        check(!evidence(rep("m...", 100)).looksLikeCall(browser: true), "Diktat im Browser: auch nach 6 Min. keine Frage")
        check(evidence(rep("m...", 100)).looksLikeCall(browser: false), "Telefon-App, 5 Min. gesprochen, Gegenseite fehlt: lieber fragen")
        check(!evidence(rep("m...", 60)).looksLikeCall(browser: false), "... aber nicht schon nach 4 Min.")
        check(!evidence("s.mm.s").looksLikeCall(browser: true), "2 s eigene Stimme reichen nicht")
        check(isBrowser("com.google.Chrome") && isBrowser("com.apple.WebKit.GPU") && !isBrowser("com.hnc.Discord"), "Browser werden als Browser erkannt")

        // --- Welche App? ---
        let chrome = MicCandidate(key: "com.google.Chrome", bundle: "com.google.Chrome.helper", pid: 10)
        let wa = MicCandidate(key: "net.whatsapp.WhatsApp", bundle: "net.whatsapp.WhatsApp", pid: 20)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func run(_ k: String, asked: Bool = false, remote: Bool = false, at: Double) -> MicPicker.Running {
            .init(key: k, asked: asked, heardRemote: remote, started: t0.addingTimeInterval(at))
        }
        var p = MicPicker()
        check(p.pick([chrome], running: nil, declined: [], now: t0) == chrome, "einzige App wird gewaehlt")
        check(p.pick([chrome, wa], running: run(chrome.key, at: 0), declined: [], now: t0.addingTimeInterval(600)) == wa,
              "vergessener Tab haelt das Mikro, dann kommt ein WhatsApp-Anruf: WhatsApp gewinnt")
        check(p.pick([chrome, wa], running: run(wa.key, remote: true, at: 600), declined: [], now: t0.addingTimeInterval(700)) == wa,
              "ist die Gegenseite zu hoeren, bleibt es bei dieser App")
        check(p.pick([chrome, wa], running: run(wa.key, asked: true, at: 600), declined: [], now: t0.addingTimeInterval(700)) == wa,
              "gemeldeter Anruf wird nicht gewechselt")
        check(p.pick([chrome], running: run(wa.key, asked: true, at: 600), declined: [], now: t0.addingTimeInterval(700)) == nil,
              "gemeldeter Anruf endet, obwohl eine andere App das Mikro haelt")
        var d = MicPicker()
        check(d.pick([chrome, wa], running: nil, declined: [chrome.key], now: t0) == wa, "abgelehnter Tab blockiert keinen anderen Anruf")
        check(d.pick([chrome], running: nil, declined: [chrome.key], now: t0) == nil, "nach Nein bleibt dieselbe App still")
        var q = MicPicker()
        let first = q.pick([chrome, wa], running: nil, declined: [], now: t0)!
        let second = q.pick([chrome, wa], running: run(first.key, at: 0), declined: [], now: t0.addingTimeInterval(21))!
        check(first != second, "keine Gegenseite nach 20 s: die andere App wird probiert")
        check(q.pick([chrome, wa], running: run(second.key, at: 21), declined: [], now: t0.addingTimeInterval(25)) == second, "... ohne hin und her zu springen")

        // --- Test-Browser ---
        let real = ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"]
        check(!Automation.isTest(arguments: real), "normaler Chrome ist kein Test")
        check(!Automation.isTest(arguments: real + ["--restart", "--profile-directory=Default"]), "... auch nicht mit normalen Schaltern")
        check(Automation.isTest(arguments: real + ["--headless=new"]), "headless = Test")
        check(Automation.isTest(arguments: real + ["--use-fake-device-for-media-stream"]), "Schein-Mikrofon = Test")
        check(Automation.isTest(arguments: ["/x/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"]), "Chrome for Testing = Test")
        let tree: [pid_t: (parent: pid_t, arguments: [String])] = [
            30: (31, ["/x/Google Chrome Helper", "--type=utility"]), 31: (32, real), 32: (33, ["/bin/zsh"]), 33: (1, ["/Users/x/.local/bin/claude"]),
            40: (41, ["/x/Google Chrome Helper", "--type=utility"]), 41: (1, real),
            50: (51, ["/x/Google Chrome Helper"]), 51: (52, real + ["--headless"]), 52: (1, ["/usr/bin/node"]),
        ]
        check(Automation.isTest(pid: 30) { tree[$0] }, "von einer KI-Sitzung gestarteter Browser = Test")
        check(!Automation.isTest(pid: 40) { tree[$0] }, "von dir gestarteter Browser = kein Test")
        check(Automation.isTest(pid: 50) { tree[$0] }, "Schalter stehen am Hauptprozess, nicht am Helfer")
        let me = Automation.processInfo(getpid())
        check(me?.parent == getppid() && me?.arguments.first?.contains("call-detection") == true, "Startbefehl echter Prozesse ist lesbar")

        // --- Zeitachse ---
        let tick = 0.001 // 1 Tick = 1 ms
        check(Timeline.missingFrames(origin: 1000, now: 2000, written: 48000, rate: 48000, tick: tick) == 0, "keine Luecke, nichts auffuellen")
        check(Timeline.missingFrames(origin: 1000, now: 2100, written: 48000, rate: 48000, tick: tick) == 0, "0,1 s Zittern wird ignoriert")
        check(Timeline.missingFrames(origin: 1000, now: 12000, written: 48000, rate: 48000, tick: tick) == 480_000, "10 s Pause ohne Ton werden aufgefuellt")
        check(Timeline.missingFrames(origin: 1000, now: 900, written: 0, rate: 48000, tick: tick) == 0, "Zeitstempel vor dem Start: nichts tun")

        print(failed == 0 ? "All call-detection tests passed" : "\(failed) FAILED")
        exit(failed == 0 ? 0 : 1)
    }
}
