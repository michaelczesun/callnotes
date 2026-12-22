// calltap v1.8.2 — Telefonat-Recorder fuer macOS 14.2+ (Core-Audio Process Tap)
//
// Nimmt bei Anrufen ZWEI getrennte Spuren auf:
//   mic.caf    = Mikrofon (du)
//   system.caf = Audio-Ausgabe der Call-App (Gespraechspartner) — via Process Tap,
//                kein BlackHole/Loopback noetig.
//
// Modi:
//   calltap procs [--watch]            Audio-Prozesse anzeigen (wer nutzt gerade das Mikro?)
//   calltap setup                      TCC-Freigaben (Mikrofon + Systemaudio) einmalig ausloesen
//   calltap record --out DIR [--seconds N] [--bundle ID]   manuelle Aufnahme (Ctrl-C stoppt)
//   calltap watch [--config FILE]      Daemon: erkennt Telefonate (Allowlist), auto Start/Stop,
//                                      ruft danach das Post-Skript (Transkript + Notiz)
//                                      Default-Config: ~/.config/callnotes/config.json
import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation

// MARK: - Fehler + Logging

struct CalltapError: Error, CustomStringConvertible {
    let msg: String
    init(_ m: String) { msg = m }
    var description: String { msg }
}

let logStamp: () -> String = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return { f.string(from: Date()) }
}()

func log(_ s: String) {
    print("[\(logStamp())] \(s)")
    fflush(stdout)
}

// MARK: - CoreAudio Helpers

func caAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector,
                               mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

func processObjects() -> [AudioObjectID] {
    var addr = caAddress(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &list) == noErr else { return [] }
    return list.filter { $0 != kAudioObjectUnknown }
}

func procPID(_ obj: AudioObjectID) -> pid_t {
    var addr = caAddress(kAudioProcessPropertyPID)
    var pid: pid_t = -1
    var size = UInt32(MemoryLayout<pid_t>.size)
    _ = AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &pid)
    return pid
}

func procBundleID(_ obj: AudioObjectID) -> String {
    var addr = caAddress(kAudioProcessPropertyBundleID)
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var value: Unmanaged<CFString>? = nil
    let err = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0)
    }
    guard err == noErr, let v = value?.takeRetainedValue() else { return "" }
    return v as String
}

func procIsRunningInput(_ obj: AudioObjectID) -> Bool {
    var addr = caAddress(kAudioProcessPropertyIsRunningInput)
    var val: UInt32 = 0
    var size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &val) == noErr else { return false }
    return val != 0
}

func processName(_ pid: pid_t) -> String {
    guard pid > 0 else { return "" }
    var buf = [CChar](repeating: 0, count: 1024)
    let n = proc_name(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : ""
}

func defaultOutputDeviceUID() throws -> String {
    var addr = caAddress(kAudioHardwarePropertyDefaultOutputDevice)
    var devID = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
          devID != kAudioObjectUnknown else {
        throw CalltapError("Default-Output-Device nicht lesbar")
    }
    var uidAddr = caAddress(kAudioDevicePropertyDeviceUID)
    var uidVal: Unmanaged<CFString>? = nil
    var usize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let err = withUnsafeMutablePointer(to: &uidVal) { AudioObjectGetPropertyData(devID, &uidAddr, 0, nil, &usize, $0) }
    guard err == noErr, let u = uidVal?.takeRetainedValue() else { throw CalltapError("Device-UID nicht lesbar") }
    return u as String
}

/// Woran macOS die Freigaben festmacht: ad hoc der Hash der Datei, sonst Kennung + Zertifikat.
func signingRequirement() -> String? {
    var code: SecCode?, disk: SecStaticCode?, req: SecRequirement?, text: CFString?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let c = code,
          SecCodeCopyStaticCode(c, [], &disk) == errSecSuccess, let d = disk,
          SecCodeCopyDesignatedRequirement(d, [], &req) == errSecSuccess, let r = req,
          SecRequirementCopyString(r, [], &text) == errSecSuccess else { return nil }
    return text as String?
}

// MARK: - Systemaudio-Recorder (Process Tap -> Aggregate Device -> CAF)

final class SystemAudioRecorder {
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private let queue = DispatchQueue(label: "at.dasgeht.calltap.sys")
    private var _frames: Int64 = 0
    private var _filled: Int64 = 0
    private var origin: UInt64 = 0
    private var _peak: Float = 0
    private var _bufPeaks: [Int: Float] = [:]
    var framesWritten: Int64 { queue.sync { _frames } }
    var filledSeconds: Double { queue.sync { Double(_filled) / (format?.sampleRate ?? 48000) } }
    var peak: Float { queue.sync { _peak } }
    var bufPeaks: [Int: Float] { queue.sync { _bufPeaks } }
    var debug = false
    private var _tickPeak: Float = 0
    // Pegel seit letztem Abruf (fuer Live-Anzeige), setzt sich selbst zurueck
    var levelAndReset: Float {
        queue.sync { let p = _tickPeak; _tickPeak = 0; return p }
    }

    // procs leer = globaler Tap (alles), sonst nur Mixdown dieser Prozesse
    func start(processes procs: [AudioObjectID], outURL: URL, origin: UInt64 = mach_absolute_time()) throws {
        self.origin = origin
        let desc: CATapDescription
        if procs.isEmpty {
            desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        } else {
            desc = CATapDescription(stereoMixdownOfProcesses: procs)
        }
        desc.uuid = UUID()
        desc.name = "calltap"
        desc.muteBehavior = .unmuted
        desc.isPrivate = true

        var tid = AudioObjectID(kAudioObjectUnknown)
        let terr = AudioHardwareCreateProcessTap(desc, &tid)
        guard terr == noErr, tid != kAudioObjectUnknown else {
            throw CalltapError("Systemaudio-Tap verweigert (err \(terr)). Freigabe noetig: Systemeinstellungen > Datenschutz & Sicherheit > Bildschirm- & Systemaudioaufnahme > calltap.")
        }
        tapID = tid

        var fmtAddr = caAddress(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var fsize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tapID, &fmtAddr, 0, nil, &fsize, &asbd) == noErr,
              let fmt = AVAudioFormat(streamDescription: &asbd) else {
            stop()
            throw CalltapError("Tap-Format nicht lesbar")
        }
        format = fmt
        do {
            file = try AVAudioFile(forWriting: outURL, settings: fmt.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: fmt.isInterleaved)
        } catch {
            stop() // sonst leakt der bereits erstellte Tap in coreaudiod (z.B. Platte voll)
            throw error
        }

        // Tap-UID lesen (Fallback: UUID der Description)
        var tapUID = desc.uuid.uuidString
        var uidAddr = caAddress(kAudioTapPropertyUID)
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var uidVal: Unmanaged<CFString>? = nil
        let uidErr = withUnsafeMutablePointer(to: &uidVal) {
            AudioObjectGetPropertyData(tapID, &uidAddr, 0, nil, &uidSize, $0)
        }
        if uidErr == noErr, let u = uidVal?.takeRetainedValue() { tapUID = u as String }
        if debug {
            log("DEBUG tap=\(tapID) uidErr=\(uidErr) tapUID=\(tapUID) descUUID=\(desc.uuid.uuidString)")
            log("DEBUG format: \(asbd.mSampleRate)Hz ch=\(asbd.mChannelsPerFrame) flags=\(asbd.mFormatFlags) interleaved=\(fmt.isInterleaved)")
        }

        // Das Default-Output-Geraet liefert die Clock des Aggregats — ohne echtes
        // Sub-Device bleibt der Tap-Stream stumm.
        let outUID = try defaultOutputDeviceUID()
        if debug { log("DEBUG output device UID=\(outUID)") }
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "calltap-agg",
            kAudioAggregateDeviceUIDKey as String: "at.dasgeht.calltap.agg." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceMainSubDeviceKey as String: outUID,
            kAudioAggregateDeviceSubDeviceListKey as String: [
                [kAudioSubDeviceUIDKey as String: outUID]
            ],
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapUIDKey as String: tapUID,
                 kAudioSubTapDriftCompensationKey as String: true]
            ]
        ]
        var aid = AudioObjectID(kAudioObjectUnknown)
        let aerr = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aid)
        guard aerr == noErr, aid != kAudioObjectUnknown else {
            stop()
            throw CalltapError("Aggregate-Device fehlgeschlagen (err \(aerr))")
        }
        aggID = aid

        var pidOut: AudioDeviceIOProcID?
        let perr = AudioDeviceCreateIOProcIDWithBlock(&pidOut, aggID, queue) { [weak self] _, inInputData, inInputTime, _, _ in
            guard let self, let fmt = self.format, let f = self.file else { return }
            // Manche Apps (Discord) schalten ihre Tonausgabe in Sprechpausen ab, dann kommen
            // hier keine Puffer. Ohne Auffuellen rutscht alles Folgende nach vorn (gemessen:
            // 100 s in 34 Min.) und Antworten stehen im Transkript vor den Fragen.
            let host = inInputTime.pointee.mFlags.contains(.hostTimeValid) ? inInputTime.pointee.mHostTime : mach_absolute_time()
            let gap = Timeline.missingFrames(origin: self.origin, now: host, written: self._frames, rate: fmt.sampleRate)
            if gap > 0 { let n = writeSilence(gap, to: f, format: fmt); self._frames += n; self._filled += n }
            // Das Aggregate kann neben dem Tap auch Input-Streams des Sub-Devices
            // fuehren (z.B. Interface-Eingaenge) — den Tap-Buffer gezielt waehlen:
            // Taps haengen hinter den Device-Streams, also letzter Buffer mit passender Kanalzahl.
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            var chosen: AudioBuffer? = nil
            if abl.count == 1 {
                chosen = abl[0]
            } else {
                for b in abl where b.mNumberChannels == fmt.channelCount { chosen = b }
                if chosen == nil, abl.count > 0 { chosen = abl[abl.count - 1] }
            }
            guard let cb = chosen, cb.mData != nil else { return }
            if self.debug && self._frames == 0 { log("DEBUG ABL buffers=\(abl.count) gewaehlt: ch=\(cb.mNumberChannels) bytes=\(cb.mDataByteSize)") }
            if self.debug {
                for (bi, b) in abl.enumerated() {
                    guard let data = b.mData else { continue }
                    let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
                    let fp = data.assumingMemoryBound(to: Float.self)
                    var mx: Float = 0
                    for i in stride(from: 0, to: n, by: 8) { let v = abs(fp[i]); if v > mx { mx = v } }
                    if mx > self._bufPeaks[bi, default: 0] { self._bufPeaks[bi] = mx }
                }
            }
            var oneABL = AudioBufferList(mNumberBuffers: 1, mBuffers: cb)
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, bufferListNoCopy: &oneABL, deallocator: nil) else { return }
            if let ch = buf.floatChannelData {
                for c in 0..<Int(buf.format.channelCount) {
                    for i in stride(from: 0, to: Int(buf.frameLength), by: 16) {
                        let v = abs(ch[c][i])
                        if v > self._peak { self._peak = v }
                        if v > self._tickPeak { self._tickPeak = v }
                    }
                }
            }
            do { try f.write(from: buf); self._frames += Int64(buf.frameLength) } catch {}
        }
        guard perr == noErr, let p = pidOut else {
            stop()
            throw CalltapError("IOProc fehlgeschlagen (err \(perr))")
        }
        ioProcID = p
        let serr = AudioDeviceStart(aggID, p)
        guard serr == noErr else {
            stop()
            throw CalltapError("AudioDeviceStart fehlgeschlagen (err \(serr))")
        }
    }

    func stop() {
        if let p = ioProcID, aggID != kAudioObjectUnknown {
            AudioDeviceStop(aggID, p)
            usleep(150_000) // HAL ausrollen lassen — Destroy direkt nach Stop kann in coreaudiod deadlocken
            AudioDeviceDestroyIOProcID(aggID, p)
        }
        ioProcID = nil
        if aggID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(aggID)
            aggID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        queue.sync {
            // Ende auffuellen, damit beide Spuren gleich lang sind
            if let f = file, let fmt = format, origin > 0 {
                let gap = Timeline.missingFrames(origin: origin, now: mach_absolute_time(), written: _frames, rate: fmt.sampleRate)
                if gap > 0 { let n = writeSilence(gap, to: f, format: fmt); _frames += n; _filled += n }
            }
            file = nil // flusht + schliesst Datei
        }
    }
}

/// Stille anhaengen; liefert die geschriebenen Frames.
func writeSilence(_ frames: Int64, to file: AVAudioFile, format: AVAudioFormat) -> Int64 {
    let chunk = AVAudioFrameCount(min(frames, Int64(format.sampleRate)))
    guard chunk > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return 0 }
    for b in UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList) {
        if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
    }
    var done: Int64 = 0
    while done < frames {
        buf.frameLength = AVAudioFrameCount(min(Int64(chunk), frames - done))
        do { try file.write(from: buf) } catch { break }
        done += Int64(buf.frameLength)
    }
    return done
}

// MARK: - Mikrofon-Recorder (AVAudioEngine -> CAF)

final class MicRecorder {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    private let lock = NSLock()
    private var _frames: Int64 = 0
    private var _filled: Int64 = 0
    private var origin: UInt64 = 0
    private var format: AVAudioFormat?
    private var _tickPeak: Float = 0
    var framesWritten: Int64 { lock.lock(); defer { lock.unlock() }; return _frames }
    var filledSeconds: Double { lock.lock(); defer { lock.unlock() }; return Double(_filled) / (format?.sampleRate ?? 48000) }
    var levelAndReset: Float {
        lock.lock(); defer { lock.unlock() }
        let p = _tickPeak; _tickPeak = 0; return p
    }

    static func ensurePermission() -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            var ok = false
            let sem = DispatchSemaphore(value: 0)
            AVCaptureDevice.requestAccess(for: .audio) { granted in ok = granted; sem.signal() }
            sem.wait()
            return ok
        default: return false
        }
    }

    func start(outURL: URL, origin: UInt64 = mach_absolute_time()) throws {
        guard MicRecorder.ensurePermission() else {
            throw CalltapError("Keine Mikrofon-Freigabe. Systemeinstellungen > Datenschutz & Sicherheit > Mikrofon > calltap erlauben.")
        }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.sampleRate > 0 else { throw CalltapError("Kein Eingabegeraet gefunden") }
        let f = try AVAudioFile(forWriting: outURL, settings: fmt.settings,
                                commonFormat: .pcmFormatFloat32, interleaved: fmt.isInterleaved)
        lock.lock(); file = f; format = fmt; self.origin = origin; lock.unlock()
        input.installTap(onBus: 0, bufferSize: 4096, format: fmt) { [weak self] buf, when in
            guard let self else { return }
            self.lock.lock()
            if let f = self.file {
                let host = when.isHostTimeValid ? when.hostTime : mach_absolute_time()
                let gap = Timeline.missingFrames(origin: self.origin, now: host, written: self._frames, rate: fmt.sampleRate)
                if gap > 0 { let n = writeSilence(gap, to: f, format: fmt); self._frames += n; self._filled += n }
                do { try f.write(from: buf); self._frames += Int64(buf.frameLength) } catch {}
                if let ch = buf.floatChannelData {
                    for i in stride(from: 0, to: Int(buf.frameLength), by: 16) {
                        let v = abs(ch[0][i])
                        if v > self._tickPeak { self._tickPeak = v }
                    }
                }
            }
            self.lock.unlock()
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        guard origin > 0 else { return } // nie gestartet
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock()
        if let f = file, let fmt = format, origin > 0 {
            let gap = Timeline.missingFrames(origin: origin, now: mach_absolute_time(), written: _frames, rate: fmt.sampleRate)
            if gap > 0 { let n = writeSilence(gap, to: f, format: fmt); _frames += n; _filled += n }
        }
        file = nil
        lock.unlock()
    }
}

// MARK: - Mikro-Nutzer

/// Prozesse, die gerade das Mikrofon offen haben.
func micUsers() -> [(object: AudioObjectID, bundle: String, pid: pid_t)] {
    #if CALLNOTES_TESTING
    if let sim = Simulation.micUsers { return sim().map { (AudioObjectID($0.pid), $0.bundle, $0.pid) } }
    #endif
    return processObjects().filter(procIsRunningInput).map { ($0, procBundleID($0), procPID($0)) }
}

#if CALLNOTES_TESTING
/// Tests ersetzen Apps und Pegel, nicht die Logik (tests/WatchLoopTests.swift).
enum Simulation {
    static var micUsers: (() -> [(bundle: String, pid: pid_t)])?
    static var level: ((_ bundle: String) -> (mic: Float, sys: Float))?
}
#endif

// MARK: - Aufnahme-Session (beide Spuren + meta.json)

final class RecordingSession {
    let dir: URL
    let appBundle: String
    let appName: String
    let started = Date()
    private let sys = SystemAudioRecorder()
    private let mic = MicRecorder()
    var debug = false {
        didSet { sys.debug = debug }
    }

    init(dir: URL, appBundle: String, appName: String) {
        self.dir = dir
        self.appBundle = appBundle
        self.appName = appName
    }

    private var levelsTimer: DispatchSourceTimer?

    // Wann zuletzt auf einer der beiden Spuren etwas zu hoeren war (Rohpegel ueber
    // soundThreshold). Damit stoppt der Watcher Aufnahmen, bei denen eine App das
    // Mikro offen haelt, aber niemand spricht (Browser-Tab haelt Mikro die ganze Nacht).
    var soundThreshold: Float = 0.00316 // -50 dBFS
    // Verdeckt: laeuft mit, ist aber noch nicht als Anruf gemeldet (kein Popup). Wird zur
    // echten Aufnahme, sobald es nach einem Gespraech klingt; der Anfang ist dann dabei.
    var hidden = true
    private var _evidence = CallEvidence()
    var evidence: CallEvidence { soundLock.lock(); defer { soundLock.unlock() }; return _evidence }
    private let soundLock = NSLock()
    private var _lastSound = Date()
    var lastSound: Date { soundLock.lock(); defer { soundLock.unlock() }; return _lastSound }

    func start(tapProcesses: [AudioObjectID]) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        writeSessionFile()
        #if CALLNOTES_TESTING
        if Simulation.level != nil { startLevels(); return }
        #endif
        let origin = mach_absolute_time() // gemeinsamer Nullpunkt beider Spuren
        try sys.start(processes: tapProcesses, outURL: dir.appendingPathComponent("system.caf"), origin: origin)
        do {
            try mic.start(outURL: dir.appendingPathComponent("mic.caf"), origin: origin)
        } catch {
            sys.stop()
            throw error
        }
        startLevels()
    }

    // Fuer den Fall, dass der Mac mitten im Gespraech neu startet: damit laesst sich die
    // Aufnahme danach zuordnen (und eine nie gemeldete wegwerfen).
    func writeSessionFile() {
        let info: [String: Any] = ["app": appBundle, "appName": appName, "asked": !hidden,
                                   "start": ISO8601DateFormatter().string(from: started)]
        if let d = try? JSONSerialization.data(withJSONObject: info) {
            try? d.write(to: dir.appendingPathComponent("session.json"))
        }
    }

    // Live-Pegel beider Spuren fuer die Menueleisten-Anzeige (levels.json im rec-dir)
    private func startLevels() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 0.4, repeating: 0.35)
        let url = dir.appendingPathComponent("levels.json")
        t.setEventHandler { [weak self] in
            guard let self else { return }
            var rawM = self.mic.levelAndReset
            var rawS = self.sys.levelAndReset
            #if CALLNOTES_TESTING
            if let sim = Simulation.level { (rawM, rawS) = sim(self.appBundle) }
            #endif
            self.soundLock.lock()
            self._evidence.feed(mic: rawM, sys: rawS, at: Date().timeIntervalSince(self.started))
            self.soundLock.unlock()
            if rawM > self.soundThreshold || rawS > self.soundThreshold {
                self.soundLock.lock(); self._lastSound = Date(); self.soundLock.unlock()
            }
            if self.hidden { return } // verdeckt: keine Live-Pegel fuer die UI
            // Sprache peakt typ. 0.1-0.4 -> anheben, auf 0..1 begrenzen
            let m = min(Double(rawM) * 3.2, 1.0)
            let s = min(Double(rawS) * 3.2, 1.0)
            let obj: [String: Any] = ["mic": m, "sys": s, "t": Date().timeIntervalSince1970]
            if let d = try? JSONSerialization.data(withJSONObject: obj) {
                try? d.write(to: url)
            }
        }
        t.resume()
        levelsTimer = t
    }

    // endedAt = wann das Gespraech wirklich vorbei war (Mikro zu bzw. letzter Ton). Danach
    // laeuft die Aufnahme noch kurz weiter, falls es weitergeht; die Verarbeitung schneidet
    // diesen Nachlauf ueber callSec wieder ab.
    @discardableResult
    func stopAndFinalize(endedAt: Date? = nil) -> TimeInterval {
        if debug { log("DEBUG sysPeak=\(sys.peak) bufPeaks=\(sys.bufPeaks.sorted(by: { $0.key < $1.key })) sysFrames=\(sys.framesWritten) micFrames=\(mic.framesWritten)") }
        levelsTimer?.cancel()
        levelsTimer = nil
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("levels.json"))
        sys.stop()
        mic.stop()
        let full = Date().timeIntervalSince(started)
        let dur = min(full, max(1, (endedAt ?? Date()).timeIntervalSince(started) + 2))
        let iso = ISO8601DateFormatter()
        var meta: [String: Any] = [
            "app": appBundle,
            "appName": appName,
            "start": iso.string(from: started),
            "end": iso.string(from: Date()),
            "durationSec": Int(dur),
            "sysFrames": sys.framesWritten,
            "micFrames": mic.framesWritten,
            "sysGapSec": Int(sys.filledSeconds),
            "micGapSec": Int(mic.filledSeconds)
        ]
        if full - dur >= 5 { meta["callSec"] = Int(dur) }
        if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: dir.appendingPathComponent("meta.json"))
        }
        return dur
    }
}

// MARK: - Watch-Konfiguration

struct WatchConfig {
    var apps: [String] = []
    var minSeconds = 20
    var stopGraceSeconds = 6
    // In einem laufenden Gespraech ist das Mikro beim Stummschalten oder Neuverbinden kurz zu
    // (gemessen: 7-32 s). Erst nach dieser Pause gilt es als beendet, sonst zerfaellt es in
    // zwei Aufnahmen mit zwei Popups.
    var callGraceSeconds = 40
    var maxHours = 4.0
    // Verdeckte Aufnahme verwerfen, wenn auf beiden Spuren so lange nichts zu hoeren ist (0 = aus)
    var silenceStopSeconds = 60
    // Dasselbe fuer ein erkanntes Gespraech: echte Pausen dauerten bis 4:21 Min.
    var callSilenceStopSeconds = 300
    var recoverDelaySeconds = 60
    var folders: [String] = []           // nur um deren Freigabe beim Start abzufragen
    var silenceThresholdDb = -50.0
    var outDir = "~/CallNotes"
    var postScript = ""
    // "app" = Systemaudio nur der Call-App-Familie (Haupt-App + Helper-Prozesse,
    //         wichtig bei Electron-Apps wie WhatsApp/Discord/Teams, wo ein Helper den Ton spielt)
    // "global" = gesamtes Systemaudio (faengt alles, auch Musik im Hintergrund)
    var tapScope = "app"

    static func load(_ path: String) throws -> WatchConfig {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CalltapError("Config ist kein JSON-Objekt: \(path)")
        }
        var c = WatchConfig()
        c.apps = try RecordingAppList(configuration: obj).enabled
        if let v = obj["minSeconds"] as? Int { c.minSeconds = v }
        if let v = obj["stopGraceSeconds"] as? Int { c.stopGraceSeconds = v }
        if let v = obj["callGraceSeconds"] as? Int { c.callGraceSeconds = max(c.stopGraceSeconds, v) }
        if let v = obj["callSilenceStopSeconds"] as? Int { c.callSilenceStopSeconds = max(0, v) }
        if let v = obj["recoverDelaySeconds"] as? Int { c.recoverDelaySeconds = max(0, v) }
        c.folders = ["notesDir", "audioDir", "mirrorDir"].compactMap { obj[$0] as? String }
        if let v = obj["maxHours"] as? Double { c.maxHours = v }
        if let v = obj["maxHours"] as? Int { c.maxHours = Double(v) }
        if let v = obj["silenceStopSeconds"] as? Int { c.silenceStopSeconds = max(0, v) }
        if let v = obj["silenceThresholdDb"] as? Double { c.silenceThresholdDb = v }
        if let v = obj["silenceThresholdDb"] as? Int { c.silenceThresholdDb = Double(v) }
        if let v = obj["outDir"] as? String { c.outDir = v }
        if let v = obj["postScript"] as? String { c.postScript = v }
        if let v = obj["tapScope"] as? String { c.tapScope = v }
        return c
    }


}

func expand(_ p: String) -> String { (p as NSString).expandingTildeInPath }

// Anzeigename der Call-App fuer Ordner, Notiz-Titel und Push. Vom BASIS-Bundle, nicht
// vom Hilfsprozess mit dem Mikro: sonst hiessen Notizen "Telefonat via renderer"
// (com.hnc.Discord.helper.Renderer) oder "via helper" (com.google.Chrome.helper).
let knownAppNames: [String: String] = [
    "net.whatsapp.WhatsApp": "WhatsApp", "com.hnc.Discord": "Discord", "us.zoom.xos": "Zoom",
    "com.google.Chrome": "Chrome", "com.microsoft.teams2": "Teams", "com.microsoft.teams": "Teams",
    "com.apple.FaceTime": "FaceTime", "com.apple.avconferenced": "FaceTime",
    "com.apple.TelephonyUtilities": "iPhone", "com.apple.Phone": "Telefon", "com.apple.WebKit": "Safari",
    "com.apple.Safari": "Safari", "ru.keepcoder.Telegram": "Telegram",
    "org.whispersystems.signal-desktop": "Signal", "com.brave.Browser": "Brave",
    "org.mozilla.firefox": "Firefox", "com.microsoft.edgemac": "Edge", "company.thebrowser.Browser": "Arc",
]

func shortName(_ bundle: String, pid: pid_t) -> String {
    if !bundle.isEmpty {
        var parts = bundle.split(separator: ".").map(String.init)
        let helperParts: Set<String> = ["helper", "renderer", "gpu", "plugin", "serviceextension"]
        if let cut = parts.firstIndex(where: { helperParts.contains($0.lowercased()) }), cut >= 2 {
            parts = Array(parts.prefix(cut))
        }
        let base = parts.joined(separator: ".")
        if let name = knownAppNames[base] { return name }
        if let name = knownAppNames.first(where: { base.hasPrefix($0.key + ".") })?.value { return name }
        if let last = parts.last { return last }
    }
    let n = processName(pid)
    return n.isEmpty ? "app" : n
}

func dirStamp(_ date: Date) -> String {
    // sekundengenau — zwei Anrufe in derselben Minute duerfen nicht kollidieren
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd_HHmmss"
    return f.string(from: date)
}

// MARK: - Kommandos

func cmdProcs(watchMode: Bool) {
    func dump() {
        let procs = processObjects()
        var lines: [String] = []
        for p in procs {
            let running = procIsRunningInput(p)
            if watchMode && !running { continue }
            let pid = procPID(p)
            let bundle = procBundleID(p)
            let name = processName(pid)
            let b = (bundle.isEmpty ? "(kein bundle)" : bundle).padding(toLength: 44, withPad: " ", startingAt: 0)
            lines.append("\(running ? "🎙️ MIC" : "      ") pid=\(String(pid).padding(toLength: 7, withPad: " ", startingAt: 0)) \(b) \(name)")
        }
        if watchMode {
            print("\u{1B}[2J\u{1B}[H— Prozesse mit aktivem Mikrofon (Ctrl-C beendet) —")
        }
        print(lines.isEmpty ? (watchMode ? "(keins aktiv)" : "(keine Audio-Prozesse)") : lines.joined(separator: "\n"))
    }
    if watchMode {
        while true { dump(); Thread.sleep(forTimeInterval: 1.5) }
    } else {
        dump()
    }
}

func cmdSetup() {
    print("1/2 Mikrofon-Freigabe anfordern …")
    let micOK = MicRecorder.ensurePermission()
    print(micOK ? "   ✅ Mikrofon erlaubt" : "   ❌ Mikrofon NICHT erlaubt -> Systemeinstellungen > Datenschutz & Sicherheit > Mikrofon > calltap")
    print("2/2 Systemaudio-Freigabe anfordern (kurzer Test-Tap) …")
    let rec = SystemAudioRecorder()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("calltap-setup-\(getpid()).caf")
    do {
        try rec.start(processes: [], outURL: tmp)
        Thread.sleep(forTimeInterval: 0.5)
        rec.stop()
        try? FileManager.default.removeItem(at: tmp)
        print("   ✅ Systemaudio erlaubt")
    } catch {
        print("   ❌ Systemaudio NICHT erlaubt: \(error)")
        print("      -> Systemeinstellungen > Datenschutz & Sicherheit > Bildschirm- & Systemaudioaufnahme > calltap aktivieren, dann 'calltap setup' erneut.")
    }
    exit(micOK ? 0 : 1)
}

func cmdRecord(out: String, seconds: Int?, bundle: String?) {
    let dir = URL(fileURLWithPath: expand(out))
    var tapProcs: [AudioObjectID] = []
    var appBundle = "manual"
    var appName = "manuell"
    if let b = bundle {
        let all = processObjects()
        guard let obj = all.first(where: { procBundleID($0) == b }) else {
            log("FEHLER: Kein Audio-Prozess mit Bundle-ID \(b) gefunden (calltap procs zeigt alle).")
            exit(1)
        }
        tapProcs = [obj]
        appBundle = b
        appName = shortName(b, pid: procPID(obj))
    }
    let session = RecordingSession(dir: dir, appBundle: appBundle, appName: appName)
    session.debug = args.contains("--debug")
    do {
        try session.start(tapProcesses: tapProcs)
    } catch {
        log("FEHLER: \(error)")
        exit(1)
    }
    log("Aufnahme laeuft -> \(dir.path) (system.caf + mic.caf). Stoppen: Ctrl-C\(seconds.map { " oder automatisch nach \($0)s" } ?? "")")

    let q = DispatchQueue(label: "at.dasgeht.calltap.ctl")
    let finish: () -> Void = {
        let dur = session.stopAndFinalize()
        log("Aufnahme beendet (\(Int(dur))s).")
        exit(0)
    }
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
        src.setEventHandler(handler: finish)
        src.resume()
        signalSources.append(src)
    }
    if let s = seconds {
        q.asyncAfter(deadline: .now() + .seconds(s), execute: finish)
    }
    dispatchMain()
}

var signalSources: [DispatchSourceSignal] = []

enum OrphanResult { case processed, neverAsked, unknown }

/// Aufnahme ohne meta.json: aus session.json und Dateizeit nachtragen, was fehlt.
func recoverOrphan(_ dir: URL) -> OrphanResult {
    let fm = FileManager.default
    guard let d = try? Data(contentsOf: dir.appendingPathComponent("session.json")),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let start = ISO8601DateFormatter().date(from: o["start"] as? String ?? "") else { return .unknown }
    guard o["asked"] as? Bool == true else { return .neverAsked }
    let mic = dir.appendingPathComponent("mic.caf").path
    let end = (try? fm.attributesOfItem(atPath: mic))?[.modificationDate] as? Date ?? start
    let meta: [String: Any] = ["app": o["app"] ?? "", "appName": o["appName"] ?? "unbekannt",
                               "start": o["start"] ?? "", "end": ISO8601DateFormatter().string(from: end),
                               "durationSec": max(0, Int(end.timeIntervalSince(start))), "recovered": true]
    guard let m = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]),
          (try? m.write(to: dir.appendingPathComponent("meta.json"))) != nil else { return .unknown }
    return .processed
}

func cmdWatch(configPath: String) {
    let cfg: WatchConfig
    do { cfg = try WatchConfig.load(configPath) } catch {
        log("FEHLER Config: \(error)")
        exit(1)
    }
    let listConfigURL = URL(fileURLWithPath: expand(configPath))
    var recordingApps = RecordingAppReload(enabled: cfg.apps)
    var listReadError: String?
    let base = URL(fileURLWithPath: expand(cfg.outDir))
    let recBase = base.appendingPathComponent("rec")
    let stateDir = base.appendingPathComponent("state")
    let currentCallFile = stateDir.appendingPathComponent("current-call.json")
    let micActiveFile = stateDir.appendingPathComponent("mic-active.json")
    try? FileManager.default.createDirectory(at: recBase, withIntermediateDirectories: true)
    // log/ zwingend anlegen — spawnPost leitet nach <outDir>/log/process.log um;
    // fehlt der Ordner, scheitert die Redirection und das Post-Skript laeuft NIE.
    try? FileManager.default.createDirectory(at: base.appendingPathComponent("log"), withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: stateDir.appendingPathComponent("pending"), withIntermediateDirectories: true)
    try? FileManager.default.removeItem(at: currentCallFile) // Reste eines Absturzes
    try? FileManager.default.removeItem(at: micActiveFile)
    // Verwaiste Aufnahmen (rec-dir ohne meta.json: Mac-Neustart oder Absturz mitten im
    // Gespraech). Gemeldete Anrufe werden nach dem Start normal verarbeitet, nie gemeldete
    // verworfen. Ohne session.json (vor 1.8.0) wie bisher nach failed/.
    let failedDir = base.appendingPathComponent("failed")
    try? FileManager.default.createDirectory(at: failedDir, withIntermediateDirectories: true)
    var recovered: [URL] = []
    for entry in (try? FileManager.default.contentsOfDirectory(at: recBase, includingPropertiesForKeys: nil)) ?? [] {
        guard entry.hasDirectoryPath else { continue }
        if FileManager.default.fileExists(atPath: entry.appendingPathComponent("meta.json").path) {
            // Aufnahme fertig, Verarbeitung aber abgebrochen (Neustart). Laeuft sie noch, wartet
            // der zweite Anstoss an der Sperre und findet danach nichts mehr zu tun.
            recovered.append(entry)
            log("Unfertige Verarbeitung wird nachgeholt: \(entry.lastPathComponent)")
            continue
        }
        try? FileManager.default.removeItem(at: entry.appendingPathComponent("levels.json"))
        switch recoverOrphan(entry) {
        case .processed:
            recovered.append(entry)
            log("Aufnahme nach Neustart gerettet -> Verarbeitung folgt: \(entry.lastPathComponent)")
        case .neverAsked:
            try? FileManager.default.removeItem(at: entry)
            log("Verdeckte Aufnahme nach Neustart verworfen (war kein gemeldeter Anruf): \(entry.lastPathComponent)")
        case .unknown:
            try? FileManager.default.moveItem(at: entry, to: failedDir.appendingPathComponent(entry.lastPathComponent))
            log("Verwaiste Aufnahme nach Absturz -> failed/: \(entry.lastPathComponent)")
        }
    }
    let post = expand(cfg.postScript)
    log("callwatch gestartet. Apps: \(cfg.apps.joined(separator: ", ")) | min \(cfg.minSeconds)s | Ende nach \(cfg.callGraceSeconds)s ohne Mikro oder \(max(cfg.silenceStopSeconds, cfg.callSilenceStopSeconds))s ohne Ton | Ausgabe \(base.path)")

    #if !CALLNOTES_TESTING
    // Self-Test beim Start: loest den TCC-Prompt JETZT aus (nicht mitten im ersten
    // Anruf). Bewusst NUR Tap-Create/Destroy — ein voller Aggregate+IOProc-Zyklus
    // im Schnelldurchlauf kann in coreaudiod deadlocken.
    do {
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        d.uuid = UUID()
        d.name = "calltap-selftest"
        d.isPrivate = true
        var tid = AudioObjectID(kAudioObjectUnknown)
        let err = AudioHardwareCreateProcessTap(d, &tid)
        if err == noErr, tid != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tid)
            log("Self-Test: Systemaudio-Tap ok")
        } else {
            log("WARNUNG Self-Test: Tap verweigert (err \(err)) — Systemeinstellungen > Datenschutz & Sicherheit > Bildschirm- & Systemaudioaufnahme > calltap aktivieren")
        }
    }
    if !MicRecorder.ensurePermission() {
        log("WARNUNG: keine Mikrofon-Freigabe — Systemeinstellungen > Datenschutz & Sicherheit > Mikrofon > calltap")
    }
    // Freigaben haengen an der Signatur. Ist sie neu, alle Fenster JETZT holen: Systemaudio
    // fragt erst, wenn ein Tap wirklich laeuft, die Ordner erst nach dem Auflegen. Am
    // 22.12.2026 stand eine Verarbeitung deshalb 38 Minuten.
    let askedFile = stateDir.appendingPathComponent("permissions-asked")
    if let id = signingRequirement(), (try? String(contentsOf: askedFile, encoding: .utf8)) != id {
        log("Neue Signatur — Freigaben werden gesammelt abgefragt")
        let probe = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("calltap-freigabe.caf")
        let tap = SystemAudioRecorder()
        do { try tap.start(processes: [], outURL: probe); Thread.sleep(forTimeInterval: 2) }
        catch { log("WARNUNG Systemaudio-Probe: \(error)") }
        tap.stop()
        try? FileManager.default.removeItem(at: probe)
        let folders = cfg.folders.map(expand)
        DispatchQueue.global().async {   // ein offenes Fenster darf keinen Anruf verhindern
            if !post.isEmpty { _ = try? FileHandle(forReadingFrom: URL(fileURLWithPath: post)).read(upToCount: 1) }
            for f in folders where !f.isEmpty { _ = try? FileManager.default.contentsOfDirectory(atPath: f) }
            try? id.write(to: askedFile, atomically: true, encoding: .utf8)
            log("Freigaben abgefragt")
        }
    }
    #endif

    let q = DispatchQueue(label: "at.dasgeht.calltap.watch")
    var session: RecordingSession? = nil
    var micIdleSince: Date? = nil
    var lastStartError: Date? = nil
    var loggedUnknown = Set<String>()
    var picker = MicPicker()
    // Nach "Nein": diese App bis zum Ende ihres Anrufs nicht erneut anfassen (Wert = seit wann
    // ihr Mikro zu ist). Je App, damit ein abgelehnter Tab keinen anderen Anruf blockiert.
    var declined: [String: Date?] = [:]
    // Nach einem Stille-Stopp haelt dieselbe App das Mikro noch: geht es weiter, ist es
    // derselbe Anruf -> ein schon gegebenes "Ja" gilt weiter.
    var paused: (key: String, confirmed: Bool)? = nil
    var watching: String? = nil               // App, die gerade verdeckt geprueft wird (nur fuers Log)
    var testPids: [pid_t: Bool] = [:]         // Test-Browser erkannt? Je Prozess nur einmal pruefen
    let soundThreshold = Float(pow(10.0, cfg.silenceThresholdDb / 20.0))

    func spawnPost(_ dir: URL) {
        guard !post.isEmpty else { log("Kein postScript konfiguriert — Aufnahme bleibt in \(dir.path)"); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        let logFile = base.appendingPathComponent("log/process.log").path
        p.arguments = ["-c", "nohup /bin/bash '\(post)' '\(dir.path)' >> '\(logFile)' 2>&1 &"]
        do { try p.run() } catch { log("Post-Skript-Start fehlgeschlagen: \(error)") }
    }

    // Alle Audio-Prozesse derselben App-Familie (Haupt-App + .helper-Prozesse) —
    // bei Electron-/Browser-Apps spielt der Call-Ton oft in einem ANDEREN Prozess
    // als dem Mikro-Prozess. Deshalb auf die Basis-Bundle-ID reduzieren (Helper-/
    // Service-Suffixe abschneiden) und die ganze Familie tappen — sonst waere die
    // System-Spur bei Browser-Calls (Google Meet: Mikro in com.google.Chrome.helper,
    // Gegenseite-Ton in com.google.Chrome) stumm.
    func baseBundle(_ bundle: String) -> String {
        let parts = bundle.split(separator: ".").map(String.init)
        var cut = parts.count
        for (i, part) in parts.enumerated() {
            let low = part.lowercased()
            if low == "helper" || low == "serviceextension" || low == "gpu" { cut = i; break }
        }
        // mind. 2 Komponenten behalten (com.google), damit nicht die halbe Welt matcht
        return parts.prefix(max(cut, 2)).joined(separator: ".")
    }

    func isTestProcess(_ pid: pid_t) -> Bool {
        if let known = testPids[pid] { return known }
        if testPids.count > 500 { testPids.removeAll() }
        let t = Automation.isTest(pid: pid)
        testPids[pid] = t
        return t
    }

    func tapTargets(trigger obj: AudioObjectID, bundle: String) -> [AudioObjectID] {
        if cfg.tapScope == "global" { return [] }
        guard !bundle.isEmpty else { return [obj] }
        let base = baseBundle(bundle)
        var family: [AudioObjectID] = []
        for p in processObjects() {
            let b = procBundleID(p)
            if b == base || b.hasPrefix(base + "."), !isTestProcess(procPID(p)) { family.append(p) }
        }
        return family.isEmpty ? [obj] : family
    }

    // Live-Status fuer die CallNotes-Menueleisten-App (Popup "wer ist dran?")
    func writeCurrentCall(_ s: RecordingSession, idle: Bool = false) {
        let info: [String: Any] = [
            "idle": idle,
            "dir": s.dir.path,
            "app": s.appBundle,
            "appName": s.appName,
            "start": ISO8601DateFormatter().string(from: s.started)
        ]
        if let d = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted]) {
            try? d.write(to: currentCallFile, options: .atomic)
        }
    }

    // Live-Mikro-Monitor fuer die Menueleisten-App: WELCHE App nutzt gerade das
    // Mikrofon (auch nicht-gelistete)? Damit sieht man im Panel, was laeuft, und
    // kann eine unbekannte App per Klick in die Aufnahme-Liste holen (Browser-Calls!).
    func writeMicActive(_ app: (bundle: String, name: String, listed: Bool)?, recording: Bool) {
        guard let a = app else { try? FileManager.default.removeItem(at: micActiveFile); return }
        let base = a.bundle.isEmpty ? "" : baseBundle(a.bundle)
        // Anzeigename: letzte Komponente des Basis-Bundles (Chrome, WhatsApp, Discord)
        // statt eines nichtssagenden "helper".
        let display = base.split(separator: ".").last.map(String.init) ?? a.name
        let info: [String: Any] = ["bundle": a.bundle, "base": base, "name": display, "listed": a.listed, "recording": recording]
        if let d = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted]) {
            try? d.write(to: micActiveFile)
        }
    }

    func isConfirmed(_ s: RecordingSession) -> Bool {
        FileManager.default.fileExists(atPath: s.dir.appendingPathComponent("confirmed").path)
    }

    // Gemeldeten Anruf beenden und verarbeiten. endedAt = echtes Gespraechsende.
    func finish(_ s: RecordingSession, reason: String, endedAt: Date? = nil) {
        let confirmed = isConfirmed(s)
        let dur = s.stopAndFinalize(endedAt: endedAt)
        session = nil
        micIdleSince = nil
        try? FileManager.default.removeItem(at: currentCallFile)
        if Int(dur) < cfg.minSeconds, !confirmed { // ein ausdrueckliches "Ja" gilt auch fuer kurze Anrufe
            log("REC ENDE \(s.appBundle) nach \(Int(dur))s (\(reason)) — zu kurz, verworfen")
            try? FileManager.default.removeItem(at: s.dir)
        } else {
            log("REC ENDE \(s.appBundle) nach \(Int(dur))s (\(reason)) -> Verarbeitung startet")
            spawnPost(s.dir)
        }
    }

    // "Nein" aus dem Popup: sofort stoppen, alles loeschen, nichts verarbeiten — und dieselbe
    // App bis zum Ende dieses Anrufs nicht erneut anfassen.
    func discard(_ s: RecordingSession) {
        _ = s.stopAndFinalize()
        session = nil
        micIdleSince = nil
        declined[appKey(s.appBundle, name: s.appName)] = .some(nil)
        try? FileManager.default.removeItem(at: currentCallFile)
        try? FileManager.default.removeItem(at: s.dir)
        log("REC VERWORFEN (\(s.appBundle)) auf Nutzerwunsch — dieser Anruf wird nicht aufgenommen")
    }

    // Verdeckte Aufnahme, die nie nach einem Gespraech klang: spurlos weg.
    func dropHidden(_ s: RecordingSession, why: String?) {
        let e = s.evidence
        let dur = s.stopAndFinalize()
        session = nil
        micIdleSince = nil
        try? FileManager.default.removeItem(at: s.dir)
        if let why {
            log("Kein Gespraech: \(s.appName) nach \(Int(dur))s (\(why); du \(e.own)s, Gegenseite \(e.remote)s zu hoeren) — nichts gespeichert")
        }
    }

    func appKey(_ bundle: String, name: String) -> String { bundle.isEmpty ? name : baseBundle(bundle) }

    func startHidden(_ c: MicCandidate, object: AudioObjectID) {
        if let le = lastStartError, Date().timeIntervalSince(le) < 60 { return } // kein Prompt-/Fehler-Sturm
        let name = shortName(c.bundle, pid: c.pid)
        let dir = recBase.appendingPathComponent(dirStamp(Date()) + "_" + name)
        let s = RecordingSession(dir: dir, appBundle: c.bundle, appName: name)
        s.soundThreshold = soundThreshold
        do {
            try s.start(tapProcesses: tapTargets(trigger: object, bundle: c.bundle))
            session = s
            if watching != c.key {
                watching = c.key
                log("Mikro offen: \(name) — hoere mit, ob es ein Gespraech ist")
            }
        } catch {
            try? FileManager.default.removeItem(at: dir)
            lastStartError = Date()
            log("REC START FEHLER (\(c.bundle)): \(error)")
        }
    }

    // Klingt nach Gespraech: jetzt als Anruf melden (Popup). Der Anfang ist schon in der Aufnahme.
    func announce(_ s: RecordingSession, key: String) {
        s.hidden = false
        s.writeSessionFile()
        if let p = paused, p.key == key, p.confirmed {
            FileManager.default.createFile(atPath: s.dir.appendingPathComponent("confirmed").path, contents: nil)
        }
        paused = nil
        watching = nil
        writeCurrentCall(s)
        log("REC START \(s.appBundle.isEmpty ? s.appName : s.appBundle) (Gespraech erkannt nach \(Int(Date().timeIntervalSince(s.started)))s) -> \(s.dir.path)")
    }

    let timer = DispatchSource.makeTimerSource(queue: q)
    timer.schedule(deadline: .now() + 1, repeating: 2.0)
    timer.setEventHandler {
        let now = Date()
        // Abbruch-Wunsch der UI? (Marker-Datei im Aufnahme-Ordner)
        if let s = session, FileManager.default.fileExists(atPath: s.dir.appendingPathComponent("abort").path) {
            discard(s)
        }

        do {
            if try recordingApps.reload(from: listConfigURL, isRecording: session.map { !$0.hidden } ?? false) {
                loggedUnknown.removeAll()
                lastStartError = nil
                log("Anruf-Liste aktualisiert: \(recordingApps.enabled.joined(separator: ", "))")
            }
            if session == nil { listReadError = nil }
        } catch {
            let message = error.localizedDescription
            if listReadError != message { log("WARNUNG: Anruf-Liste nicht geladen: \(message)") }
            listReadError = message
        }

        // Wer hat gerade das Mikro offen?
        var candidates: [MicCandidate] = []
        var objects: [pid_t: AudioObjectID] = [:]
        var micApp: (bundle: String, name: String, listed: Bool)? = nil
        for (p, bundle, pid) in micUsers() {
            // Nie auf sich selbst triggern — direkt gestartete Binaries haben in
            // CoreAudio KEINE Bundle-ID, deshalb zusaetzlich der Prozessname.
            if bundle == "at.dasgeht.calltap" || processName(pid) == "calltap" { continue }
            if isTestProcess(pid) {
                if loggedUnknown.insert("test-\(pid)").inserted {
                    log("Test-Browser ignoriert: \(bundle.isEmpty ? processName(pid) : bundle) (Prozess \(pid))")
                }
                continue
            }
            let listed = recordingApps.matches(bundle)
            // Erste mikro-aktive App fuer den Live-Monitor merken; eine gelistete App hat Vorrang.
            if micApp == nil || (listed && !(micApp?.listed ?? true)) {
                micApp = (bundle, shortName(bundle, pid: pid), listed)
            }
            if listed {
                candidates.append(MicCandidate(key: appKey(bundle, name: shortName(bundle, pid: pid)), bundle: bundle, pid: pid))
                objects[pid] = p
            } else if session == nil {
                let key = bundle.isEmpty ? "pid-\(pid)" : bundle
                if loggedUnknown.insert(key).inserted {
                    log("INFO: Mikro aktiv bei nicht gelisteter App: \(key) (\(processName(pid))) — falls Telefonate darueber laufen, in callwatch.json bei 'apps' ergaenzen")
                }
            }
        }
        writeMicActive(micApp, recording: session.map { !$0.hidden } ?? false)

        // Nach "Nein": erst wieder scharf, wenn das Mikro dieser App laenger zu ist als bei
        // einem kurzen Stummschalten (sonst kaeme mitten im selben Anruf die naechste Frage).
        for (key, idle) in declined {
            if candidates.contains(where: { $0.key == key }) {
                declined[key] = .some(nil)
            } else if let since = idle {
                if now.timeIntervalSince(since) >= Double(cfg.callGraceSeconds) {
                    declined[key] = nil
                    log("Sperre nach Nein aufgehoben (\(key)) — naechster Anruf wird wieder erkannt")
                }
            } else {
                declined[key] = .some(now)
            }
        }

        let runningKey = session.map { appKey($0.appBundle, name: $0.appName) }
        let running = session.map {
            MicPicker.Running(key: runningKey ?? "", asked: !$0.hidden,
                              heardRemote: $0.evidence.remote >= CallEvidence.remoteNeeded, started: $0.started)
        }
        let choice = picker.pick(candidates, running: running, declined: Set(declined.keys), now: now)
        if let p = paused, !candidates.contains(where: { $0.key == p.key }) { paused = nil }

        // Noch nicht gemeldet: pruefen, verwerfen oder melden
        if let s = session, s.hidden, let key = runningKey {
            let age = now.timeIntervalSince(s.started)
            guard let c = choice, c.key == key else {
                let gone = !candidates.contains { $0.key == key }
                dropHidden(s, why: gone ? "Mikro wieder zu" : nil)
                if gone { watching = nil }
                if let c = choice, let o = objects[c.pid] { startHidden(c, object: o) }
                return
            }
            let quietFor = now.timeIntervalSince(s.lastSound)
            if s.evidence.looksLikeCall(browser: isBrowser(key)) {
                announce(s, key: key)
            } else if cfg.silenceStopSeconds > 0, quietFor >= Double(cfg.silenceStopSeconds) {
                dropHidden(s, why: nil) // still: neu ansetzen, Platte bleibt frei
            } else if age > (s.evidence.own >= 60 ? 3600 : 900) {
                dropHidden(s, why: "zu lange ohne Gegenseite")
            }
            return
        }

        // Gemeldeter Anruf laeuft
        if let s = session, let key = runningKey {
            if choice != nil {
                if micIdleSince != nil { writeCurrentCall(s) }
                micIdleSince = nil
                let stop = max(cfg.silenceStopSeconds, cfg.callSilenceStopSeconds)
                if cfg.silenceStopSeconds > 0, now.timeIntervalSince(s.lastSound) >= Double(stop) {
                    let confirmed = isConfirmed(s)
                    finish(s, reason: "\(stop)s nichts zu hoeren", endedAt: s.lastSound)
                    paused = (key, confirmed)
                    log("Mikro bleibt bei \(s.appName) offen, aber ohne Ton -> hoere verdeckt weiter mit")
                } else if now.timeIntervalSince(s.started) > cfg.maxHours * 3600 {
                    let confirmed = isConfirmed(s)
                    finish(s, reason: "Maximaldauer erreicht")
                    paused = (key, confirmed)
                }
                return
            }
            if micIdleSince == nil { micIdleSince = now; writeCurrentCall(s, idle: true) }
            // Wartet schon der naechste Anruf in einer anderen App, nicht auf Fortsetzung hoffen.
            let other = candidates.contains { $0.key != key && declined[$0.key] == nil }
            let grace = other ? cfg.stopGraceSeconds : cfg.callGraceSeconds
            if let i = micIdleSince, now.timeIntervalSince(i) >= Double(grace) {
                finish(s, reason: "Anruf beendet", endedAt: i)
            }
            return
        }

        if let c = choice, let o = objects[c.pid] { startHidden(c, object: o) } else if candidates.isEmpty { watching = nil }
    }
    timer.resume()

    // Nach einem Neustart gerettete Anrufe: kurz warten, bis die externe Platte da ist.
    for (i, dir) in recovered.enumerated() {
        q.asyncAfter(deadline: .now() + .seconds(cfg.recoverDelaySeconds + i)) { spawnPost(dir) }
    }

    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
        src.setEventHandler {
            if let s = session {
                if s.hidden { dropHidden(s, why: "callwatch gestoppt") } else { finish(s, reason: "callwatch gestoppt", endedAt: micIdleSince) }
            }
            log("callwatch beendet.")
            exit(0)
        }
        src.resume()
        signalSources.append(src)
    }
    dispatchMain()
}

// MARK: - Main

func usage() -> Never {
    print("""
    calltap v1.8.2 — Telefonat-Recorder (2 Spuren: Mikro + Systemaudio der Call-App)

    Nutzung:
      calltap procs [--watch]                     Audio-Prozesse (wer nutzt das Mikro?)
      calltap setup                               TCC-Freigaben einmalig ausloesen
      calltap record --out DIR [--seconds N] [--bundle ID]
      calltap watch [--config FILE]               Default: ~/.config/callnotes/config.json
    """)
    exit(1)
}

let args = Array(CommandLine.arguments.dropFirst())

#if !CALLNOTES_TESTING
@main
#endif
struct CalltapMain {
    static func main() {
        // Doppelklick im Finder (keine Argumente, kein Terminal): calltap ist der
        // unsichtbare Recorder — stattdessen die CallNotes-Oberflaeche oeffnen.
        if args.isEmpty && isatty(0) == 0 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-b", "at.dasgeht.callnotes"]
            try? p.run()
            exit(0)
        }
        guard let cmd = args.first else { usage() }

        func flagValue(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }

        switch cmd {
        case "procs":
            cmdProcs(watchMode: args.contains("--watch"))
        case "setup":
            cmdSetup()
        case "record":
            guard let out = flagValue("--out") else { usage() }
            cmdRecord(out: out, seconds: flagValue("--seconds").flatMap { Int($0) }, bundle: flagValue("--bundle"))
        case "watch":
            cmdWatch(configPath: flagValue("--config") ?? "~/.config/callnotes/config.json")
        default:
            usage()
        }
    }
}
