import AVFoundation
import JarvisCore
import ServiceManagement
import SwiftUI

struct SettingsView: View {
    @Bindable var preferences: Preferences
    let assistant: Assistant
    @State private var key = ""
    @State private var keyState = KeyState.unknown
    @State private var granted: [Permission: Bool] = [:]
    @State private var languages: [String] = []
    @State private var needsRestart = false
    @State private var startsAtLogin = SMAppService.mainApp.status == .enabled

    private enum KeyState: Equatable {
        case unknown, saved, checking, works
        /// The key is right, but something else is in the way, such as an account without credit.
        case blocked(String)
        case failed(String)
    }

    var body: some View {
        Form {
            intelligence
            permissions
            listening
            voice
            screen
            Section {
                Toggle("Mac açılınca başlasın", isOn: Binding { startsAtLogin } set: { startAtLogin($0) })
                // Without a Dock icon, the way out is hard to find.
                LabeledContent("Menü çubuğundaki damladan da kapatabilirsin") { Button("Jarvis'ten çık") { NSApp.terminate(nil) } }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 640)
        .task {
            keyState = assistant.hasKey ? .saved : .unknown
            languages = await Languages.supported()
            // The user grants permissions in another app, so keep looking while this is open.
            while !Task.isCancelled {
                let before = granted
                granted = Dictionary(uniqueKeysWithValues: Permission.allCases.map { ($0, $0.isGranted) })
                if before[.microphone] == false, granted[.microphone] == true, preferences.listenMode != .holdToTalk { assistant.setMicrophone(on: true) }
                if before != granted { assistant.greet() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var provider: Provider { preferences.model.provider }

    private var intelligence: some View {
        Section {
            Picker("Model", selection: $preferences.modelID) {
                ForEach(Model.all) { Text("\($0.name): \($0.summary)").tag($0.id) }
            }
            LabeledContent("\(provider.name) API anahtarı") {
                VStack(alignment: .trailing, spacing: 6) {
                    SecureField("API anahtarı", text: $key, prompt: Text(keyState != .unknown ? "Kayıtlı" : provider == .claude ? "sk-ant-…" : "nvapi-…")).labelsHidden()
                        .textFieldStyle(.roundedBorder).frame(width: 250)
                        .onSubmit { save([key]) }
                    HStack {
                        Link("Anahtar oluştur", destination: provider.keysPage)
                        if provider == .nvidia, OpenCode.isInstalled { Button("OpenCode'dan al", action: takeFromOpenCode).disabled(keyState == .checking) }
                        Button("Kaydet") { save([key]) }.disabled(key.isEmpty || keyState == .checking)
                    }
                    switch keyState {
                    case .checking: Text("Deneniyor…").foregroundStyle(.secondary)
                    case .works: note("Anahtar çalışıyor", "checkmark.circle.fill", .green)
                    case .blocked(let reason): note("Anahtar doğru ve kaydedildi. \(reason)", "exclamationmark.triangle.fill", .orange)
                    case .failed(let reason): note(reason, "xmark.circle.fill", .red)
                    default: EmptyView()
                    }
                }
                .font(.callout)
            }
            if provider == .claude, keyState == .unknown, OpenCode.isInstalled {
                LabeledContent {
                    Button("Ücretsiz başla") {
                        preferences.modelID = Model.nemotron.id
                        takeFromOpenCode()
                    }
                } label: {
                    Text("Claude anahtarın yok mu?")
                    Text("OpenCode'daki NVIDIA anahtarınla da çalışabilirim.")
                }
            }
            if provider == .claude {
                Picker("Düşünme", selection: $preferences.effort) {
                    Text("Hızlı").tag(Effort.low)
                    Text("Dengeli").tag(Effort.medium)
                    Text("Derin, daha yavaş").tag(Effort.high)
                }
            }
            if !preferences.model.isFree {
                LabeledContent("Bugün harcanan") { Text(assistant.spending.today, format: .currency(code: "USD").precision(.fractionLength(2))) }
                Toggle("Günlük harcama sınırı", isOn: $preferences.hasDailyLimit)
                if preferences.hasDailyLimit {
                    LabeledContent("Sınır") {
                        TextField("Sınır", value: $preferences.dailyLimit, format: .currency(code: "USD").precision(.fractionLength(0...2))).labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 80)
                    }
                }
            }
        } header: {
            Text("Yapay zekâ")
        } footer: {
            if provider != .claude {
                Text("Söylediklerin ve ekran görüntülerin Claude'a değil \(provider.name)'ya gider. Bu model Claude'dan daha az yeteneklidir: yanlış yere tıklayabilir, gözün üzerinde olsun.")
            }
        }
        .onChange(of: provider) {
            key = ""
            // "Ücretsiz başla" changes the model while the key is on its way.
            if keyState != .checking { keyState = assistant.hasKey ? .saved : .unknown }
        }
    }

    /// The colour is only on the symbol; coloured text would be hard to read on a light background.
    private func note(_ text: String, _ symbol: String, _ color: Color) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol).foregroundStyle(color) }
            .multilineTextAlignment(.trailing)
    }

    private func startAtLogin(_ isOn: Bool) {
        do { if isOn { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {}
        // macOS has the last word, for example when the user has forbidden it in System Settings.
        startsAtLogin = SMAppService.mainApp.status == .enabled
        if isOn && !startsAtLogin { SMAppService.openSystemSettingsLoginItems() }
    }

    private var permissions: some View {
        Section {
            ForEach(Permission.allCases) { permission in
                LabeledContent {
                    if granted[permission] == true {
                        Label("Verildi", systemImage: "checkmark").foregroundStyle(.secondary)
                    } else {
                        Button("İzin ver") {
                            Task {
                                await permission.request()
                                if permission != .accessibility { needsRestart = true }
                            }
                        }
                    }
                } label: {
                    Text(permission.name)
                    Text(permission.purpose)
                }
            }
            if needsRestart && (granted[.screen] != true || granted[.microphone] != true) {
                LabeledContent("Sistem Ayarları'nda izin verdiysen yeniden başlatınca geçerli olur") { Button("Yeniden başlat", action: Self.restart) }
            }
        } header: {
            Text("İzinler")
        }
    }

    private static func restart() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        Task {
            _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
            NSApp.terminate(nil)
        }
    }

    private var listening: some View {
        Section {
            Picker("Ne zaman dinlesin", selection: $preferences.listenMode) {
                Text("\"Jarvis\" deyince").tag(Attention.Mode.wakeWord)
                Text("Her söylediğimi").tag(Attention.Mode.always)
                Text("Yalnızca tuşa basınca").tag(Attention.Mode.holdToTalk)
            }
            Picker("Dil", selection: $preferences.language) {
                ForEach(languages.isEmpty ? [preferences.language] : languages, id: \.self) { Text(Languages.name($0)).tag($0) }
            }
            Picker("Mikrofon", selection: $preferences.microphoneUID) {
                Text("Sistemin seçtiği").tag(String?.none)
                ForEach(AudioDevice.inputs) { Text($0.name).tag(String?.some($0.uid)) }
            }
            LabeledContent("Sözümün bittiğini anlaması için bekleme") {
                Slider(value: $preferences.endSilence, in: 0.4...1.6, step: 0.05).frame(width: 150)
                Text("\(preferences.endSilence, format: .number.precision(.fractionLength(2))) sn").monospacedDigit().frame(width: 58, alignment: .trailing)
            }
        } header: {
            Text("Dinleme")
        } footer: {
            Text((preferences.listenMode == .always ? "Odadaki başka konuşmaları ve televizyonu da istek sanabilir. " : "") + "Konuşman bu Mac'te yazıya çevrilir, ses kaydı hiçbir yere gönderilmez. ⌃⌥Boşluk tuşlarını basılı tutarak her zaman doğrudan konuşabilirsin.")
        }
        .onChange(of: [preferences.language, preferences.microphoneUID ?? "", "\(preferences.endSilence)"]) {
            if assistant.isMicrophoneOn { assistant.setMicrophone(on: true) }
        }
        // With the key as the only way in, the microphone stays off in between.
        .onChange(of: preferences.listenMode) { assistant.setMicrophone(on: preferences.listenMode != .holdToTalk) }
    }

    private var voice: some View {
        Section {
            Picker("Ses", selection: $preferences.voiceID) {
                Text("En iyisi").tag(String?.none)
                ForEach(Speaker.voices(for: preferences.language), id: \.identifier) { voice in
                    Text(voice.name + (voice.quality == .default ? "" : ", yüksek kalite")).tag(String?.some(voice.identifier))
                }
            }
            Picker("Sesi nereden duyuyorsun", selection: $preferences.listensThrough) {
                Text("Kendisi anlasın").tag(Listening.automatic)
                Text("Kulaklık").tag(Listening.headphones)
                Text("Hoparlör").tag(Listening.speakers)
            }
            LabeledContent("Hız") { Slider(value: $preferences.speechRate, in: 0.4...0.65).frame(width: 150) }
            HStack {
                Button("Sesi dene") { assistant.tryVoice() }
                Button("Daha doğal ses indir") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent") { NSWorkspace.shared.open(url) }
                }
            }
        } header: {
            Text("Konuşma")
        } footer: {
            Text("Kulaklıktayken konuşmaya başlaman sözünü kesmeye yeter. Hoparlördeyken kendi sesini seninkinden ayırabilmesi için önce \"Jarvis\" de; sesi seninkini bastırıp duymazsa Esc'ye bas.")
        }
        .onChange(of: preferences.voiceID) { assistant.tryVoice() }
        .onChange(of: preferences.speechRate) { assistant.applyVoice() }
    }

    private var screen: some View {
        Section {
            Toggle("Ekranımı görebilsin", isOn: $preferences.seesScreen)
            Toggle("Ekranımı sürekli izlesin", isOn: Binding { assistant.isWatching } set: { assistant.watch($0) }).disabled(!preferences.seesScreen)
            if !preferences.model.isFree && preferences.modelID != Model.haiku.id {
                Picker("İzlerken kullandığı model", selection: $preferences.watchModelID) {
                    Text("Haiku 5.5: hızlı ve ucuz").tag(Model.haiku.id)
                    Text("\(preferences.model.name): daha dikkatli, çok daha pahalı").tag(preferences.modelID)
                }
            }
            LabeledContent("İki bakış arası en az") {
                Slider(value: $preferences.watchInterval, in: 10...120, step: 5).frame(width: 150)
                Text("\(Int(preferences.watchInterval)) sn").monospacedDigit().frame(width: 58, alignment: .trailing)
            }
        } header: {
            Text("Ekran")
        } footer: {
            Text("Ekran görüntüleri yalnızca sen bir şey isteyince, o işi yaparken ve izleme açıkken ekran değişince gönderilir." + (preferences.model.isFree ? "" : " Ekranın hiç durmadan değişirse izlemenin bir saati Haiku ile yaklaşık on sent, Opus ile iki üç dolar tutar."))
        }
        .onChange(of: preferences.seesScreen) { if !preferences.seesScreen { assistant.watch(false) } }
        .onChange(of: preferences.modelID) { before, after in if preferences.watchModelID == before && before != Model.haiku.id { preferences.watchModelID = Model.named(after).isFree ? Model.haiku.id : after } }
    }

    private func takeFromOpenCode() {
        keyState = .checking
        Task {
            do {
                let found = try await OpenCode.nvidiaKeys()
                if found.isEmpty { keyState = .failed("OpenCode'da NVIDIA anahtarı bulunamadı") } else { save(found) }
            } catch { keyState = .failed(error.localizedDescription) }
        }
    }

    /// Keeps the first of these keys that works.
    private func save(_ candidates: [String]) {
        let candidates = candidates.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return }
        keyState = .checking
        let (model, provider) = (preferences.model, provider)
        Task {
            var trouble: String?
            var accepted: String?
            for candidate in candidates where accepted == nil {
                do {
                    let client = provider == .claude
                        ? ClaudeClient(apiKey: candidate) : ClaudeClient(apiKey: candidate, baseURL: provider.address, transport: ChatTransport())
                    try await client.verifyKey(for: model)
                    accepted = candidate
                } catch let error as APIError where error.status == 401 {
                    continue
                } catch let error as APIError {
                    accepted = candidate
                    trouble = Assistant.problem(for: error, from: provider).text
                } catch {
                    return keyState = .failed(Assistant.problem(for: error, from: provider).text)
                }
            }
            guard let accepted else { return keyState = .failed("Bu anahtar kabul edilmedi") }
            do {
                try KeyStore.save(accepted, for: provider)
                key = ""
                keyState = trouble.map { .blocked($0) } ?? .works
                assistant.dismissProblem()
                assistant.greet()
            } catch { keyState = .failed(error.localizedDescription) }
        }
    }
}
