import Foundation
import AVFoundation

/// Transcribe audio via cloud STT — supports multiple providers (ElevenLabs Scribe / OpenAI / Groq / Custom)
/// via STTSettings — see STTProvider.swift
class CloudTranscriptionService {
    /// Groq accepts 25 MB on the free tier; at 16 kHz mono Int16 (32 kB/s) that is ~13 min.
    /// Stop below it rather than spending the upload to be told no.
    private static let maxBytes = 24 * 1024 * 1024
    /// Below this a take is a mis-press, and the API answers "audio_too_short" anyway.
    private static let minSeconds = 0.3

    private var provider: STTProvider { STTSettings.current }

    /// The failure reported when the take held no speech — the caller shows this differently
    /// from an API failure, because nothing went wrong.
    static let noSpeech = "no speech"
    /// Audio went up and no words came back: unlike `noSpeech`, the take may hold real speech.
    static let noWords = "no words recognized"
    /// Audible but too faint to send. Like `noSpeech`, nothing is worth keeping for a retry.
    static let tooQuiet = "too quiet"

    /// English words from recent results, newest first. Sent back as vocabulary so the next
    /// take spells them the same way. Words only, never sentences: a prompt sentence that
    /// matches what is then said makes Whisper skip that stretch of audio as already
    /// transcribed — measured, it dropped half a take. Memory only; nothing is written to disk.
    private var recentEnglish: [String] = []
    private let recentLock = NSLock()

    /// Telling Whisper up front that the speech mixes in English is what keeps English words
    /// in English letters. Measured on a code-switched sentence: "deadline / project /
    /// meeting" came back as "เด็ดไลน์ / พระเจ็ด / มีทิ้ง" without it, and correct with it,
    /// while the six pure-Thai test sentences came back identical either way.
    private static let cueHeading = "ภาษาไทยปนคำอังกฤษ"
    private static let mixedLanguageCue = cueHeading + ": email, website, design, LINE, Google, ไฟล์"

    /// On soft or short speech Whisper can write the prompt into the transcript as if it had
    /// been said: 2 of 21 test takes opened with the heading. Dropping the heading stopped it
    /// but kept half as many English words, so the cue stays and an echo gets a clean retry.
    static func echoesPrompt(_ text: String) -> Bool {
        text.contains("ภาษาไทยปน") || text.contains("email, website, design")
    }

    /// Only for when the clean retry fails: the rest of an echoed result may not be reliable.
    static func withoutPromptEcho(_ text: String) -> String {
        text.replacingOccurrences(of: mixedLanguageCue, with: "")
            .replacingOccurrences(of: cueHeading, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: ":,").union(.whitespacesAndNewlines))
    }

    private func vocabularyPrompt() -> String {
        recentLock.lock(); let recent = recentEnglish; recentLock.unlock()
        var seen = Set<String>()
        // Dictionary first: those are the user's own words and must survive the cut.
        let terms = (CorrectionDictionary.shared.sttBiasTerms + recent)
            .filter { seen.insert($0.lowercased()).inserted }
        let line = terms.isEmpty ? Self.mixedLanguageCue
                                 : Self.mixedLanguageCue + ", " + terms.joined(separator: ", ")
        // Whisper's prompt caps at 224 tokens; 300 chars stays under it even for Thai.
        return String(line.prefix(300))
    }

    private func remember(_ text: String) {
        let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" })
            .map(String.init)
            .filter { $0.count >= 3 && $0.unicodeScalars.allSatisfy { $0.isASCII } }
        guard !words.isEmpty else { return }
        recentLock.lock()
        for w in words.reversed() {
            recentEnglish.removeAll { $0.caseInsensitiveCompare(w) == .orderedSame }
            recentEnglish.insert(w, at: 0)
        }
        recentEnglish = Array(recentEnglish.prefix(30))
        recentLock.unlock()
    }

    /// Above this compression_ratio a decode window counts as a repetition loop. Whisper's 2.4
    /// assumes one byte per character, but the ratio is measured on UTF-8, where Thai repeats
    /// its lead bytes. Groq also reports it for the whole ~30 s window, so it grows with how
    /// much was said. Measured on clean Thai speech: 2.18–2.46, and at 2.46 a whole window
    /// vanished from the middle of a take. Looped Thai text runs 3.7 and up.
    /// ponytail: one cut-off per take; a loop under 3.5 now pastes, which beats losing speech.
    static func repetitionLimit(_ text: String) -> Double {
        let letters = text.unicodeScalars.filter { !$0.properties.isWhitespace }
        return letters.filter { !$0.isASCII }.count * 2 > letters.count ? 3.5 : 2.4
    }

    /// A prompt that happens to match what was said can make Whisper skip that stretch as
    /// already written. Real takes in the log run 6.7 chars per second at the 5th percentile;
    /// the measured skip came in at 3.2, so under 4 asks again without it. A long take can lose
    /// a stretch and still average above 4, so it gets a higher bar.
    /// A long take also came back as one segment in 17 of 52 cases, at rates down to 0.2 and
    /// mostly under the 11.4 a normal long take reaches; every retry without the prompt came
    /// back in several segments at a normal rate.
    /// ponytail: 6 and 10 are estimates; tune them from the 📏 and 🧩 lines in debug.log.
    static func looksCut(rate: Double, voicedSeconds: Double, segments: Int) -> Bool {
        guard voicedSeconds >= 10 else { return rate < 4 }
        return rate < 6 || (segments == 1 && rate < 10)
    }

    /// verbose_json carries per-segment confidence; keep only segments that read as speech.
    /// Whisper's own no-speech rule is no_speech_prob > 0.6 and avg_logprob < -1.
    /// Plain `{ "text": ... }` (ElevenLabs, or a server without segments) passes through.
    static func keptText(_ json: [String: Any]) -> String? {
        guard let segments = json["segments"] as? [[String: Any]], !segments.isEmpty else {
            return (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let limit = repetitionLimit(segments.compactMap { $0["text"] as? String }.joined())
        var dropped = 0
        var maxRatio = 0.0
        let kept = segments.filter { seg in
            let noSpeech = seg["no_speech_prob"] as? Double ?? 0
            let logprob = seg["avg_logprob"] as? Double ?? 0
            let ratio = seg["compression_ratio"] as? Double ?? 0
            maxRatio = max(maxRatio, ratio)
            let invented = (noSpeech > 0.6 && logprob < -1) || ratio > limit
            if invented { dropped += 1 }
            return !invented
        }
        DebugLog.log(String(format: "🧩 %d segments · dropped %d · max ratio %.2f (limit %.1f)",
                            segments.count, dropped, maxRatio, limit))
        // Segments end where the speaker paused, which in Thai is where a space goes —
        // Groq's own `text` glues them ("2 โมงตอนนี้เว็บไซต์").
        return kept.compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isAvailable: Bool { STTSettings.key(for: provider) != nil }

    /// Convert app language → language code based on provider style.
    /// - elevenlabs uses ISO 639-3 (tha/eng)  ·  openAI/Groq uses ISO 639-1 (th/en)
    /// - "auto" → nil (let the provider auto-detect)
    private func langCode(_ language: String, style: STTProvider.Style) -> String? {
        guard let lang = Languages.find(language) else { return nil }
        if lang.code == "auto" { return nil }
        return (style == .elevenlabs) ? lang.iso3 : lang.code
    }

    /// Completes with the text, or nil and why. The reason travels with the result because
    /// takes can now overlap, so a shared "last failure" could belong to a different take.
    /// `usePrompt: false` is for transcribing a take again: if the prompt misled the first pass,
    /// the same request would mislead it the same way.
    func transcribe(fileURL: URL, language: String, usePrompt: Bool = true,
                    completion: @escaping (String?, String?) -> Void) {
        let audio: SpeechAudio.Prepared
        switch SpeechAudio.prepare(fileURL) {
        case .speech(let prepared): audio = prepared
        case .silence:
            DebugLog.log("🔇 no speech — not uploaded")
            completion(nil, Self.noSpeech); return
        case .tooQuiet:
            DebugLog.log("🔇 too quiet — not uploaded")
            completion(nil, Self.tooQuiet); return
        }
        send(audio: audio, language: language, usePrompt: usePrompt, retriesLeft: 2) { [weak self] text, failure in
            if let text = text { self?.remember(text) }
            completion(text, failure)
        }
    }

    private func send(audio: SpeechAudio.Prepared, language: String, usePrompt: Bool, retriesLeft: Int,
                      completion: @escaping (String?, String?) -> Void) {
        let p = provider
        guard let key = STTSettings.key(for: p) else {
            DebugLog.log("❌ No key found for \(p.name) (configure in Settings or set env \(p.envKey))")
            completion(nil, "no API key"); return
        }
        guard let endpoint = STTSettings.endpoint(for: p) else {
            DebugLog.log("❌ Invalid endpoint for \(p.name)")
            completion(nil, "invalid endpoint"); return
        }
        let fileData = audio.wav
        let seconds = Double(fileData.count - 44) / 32_000
        guard seconds >= Self.minSeconds else {
            DebugLog.log("⏭ skipped upload: \(String(format: "%.2f", seconds))s < \(Self.minSeconds)s")
            completion(nil, String(format: "too short (%.2fs)", seconds)); return
        }
        guard fileData.count <= Self.maxBytes else {
            DebugLog.log("⏭ skipped upload: \(fileData.count / 1024 / 1024)MB over the \(Self.maxBytes / 1024 / 1024)MB limit")
            completion(nil, "too long (\(Int(seconds / 60)) min, limit is about 13)"); return
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        // Replies take 0.55 s at the median; one stalled for 25 s. A stall is better retried
        // (a timeout counts as transient below) than waited out, with room for slow uploads.
        req.timeoutInterval = max(10, seconds / 2)

        // Auth header + field names vary by style
        switch p.style {
        case .elevenlabs:
            req.setValue(key, forHTTPHeaderField: "xi-api-key")
        case .openAI:
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        // Field names differ: ElevenLabs = model_id/language_code, OpenAI-style = model/language
        let modelField = (p.style == .elevenlabs) ? "model_id" : "model"
        let langField  = (p.style == .elevenlabs) ? "language_code" : "language"

        field(modelField, STTSettings.model(for: p))
        if let lang = langCode(language, style: p.style) {
            field(langField, lang)
        }

        // ponytail: openAI-style only. ElevenLabs has `keyterms` (up to 1000 terms) but its
        // multipart serialization is undocumented — verify before sending, a 422 kills the call.
        if p.style == .openAI {
            if usePrompt { field("prompt", vocabularyPrompt()) }
            field("temperature", "0")
            // Per-segment confidence, so invented segments can be dropped below.
            field("response_format", "verbose_json")
        }

        // Audio file
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let model = STTSettings.model(for: p)
        DebugLog.log("☁️ POST \(endpoint.host ?? "?") model=\(model) lang=\(langCode(language, style: p.style) ?? "auto") prompt=\(usePrompt && p.style == .openAI) body=\(body.count)B")

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, error in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            // A dropped connection or a rate limit is worth one more try; a 4xx is not —
            // the request itself is wrong and resending only burns another second.
            let transient = error != nil || code == 429 || (500...599).contains(code)
            if transient, retriesLeft > 0 {
                // Resending at once failed both tries in the log, 0.15 s apart. Wait it out,
                // and take the server's word for how long when it gives one.
                let header = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                let delay = min(header.flatMap(Double.init) ?? Double(3 - retriesLeft), 20)
                DebugLog.log("↻ retrying in \(delay)s after \(error.map { "network: \($0.localizedDescription)" } ?? "HTTP \(code)")")
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    self?.send(audio: audio, language: language, usePrompt: usePrompt,
                               retriesLeft: retriesLeft - 1, completion: completion)
                }
                return
            }
            if let error = error {
                DebugLog.log("❌ \(p.name) network error: \(error.localizedDescription)")
                completion(nil, "network error"); return
            }
            // Never log the transcript itself — that is the user's speech sitting in a
            // plaintext file. Only failures print a body, and those carry an API error.
            if code == 200 {
                DebugLog.log("☁️ HTTP 200 · \(data?.count ?? 0)B transcript")
            } else {
                let bodyText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                DebugLog.log("☁️ HTTP \(code) · \(bodyText.prefix(300))")
            }
            guard code == 200 else {
                completion(nil, code == 401 ? "API key rejected" : "HTTP \(code)"); return
            }
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(nil, "unparseable response"); return
            }
            guard let text = Self.keptText(json) else {
                completion(nil, "no text field in response"); return
            }
            let rate = Double(text.filter { !$0.isWhitespace }.count) / max(audio.voicedSeconds, 0.5)
            let segments = (json["segments"] as? [Any])?.count ?? 0
            DebugLog.log(String(format: "📏 %.1f chars/s over %.1fs voiced", rate, audio.voicedSeconds))
            let echoed = usePrompt && Self.echoesPrompt(text)
            if usePrompt, p.style == .openAI,
               echoed || Self.looksCut(rate: rate, voicedSeconds: audio.voicedSeconds, segments: segments),
               let self = self {
                DebugLog.log(echoed ? "↻ prompt echoed into the transcript — retrying without prompt"
                                    : String(format: "↻ %.1f chars/s looks like skipped audio — retrying without prompt", rate))
                self.send(audio: audio, language: language, usePrompt: false, retriesLeft: 0) { plain, failure in
                    // An echo says the first pass misread the audio, so its longer text doesn't win.
                    let best = echoed ? plain ?? Self.withoutPromptEcho(text)
                                      : [text, plain ?? ""].max { $0.count < $1.count } ?? text
                    completion(best.isEmpty ? nil : best, best.isEmpty ? failure ?? Self.noWords : nil)
                }
                return
            }
            completion(text.isEmpty ? nil : text, text.isEmpty ? Self.noWords : nil)
        }.resume()
    }
}

// MARK: - Self-check
// WHISPER_SELFCHECK=1 Aloud.app/Contents/MacOS/Aloud
// precondition, not assert: make_app.sh builds release, where assert compiles away.
extension CloudTranscriptionService {
    static func selfCheck() {
        func seg(_ text: String, ratio: Double, noSpeech: Double = 0, logprob: Double = -0.1) -> [String: Any] {
            ["text": text, "compression_ratio": ratio, "no_speech_prob": noSpeech, "avg_logprob": logprob]
        }
        func kept(_ segments: [[String: Any]]) -> String? { keptText(["segments": segments]) }

        precondition(looksCut(rate: 3, voicedSeconds: 5, segments: 2), "short skip missed")
        precondition(!looksCut(rate: 7, voicedSeconds: 5, segments: 1), "a short take is one segment anyway")
        precondition(looksCut(rate: 6.9, voicedSeconds: 22, segments: 1), "long take cut to one segment missed")
        precondition(!looksCut(rate: 11, voicedSeconds: 22, segments: 4), "normal long take retried")
        precondition(!looksCut(rate: 12, voicedSeconds: 22, segments: 1), "a full one-segment answer retried")
        // The bug: clean Thai speech at Groq's measured 2.46 lost a whole window.
        precondition(kept([seg("เรื่องต่อมาคือหน้าร้าน", ratio: 2.46)]) == "เรื่องต่อมาคือหน้าร้าน", "Thai speech dropped")
        // English words inside a Thai take share its window's ratio and must survive with it.
        precondition(kept([seg("ขอบคุณลูกค้าทุกท่านที่มาร่วมงานวันนี้", ratio: 2.6), seg("deadline", ratio: 2.6)])
                     == "ขอบคุณลูกค้าทุกท่านที่มาร่วมงานวันนี้ deadline", "mixed take dropped")
        // Still caught: real loops in either language, and invented text over silence.
        precondition(kept([seg("ขอบคุณที่รับชมครับ ขอบคุณที่รับชมครับ", ratio: 3.73)]) == "", "Thai loop kept")
        precondition(kept([seg("Thank you for watching.", ratio: 2.6)]) == "", "English loop kept")
        precondition(kept([seg("โอเค", ratio: 1.0, noSpeech: 0.9, logprob: -1.5)]) == "", "no-speech rule lost")
        // Real echoes from Groq, and speech that only resembles them.
        precondition(echoesPrompt("ภาษาไทยปนคำอังกฤษ ฝากเช็ค Deadline"), "heading echo missed")
        precondition(echoesPrompt("email, website, design, LINE"), "word list echo missed")
        precondition(!echoesPrompt("ฝากส่ง email เรื่อง website ให้หน่อย"), "normal speech read as an echo")
        precondition(withoutPromptEcho("ภาษาไทยปนคำอังกฤษ: ฝากเช็คหน่อย") == "ฝากเช็คหน่อย", "heading not removed")
        precondition(withoutPromptEcho(mixedLanguageCue) == "", "whole cue not removed")
        print("✅ CloudTranscriptionService self-check passed (2 speech kept, 3 invented dropped, echoes caught)")
    }
}
