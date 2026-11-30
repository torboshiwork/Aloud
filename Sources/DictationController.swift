import Foundation
import AppKit
import Combine
import Carbon.HIToolbox
import ApplicationServices

/// Visual processing stage — drives the floating status overlay
enum Stage: Equatable {
    case idle
    case recording
    case transcribing
    case correcting
    case done(String)
    case error(String)
}

/// Orchestrates everything: record → transcribe (cloud/local) → correct (LLM) → paste into focused app
class DictationController: ObservableObject {
    @Published var isRecording = false
    @Published var status = ""
    @Published var stage: Stage = .idle
    @Published var useCloudSTT = true
    /// On by default since qwen3.8-27b on Groq: ~0.25 s on a short take, ~0.5 s on a long
    /// one, and it only touches misheard words — anything bigger is thrown away by the
    /// guard in TextCorrectionService. Toggle it in the menu bar.
    /// Remembered across launches — it used to reset on every reinstall, silently turning
    /// correction back on after the user had switched it off.
    @Published var useCorrection = UserDefaults.standard.object(forKey: "useCorrection") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useCorrection, forKey: "useCorrection") }
    }
    @Published var language = UserDefaults.standard.string(forKey: "language") ?? "th" {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }

    let recorder = AudioRecorder()
    private let whisper = WhisperService()
    private let cloud = CloudTranscriptionService()
    private let correction = TextCorrectionService()
    private var queue = TakeQueue()
    private var cancellables = Set<AnyCancellable>()
    /// App in front when each take began, oldest first, so its text can't land somewhere else.
    private var target: pid_t?
    private var finishedTargets: [pid_t?] = []
    /// What the overlay had to say while a newer take was recording over it.
    private var deferredNotice: Stage?
    /// The last few results, newest first. In memory only: nothing the user said goes to disk.
    private(set) var recent: [String] = []

    init() {
        recorder.$recordedFileURL
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] url in
                guard let self = self else { return }
                self.process(url, target: self.finishedTargets.isEmpty ? nil : self.finishedTargets.removeFirst())
            }
            .store(in: &cancellables)
    }

    private let maxRecordingSeconds: TimeInterval = 600
    private var takeID = 0

    func toggle() { recorder.isRecording && !stopping ? stop() : start() }

    func start() {
        // A press during the tail must not vanish: end the old take now and start the new one.
        if pendingTail != nil { pendingTail?.cancel(); finishStop() }
        guard !recorder.isRecording else { return }
        recorder.startRecording()
        isRecording = recorder.isRecording
        if isRecording {
            target = NSWorkspace.shared.frontmostApplication?.processIdentifier
            status = "Listening…"
            stage = .recording
            // A latched (double-tap) take has no hand on the key to end it. Groq refuses a
            // file past ~13 min and the whole take would be lost, so stop well before that.
            takeID += 1
            let id = takeID
            DispatchQueue.main.asyncAfter(deadline: .now() + maxRecordingSeconds) { [weak self] in
                guard let self = self, self.takeID == id, self.recorder.isRecording else { return }
                DebugLog.log("⏱ \(Int(self.maxRecordingSeconds / 60)) min limit — stopping")
                self.stop()
            }
        } else {
            notify(.error("Microphone unavailable"), status: "❌ Microphone unavailable")
        }
    }

    /// The last syllable is still being spoken when the key comes up, so cutting the tap at
    /// that instant clips it. Keep capturing briefly — the UI already says it stopped.
    private let tailSeconds: TimeInterval = 0.3
    private var stopping = false
    private var pendingTail: DispatchWorkItem?

    func stop() {
        guard recorder.isRecording, !stopping else { return }
        stopping = true
        // Logged here, at the key release, so the gap to the "⏹ stop" line is the tail itself.
        // Without it the tail is invisible: both the release and the stop fold into one number.
        DebugLog.log("⏸ key up · holding \(Int(tailSeconds * 1000))ms tail")
        isRecording = false
        status = "⏳ Processing…"
        stage = .transcribing
        let tail = DispatchWorkItem { [weak self] in self?.finishStop() }
        pendingTail = tail
        DispatchQueue.main.asyncAfter(deadline: .now() + tailSeconds, execute: tail)
    }

    /// Drop the take being recorded. Takes already sent keep going: they were finished on purpose.
    func cancel() {
        guard recorder.isRecording else { return }
        pendingTail?.cancel()
        pendingTail = nil
        stopping = false
        recorder.cancelRecording()
        isRecording = false
        DebugLog.log("🚫 take cancelled")
        notify(deferredNotice ?? .done("Cancelled"), status: "Cancelled")
        deferredNotice = nil
    }

    /// Local Whisper isn't installed on most machines, and switching to it by accident would
    /// fail every dictation after that.
    func toggleCloud() {
        if useCloudSTT && !whisper.isAvailable {
            notify(.error("Local Whisper not installed"), status: "⚠️ Local Whisper not installed")
        } else {
            useCloudSTT.toggle()
        }
    }

    private func finishStop() {
        pendingTail = nil
        finishedTargets.append(target)
        recorder.stopRecording()
        stopping = false
        if let notice = deferredNotice {
            deferredNotice = nil
            notify(notice, status: status)
        }
    }

    /// Show a result on the overlay long enough to read, then fall back to whatever is still
    /// in progress. Never covers a take being recorded: that one waits until the key comes up.
    private func notify(_ notice: Stage, status text: String) {
        status = text
        guard !recorder.isRecording else { deferredNotice = notice; return }
        stage = notice
        var dwell = 1.2
        if case .error = notice { dwell = 4 }
        DispatchQueue.main.asyncAfter(deadline: .now() + dwell) { [weak self] in
            guard let self = self, self.stage == notice else { return }
            self.stage = self.queue.inFlight > 0 ? .transcribing : .idle
        }
    }

    /// Takes may overlap: speaking again no longer waits for the last one to come back, because
    /// a press that was ignored meant the user talked into nothing. Results still land in the
    /// order they were spoken, whichever the server answers first.
    private func process(_ url: URL, target: pid_t?, usePrompt: Bool = true) {
        // Off unless switched on by hand, for comparing settings on the user's own voice:
        //   defaults write com.torboshi.aloud keepTakesForTesting -bool true
        // Raw takes land in ~/.aloud/samples/ (0700). Delete the folder when done.
        if UserDefaults.standard.bool(forKey: "keepTakesForTesting") {
            let dir = URL(fileURLWithPath: KeyStore.dir + "/samples")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let name = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            try? FileManager.default.copyItem(at: url, to: dir.appendingPathComponent(name + ".wav"))
        }
        let ticket = queue.ticket()
        let lang = language
        let settle: (@escaping () -> Void) -> Void = { [weak self] deliver in
            DispatchQueue.main.async {
                self?.queue.finish(ticket, deliver).forEach { $0() }
            }
        }

        let afterSTT: (String?, String?) -> Void = { [weak self] result, failure in
            guard let self = self else { return }
            // ลบคำบรรยายเสียง/เหตุการณ์ที่ STT เติมมา เช่น (เสียงลม) (wind) [background noise]
            let text = (result.map { self.stripSoundAnnotations($0) }) ?? ""
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // An API failure is not silence — say which one it was, and keep the audio.
                let failure = result == nil ? failure ?? CloudTranscriptionService.noWords
                                            : CloudTranscriptionService.noSpeech
                let tooQuiet = failure == CloudTranscriptionService.tooQuiet
                let silent = tooQuiet || failure == CloudTranscriptionService.noSpeech
                if silent { try? FileManager.default.removeItem(at: url) } else { FailedTakes.keep(url) }
                let why = tooQuiet ? "Too quiet — speak closer to the mic"
                    : silent ? "No speech detected" : "\(failure) · retry in menu"
                DebugLog.log("⚠️ empty result → \(why)")
                settle { self.notify(.error(why), status: "⚠️ " + why) }
                return
            }
            LastTake.keep(url)
            if self.useCorrection {
                DispatchQueue.main.async {
                    self.status = "✨ AI correction…"
                    if !self.recorder.isRecording { self.stage = .correcting }
                }
                self.correction.correct(text: text, language: lang) { corrected in
                    settle { self.deliver(corrected ?? text, target: target) }
                }
            } else {
                settle { self.deliver(text, target: target) }
            }
        }

        if useCloudSTT {
            status = "☁️ Transcribing…"
            cloud.transcribe(fileURL: url, language: lang, usePrompt: usePrompt, completion: afterSTT)
        } else if whisper.isAvailable {
            status = "📝 Transcribing…"
            whisper.language = lang
            whisper.transcribe(fileURL: url) { result in afterSTT(result, "local Whisper failed") }
        } else {
            afterSTT(nil, "local Whisper not installed")
        }
    }

    private func deliver(_ text: String, target: pid_t?) {
        // แม้ correction ปิดอยู่ หรือ LLM มองข้ามคำเฉพาะ ก็ให้ dictionary เป็นเจ้าบทบาทสุดท้าย
        let final = CorrectionDictionary.shared.apply(to: text)
        recent = Array(([final] + recent).prefix(5))
        // Logs the outcome only: the text itself never goes in the log.
        switch Paster.paste(final, into: target) {
        case .pasted:
            DebugLog.log("📋 pasted")
            let snippet = String(final.prefix(28))
            notify(.done(snippet), status: "✅ " + snippet)
        case .noPermission:
            DebugLog.log("📋 copied only — no Accessibility permission")
            notify(.error("Copied — press ⌘V (no Accessibility)"), status: "⚠️ Copied, not pasted: Accessibility is off")
        case .appChanged:
            DebugLog.log("📋 copied only — frontmost app changed")
            notify(.error("App changed — copied, press ⌘V"), status: "⚠️ Copied, not pasted: the app changed")
        }
    }

    func retryFailedTakes() {
        let urls = FailedTakes.takeAll()
        guard !urls.isEmpty else { return }
        DebugLog.log("🔁 retrying \(urls.count) failed take(s)")
        if !recorder.isRecording { stage = .transcribing }
        // No target: the user asked for this now, so the text belongs wherever they are now.
        urls.forEach { process($0, target: nil) }
    }

    /// For a take that came back wrong: the same audio again, without the vocabulary prompt,
    /// pasted wherever the user is now.
    func transcribeLastAgain() {
        guard let url = LastTake.take() else { return }
        DebugLog.log("🔁 last take again, without prompt")
        if !recorder.isRecording { stage = .transcribing }
        process(url, target: nil, usePrompt: false)
    }

    /// Sound/event tags the STT inserts — (เสียงลม) [applause] *laughs*.
    /// Only removes a bracketed group whose contents actually read as one of those: the old
    /// version stripped every bracket, so dictating "(สำคัญ)" silently lost the word.
    /// The whole group has to read as a tag: matching anywhere inside it lost "(AllInsight)"
    /// to "sigh", "(Windows 11)" to "wind" and "(ไอเดียใหม่)" to "ไอ".
    private static let thaiTag = try! NSRegularExpression(
        pattern: "^(เสียง)?(ดนตรี|หัวเราะ|ไอ|จาม|เงียบ|ปรบมือ|ลม|เพลง|รบกวน|พื้นหลัง|พูดคุย|หายใจ|ฝน|รถ|นก)$")
    private static let tagWords: Set<String> = [
        "background", "soft", "loud", "gentle", "upbeat", "sound", "sounds", "of", "the", "audio",
        "music", "noise", "silence", "silent", "blank", "blank_audio", "inaudible", "static",
        "laugh", "laughs", "laughing", "laughter", "applause", "applauding", "cough", "coughs",
        "coughing", "sigh", "sighs", "sighing", "sneeze", "sneezes", "sneezing", "wind", "typing",
        "breath", "breathing", "breathes", "throat", "clearing", "clears", "beep", "beeps",
        "beeping", "crosstalk",
    ]

    private static func isSoundTag(_ content: String) -> Bool {
        let tag = content.trimmingCharacters(in: .whitespaces)
        if thaiTag.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) != nil { return true }
        let words = tag.lowercased().split { !$0.isLetter && $0 != "_" }.map(String.init)
        return !words.isEmpty && words.allSatisfy(tagWords.contains)
    }

    private func stripSoundAnnotations(_ text: String) -> String {
        var result = text
        let patterns = [
            "\\(([^\\)]*)\\)",   // ( ... )   ASCII
            "（([^）]*)）",              // （ ... ） fullwidth
            "\\[([^\\]]*)\\]",   // [ ... ]
            "【([^】]*)】",              // 【 ... 】
            "\\*([^*]*)\\*",        // * ... *
            "‹([^›]*)›",
            "«([^»]*)»",
        ]
        for p in patterns {
            guard let re = try? NSRegularExpression(pattern: p) else { continue }
            var out = ""
            var last = result.startIndex
            for m in re.matches(in: result, range: NSRange(result.startIndex..., in: result)) {
                guard let whole = Range(m.range, in: result),
                      let inner = Range(m.range(at: 1), in: result) else { continue }
                let content = String(result[inner])
                let isAnnotation = Self.isSoundTag(content)
                out += result[last..<whole.lowerBound]
                if !isAnnotation { out += result[whole] }   // real speech — keep it
                else { out += " " }
                last = whole.upperBound
            }
            out += result[last...]
            result = out
        }
        return result
            .replacingOccurrences(of: "\\s{2,}", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+([,.!?])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Hands finished takes over in the order they were recorded, whichever came back first.
/// Main thread only. A ticket must always be finished, or everything after it waits forever.
struct TakeQueue {
    private var issued = 0
    private var next = 0
    private var finished: [Int: () -> Void] = [:]

    var inFlight: Int { issued - next }

    mutating func ticket() -> Int {
        defer { issued += 1 }
        return issued
    }

    /// The deliveries now due, oldest first.
    mutating func finish(_ ticket: Int, _ deliver: @escaping () -> Void) -> [() -> Void] {
        finished[ticket] = deliver
        var due: [() -> Void] = []
        while let d = finished.removeValue(forKey: next) {
            due.append(d)
            next += 1
        }
        return due
    }
}

/// Audio of takes that could not be transcribed, kept so a dropped connection doesn't cost
/// the user what they said. Removed once retried or discarded, and after a day regardless.
/// ponytail: the newest 5 only, enough to ride out an outage without hoarding recordings.
enum FailedTakes {
    private static let maxKept = 5
    private static let maxAge: TimeInterval = 24 * 60 * 60
    private static var dir: String { KeyStore.dir + "/failed" }

    private static var files: [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasSuffix(".wav") }.sorted()
            .map { URL(fileURLWithPath: dir + "/" + $0) }
    }

    static var count: Int { files.count }

    static func keep(_ url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        // Time first so names sort oldest-first; the UUID covers two takes in one millisecond.
        let name = String(format: "%015d-", Int(Date().timeIntervalSince1970 * 1000)) + UUID().uuidString + ".wav"
        let kept = URL(fileURLWithPath: dir + "/" + name)
        guard (try? fm.moveItem(at: url, to: kept)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: kept.path)
        files.dropLast(maxKept).forEach { try? fm.removeItem(at: $0) }
    }

    /// Moves them out for processing, oldest first. A take that fails again comes back via `keep`.
    static func takeAll() -> [URL] {
        files.compactMap { file in
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("whisper_\(UUID().uuidString).wav")
            return (try? FileManager.default.moveItem(at: file, to: temp)) != nil ? temp : nil
        }
    }

    static func discardAll() { files.forEach { try? FileManager.default.removeItem(at: $0) } }

    static func discardExpired() {
        for file in files {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let date = date, Date().timeIntervalSince(date) > maxAge {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

/// The newest transcribed take, kept for an hour so a long one that came back wrong can be
/// sent again instead of spoken again. Same 0600 file rules as `FailedTakes`.
/// ponytail: one take; keep more if people speak again before noticing the last one was wrong.
enum LastTake {
    private static let maxAge: TimeInterval = 60 * 60
    private static var file: URL { URL(fileURLWithPath: KeyStore.dir + "/last-take.wav") }

    static func keep(_ url: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: file)
        guard (try? fm.moveItem(at: url, to: file)) != nil else { try? fm.removeItem(at: url); return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// False once expired, and an expired take is deleted on the way.
    static var exists: Bool {
        let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let date = date else { return false }
        if Date().timeIntervalSince(date) > maxAge { try? FileManager.default.removeItem(at: file); return false }
        return true
    }

    static func take() -> URL? {
        guard exists else { return nil }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("whisper_\(UUID().uuidString).wav")
        return (try? FileManager.default.moveItem(at: file, to: temp)) != nil ? temp : nil
    }
}

enum PasteOutcome { case pasted, noPermission, appChanged }

/// Copy text to clipboard and simulate ⌘V into the focused app (requires Accessibility permission)
enum Paster {
    private static var didPrompt = false

    /// Stays on this Mac (no Universal Clipboard to a phone), and the transient marker asks
    /// clipboard managers not to keep it: what someone dictates may be private.
    static func copy(_ text: String) {
        let pb = NSPasteboard.general
        pb.prepareForNewContents(with: .currentHostOnly)
        pb.setString(text, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }

    /// `target` is the app the take was meant for; nil pastes wherever the user is now.
    /// ponytail: compares apps, not windows or fields, so a new tab in the same app still pastes.
    @discardableResult
    static func paste(_ text: String, into target: pid_t?) -> PasteOutcome {
        copy(text)

        // Long takes leave time to move on, and the text must not land in whatever is in front.
        if let target = target, NSWorkspace.shared.frontmostApplication?.processIdentifier != target {
            return .appChanged
        }
        // ไม่มีสิทธิ์ Accessibility → เก็บใน clipboard ผู้ใช้กด ⌘V เอง
        // (ห้ามเด้ง dialog ตรงนี้ จะวนระหว่าง transcribe ไม่หยุด)
        guard AXIsProcessTrusted() else { return .noPermission }

        // Small delay to ensure clipboard is set before simulating keystroke
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let src = CGEventSource(stateID: .combinedSessionState)
            let v = CGKeyCode(kVK_ANSI_V)
            let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
            down?.flags = .maskCommand
            let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
            up?.flags = .maskCommand
            down?.post(tap: .cghidEventTap)
            up?.post(tap: .cghidEventTap)
        }
        return .pasted
    }

    /// The Accessibility page itself. Needed because a rebuild with a new signature leaves the
    /// old entry showing as on while it no longer applies, so the system never prompts again.
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// ถามสิทธิ์ Accessibility แค่ครั้งเดียวต่อ session (เรียกตอนเปิดแอป)
    static func promptAccessibilityOnce() {
        guard !didPrompt, !AXIsProcessTrusted() else { return }
        didPrompt = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }
}

// MARK: - Self-check
// WHISPER_SELFCHECK=1 Aloud.app/Contents/MacOS/Aloud
extension DictationController {
    /// precondition, not assert: make_app.sh builds release, where assert compiles away.
    static func selfCheckAnnotations() {
        let c = DictationController()
        func eq(_ input: String, _ want: String, _ note: String) {
            let got = c.stripSoundAnnotations(input)
            precondition(got == want, "\(note): \(input) → '\(got)', wanted '\(want)'")
        }
        // Removed: the STT's own sound tags.
        eq("(เสียงลม) สวัสดีครับ", "สวัสดีครับ", "thai sound tag")
        eq("[applause] hello there", "hello there", "bracket tag")
        eq("*laughs* okay", "okay", "asterisk tag")
        eq("test [BLANK_AUDIO] done", "test done", "blank audio")
        // Kept: bracketed words the user actually dictated. The old strip-everything
        // version failed all three of these by silently deleting the content.
        eq("ราคา (สำคัญ) มาก", "ราคา (สำคัญ) มาก", "real parenthetical")
        eq("ดูข้อ [3] ด้วย", "ดูข้อ [3] ด้วย", "real bracket")
        eq("ค่า (x + y) เท่าไหร่", "ค่า (x + y) เท่าไหร่", "real formula")
        // Kept: words that merely contain a tag word.
        eq("ใช้ (AllInsight) ดู", "ใช้ (AllInsight) ดู", "contains sigh")
        eq("บน (Windows 11) นะ", "บน (Windows 11) นะ", "contains wind")
        eq("มี (ไอเดียใหม่) ครับ", "มี (ไอเดียใหม่) ครับ", "contains ไอ")
        eq("ฟัง (Apple Music) อยู่", "ฟัง (Apple Music) อยู่", "not only tag words")
        eq("[background noise] สวัสดี", "สวัสดี", "two tag words")
        print("✅ stripSoundAnnotations self-check passed (5 tags removed, 7 real parentheticals kept)")
    }

    /// precondition, not assert: make_app.sh builds release, where assert compiles away.
    static func selfCheckQueue() {
        var q = TakeQueue()
        var got: [Int] = []
        let a = q.ticket(), b = q.ticket(), c = q.ticket()
        precondition(q.inFlight == 3, "three tickets in flight")
        // The newest answers first: nothing is due until the oldest is in.
        precondition(q.finish(c) { got.append(c) }.isEmpty, "take 3 jumped the queue")
        q.finish(a) { got.append(a) }.forEach { $0() }
        precondition(got == [a], "take 1 not delivered alone")
        q.finish(b) { got.append(b) }.forEach { $0() }
        precondition(got == [a, b, c], "wrong order: \(got)")
        precondition(q.inFlight == 0, "queue not drained")
        print("✅ TakeQueue self-check passed (out-of-order answers delivered in spoken order)")
    }
}
