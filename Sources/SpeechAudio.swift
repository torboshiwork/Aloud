import Foundation
import AVFoundation

/// Decides whether a take holds speech, and squeezes out the silence before it is uploaded.
///
/// Whisper never answers "nothing was said": handed silence it writes a sentence anyway.
/// Measured on Groq: 1 s of room noise came back as "โอเค" three times out of three, and
/// 42 of 352 real takes with no speech in them all pasted text. Its own `no_speech_prob`
/// for that second was 0.509 — under the 0.6 it would need to discard it — so the check
/// has to happen here, on the samples, before anything is sent.
///
/// The same trick inside a take: a long pause mid-sentence is a stretch of silence the
/// model can fill with invented words. Pauses are cut down to `maxGap`, never removed, so
/// the words either side stay separate.
enum SpeechAudio {
    struct Prepared {
        let wav: Data
        let voicedSeconds: Double
        let totalSeconds: Double
    }

    enum Outcome {
        case speech(Prepared)
        case silence
        /// Something was there, but too faint to send: Whisper invents text from that little.
        case tooQuiet
    }

    private static let rate = 16_000
    private static let frame = 320                       // 20 ms
    /// Quietest frame that can count as voice: −44 dBFS. A real dictation in the log peaks
    /// around 0.26; the silent takes peaked under 0.04, and only for a click or two.
    private static let minVoiceRMS: Float = 0.006
    /// Less voice than this is a key click or a breath, not a word.
    private static let minVoicedSeconds = 0.25
    /// Faint-but-audible: only for telling "spoke too softly" from silence. Never for choosing
    /// what to send. v2.5.0 kept every frame above this bar, and a real room (rms 0.0009)
    /// crosses it often enough that the seconds before the first word went up too: with 6 s
    /// of the user's own room noise ahead of a take, 6 of 8 real takes came back as invented
    /// English ("Private, Private,") or lost whole, against none when cut at `minVoiceRMS`.
    /// On the same takes without the lead-in, both bars gave identical text.
    private static let softRMS: Float = 0.002
    private static let softMultiple: Float = 2.5
    /// This much faint audio in a take with no clear voice reads as speaking too softly.
    private static let minQuietSeconds = 0.5
    /// Audio kept on each side of voice. Soft onsets ("ส", "ฟ") sit under the threshold,
    /// so this is what keeps the first consonant; it also caps every pause at 2×pad.
    private static let padFrames = 15                    // 300 ms → pauses capped at 600 ms

    /// `.silence` also covers a file that could not be read.
    static func prepare(_ url: URL) -> Outcome {
        guard let file = try? AVAudioFile(forReading: url),
              Int(file.fileFormat.sampleRate) == rate,
              let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                         frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buf)) != nil,
              let ch = buf.floatChannelData?[0] else { return .silence }
        let n = Int(buf.frameLength)
        let frames = n / frame
        guard frames > 0 else { return .silence }

        var rms = [Float](repeating: 0, count: frames)
        for f in 0..<frames {
            var sum: Float = 0
            for i in f * frame ..< (f + 1) * frame { sum += ch[i] * ch[i] }
            rms[f] = (sum / Float(frame)).squareRoot()
        }
        // Relative to this take's own floor, so a fan or an air-con doesn't read as voice.
        let floor = rms.sorted()[frames / 10]
        let threshold = max(minVoiceRMS, floor * 3)
        let voiced = rms.map { $0 > threshold }
        let voicedSeconds = Double(voiced.filter { $0 }.count * frame) / Double(rate)
        let totalSeconds = Double(n) / Double(rate)
        let soft = max(softRMS, floor * softMultiple)
        let audible = rms.map { $0 > soft }

        guard voicedSeconds >= minVoicedSeconds else {
            let quietSeconds = Double(audible.filter { $0 }.count * frame) / Double(rate)
            DebugLog.log(String(format: "🔈 voiced %.2fs of %.2fs · faint %.2fs · floor %.4f — not sent",
                                voicedSeconds, totalSeconds, quietSeconds, floor))
            return quietSeconds >= minQuietSeconds ? .tooQuiet : .silence
        }

        // Keep a frame when voice is within padFrames of it.
        var keep = [Bool](repeating: false, count: frames)
        for f in 0..<frames where voiced[f] {
            for k in max(0, f - padFrames)...min(frames - 1, f + padFrames) { keep[k] = true }
        }
        // Quiet takes are brought up to a normal level. Measured: speech peaking at 0.05 with
        // the vocabulary prompt lost its first word ("พรุ่งนี้" → "ต้องมี"); the same audio
        // at 0.5 came back right twice. Gain only goes up, and at most 10×, so a quiet room
        // isn't turned into a loud one.
        var peak: Float = 0
        for f in 0..<frames where keep[f] {
            for i in f * frame ..< (f + 1) * frame { peak = max(peak, abs(ch[i])) }
        }
        let gain = peak > 0 ? min(10, max(1, 0.5 / peak)) : 1

        var pcm = Data(capacity: n * 2)
        for f in 0..<frames where keep[f] {
            for i in f * frame ..< (f + 1) * frame {
                var s = Int16(max(-1, min(1, ch[i] * gain)) * 32767).littleEndian
                withUnsafeBytes(of: &s) { pcm.append(contentsOf: $0) }
            }
        }
        DebugLog.log(String(format: "🔈 voiced %.2fs of %.2fs · sent %.2fs · gain %.1f×",
                            voicedSeconds, totalSeconds, Double(pcm.count) / 32_000, gain))
        return .speech(Prepared(wav: wavHeader(dataBytes: pcm.count) + pcm,
                                voicedSeconds: voicedSeconds, totalSeconds: totalSeconds))
    }

    private static func wavHeader(dataBytes: Int) -> Data {
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1)
        u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        return d
    }
}

// MARK: - Self-check
// WHISPER_SELFCHECK=1 Aloud.app/Contents/MacOS/Aloud
extension SpeechAudio {
    static func selfCheck() {
        func take(_ parts: [(seconds: Double, level: Float)]) -> Outcome {
            let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate),
                                    channels: 1, interleaved: false)!
            let samples = parts.flatMap { part in
                (0..<Int(part.seconds * Double(rate))).map { i -> Int16 in
                    // A tone at this RMS over a fixed noise floor, the same on every run.
                    let tone = sin(Float(i) * 0.1) * part.level * 1.414
                    let noise: Float = i % 2 == 0 ? 0.0005 : -0.0005
                    return Int16((tone + noise) * 32767)
                }
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("aloud_check_\(UUID()).wav")
            defer { try? FileManager.default.removeItem(at: url) }
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count))!
            samples.withUnsafeBufferPointer { buf.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
            buf.frameLength = AVAudioFrameCount(samples.count)
            do {
                let file = try AVAudioFile(forWriting: url, settings: fmt.settings,
                                           commonFormat: .pcmFormatInt16, interleaved: false)
                try file.write(from: buf)
            } catch { preconditionFailure("could not write check audio: \(error)") }
            return prepare(url)
        }
        if case .silence = take([(2, 0)]) {} else { preconditionFailure("room noise is not silence") }
        if case .tooQuiet = take([(1, 0), (2, 0.003), (1, 0)]) {} else { preconditionFailure("faint voice not flagged") }
        // Holding the key before speaking: the faint room ahead of the voice is not sent,
        // because Whisper writes words into it. Only the 2 s of voice and its padding go up.
        guard case .speech(let kept) = take([(4, 0.003), (2, 0.05), (1, 0)]) else { preconditionFailure("loud take refused") }
        let sent = Double(kept.wav.count - 44) / 32_000
        precondition(sent > 1.9 && sent < 2.7, "sent \(sent)s, wanted the 2 s of voice plus padding")
        print("✅ SpeechAudio self-check passed (silence, too quiet, room before the voice cut)")
    }
}
