import SwiftUI
import AVFoundation
import ServiceManagement

struct SettingsView: View {
    // Hotkey
    @State private var hotkeyConfig = HotkeyManager.shared.currentConfig
    @State private var isRecordingHotkey = false

    // Groq — single key used for both STT and AI correction
    @State private var groqKey = ""
    @State private var groqMsg = ""

    // Permissions: re-read while the window is open, since they change in System Settings.
    @State private var micOK = false
    @State private var pasteOK = false
    @State private var loginOn = false
    @State private var loginNeedsApproval = false
    private let refresh = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var sttProvider: STTProvider { STTRegistry.provider(id: "groq") }
    private var llmProvider: LLMProvider { LLMRegistry.provider(id: "groq") }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Aloud Settings")
                    .font(.title3).bold()

                // ── Status ──
                VStack(alignment: .leading, spacing: 8) {
                    Label("Status", systemImage: "checklist")
                        .font(.subheadline).bold()

                    statusRow("Microphone", ok: micOK, off: "Off: Aloud can't hear you") {
                        openPrivacyPane("Privacy_Microphone")
                    }
                    statusRow("Accessibility", ok: pasteOK, off: "Off: text is copied, not pasted") {
                        Paster.openAccessibilitySettings()
                    }
                    if loginNeedsApproval {
                        statusRow("Launch at Login", ok: false, off: "Waiting for your approval") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    } else {
                        Toggle("Launch at Login", isOn: Binding(
                            get: { loginOn },
                            set: { LoginItem.set($0); readStatus() }
                        ))
                        .font(.caption)
                    }
                }

                Divider()

                // ── Hotkey ──
                VStack(alignment: .leading, spacing: 8) {
                    Label("Global Hotkey", systemImage: "keyboard")
                        .font(.subheadline).bold()

                    HStack(spacing: 12) {
                        Text("Shortcut:").font(.caption)
                        HotkeyRecorderView(hotkey: $hotkeyConfig, isRecording: $isRecordingHotkey)
                            .frame(width: 180, height: 30)
                        Button(isRecordingHotkey ? "Listening…" : "Change") {
                            isRecordingHotkey.toggle()
                        }
                        .disabled(isRecordingHotkey)
                        Button("Reset") {
                            hotkeyConfig = .default
                            HotkeyManager.shared.updateConfig(hotkeyConfig)
                        }
                    }

                    Toggle("Hold to talk (press & hold to record, release to stop)", isOn: $hotkeyConfig.isHoldMode)
                        .font(.caption)
                        .onChange(of: hotkeyConfig.isHoldMode) { _ in
                            HotkeyManager.shared.updateConfig(hotkeyConfig)
                        }

                    Text("Hold mode: press and hold to record — or double-tap to keep recording hands-free, tap again to stop · Toggle mode: double-tap to start, single tap to stop · Esc cancels a take")
                        .font(.caption2).foregroundColor(.secondary)
                }
                .onChange(of: hotkeyConfig.keyCode) { _ in HotkeyManager.shared.updateConfig(hotkeyConfig) }
                .onChange(of: hotkeyConfig.modifiers) { _ in HotkeyManager.shared.updateConfig(hotkeyConfig) }

                Divider()

                // ── Groq (STT + AI correction) ──
                VStack(alignment: .leading, spacing: 8) {
                    Label("Groq API Key", systemImage: "key.fill")
                        .font(.subheadline).bold()

                    Text("Used for both transcription (\(sttProvider.defaultModel)) and AI correction (\(llmProvider.defaultModel))")
                        .font(.caption).foregroundColor(.secondary)

                    SecureField("gsk_…", text: $groqKey)
                        .textFieldStyle(.roundedBorder)

                    HStack {
                        Button("Save") { saveKey() }.buttonStyle(.borderedProminent)
                        Button("Test") { testKey() }
                        if !groqMsg.isEmpty { Text(groqMsg).font(.caption) }
                    }

                    Text("Get a free key at console.groq.com · Or set GROQ_API_KEY in ~/.zshrc to skip entering a key")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Text("💡 Fix words the STT keeps mis-transcribing via Dictionary…")
                    .font(.caption2).foregroundColor(.secondary)

                Spacer(minLength: 0)
            }
            .padding(20)
        }
        .frame(width: 460, height: 600)
        .onAppear { loadKey(); readStatus() }
        .onReceive(refresh) { _ in readStatus() }
    }

    // MARK: Status
    private func statusRow(_ title: String, ok: Bool, off: String, fix: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(ok ? .green : .orange)
            Text(title).font(.caption)
            if !ok {
                Text(off).font(.caption2).foregroundColor(.secondary)
                Spacer()
                Button("Open Settings", action: fix).controlSize(.small)
            }
        }
    }

    private func openPrivacyPane(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func readStatus() {
        micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        pasteOK = AXIsProcessTrusted()
        loginOn = LoginItem.isOn
        loginNeedsApproval = LoginItem.needsApproval
    }

    // MARK: Groq key (shared by STT + LLM)
    private func loadKey() {
        groqKey = STTSettings.savedKeyFile(for: sttProvider)
        if groqKey.isEmpty {
            groqKey = (try? String(contentsOfFile: KeyStore.dir + "/llm_groq.key", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
    }

    private func applyKey() {
        STTSettings.providerID = "groq"
        LLMSettings.providerID = "groq"
        let t = groqKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            STTSettings.saveKey(t, for: sttProvider)
            LLMSettings.saveKey(t, for: llmProvider)
        }
    }

    private func saveKey() {
        applyKey()
        groqMsg = "✅ Saved"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { groqMsg = "" }
    }

    private func testKey() {
        applyKey()
        guard STTSettings.key(for: sttProvider) != nil else { groqMsg = "⚠️ Enter API key first"; return }

        groqMsg = "⏳ Testing…"
        guard let url = URL(string: "https://api.groq.com/openai/v1/models") else { return }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(STTSettings.key(for: sttProvider)!)", forHTTPHeaderField: "Authorization")
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            DispatchQueue.main.async {
                groqMsg = code == 200 ? "✅ Key is valid" : "❌ Invalid key (code \(code))"
            }
        }.resume()
    }
}
