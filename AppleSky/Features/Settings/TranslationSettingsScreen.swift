import SwiftUI
import Translation

/// Translation preferences: the on/off switch, and the optional DeepL key.
struct TranslationSettingsScreen: View {
    @State private var store = TranslationStore.shared
    @State private var keyField = ""
    @State private var checking = false
    @State private var checkResult: String?
    @State private var checkFailed = false

    private var target: String { TranslationPolicy.name(for: TranslationPolicy.targetLanguage) }

    var body: some View {
        List {
            Section {
                Toggle("Translate posts automatically",
                       isOn: Binding(get: { store.isEnabled }, set: { store.isEnabled = $0 }))
            } footer: {
                Text("Posts written in a language you don't read are translated into \(target). Every translated post says so and can be switched back to the original with one tap.")
            }

            if store.isEnabled {
                Section {
                    LabeledContent("Engine", value: store.engine == .deepL ? "DeepL" : "Apple (on device)")
                } footer: {
                    Text(store.engine == .deepL
                         ? "Posts are sent to DeepL with your key. Nothing is downloaded to this iPhone."
                         : "Translation happens on this iPhone — no post ever leaves it, and it works offline. iOS asks once per language before downloading it; until you accept, posts in that language show a Translate button instead.")
                }

                Section {
                    SecureField("DeepL API key", text: $keyField)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(save)
                    Button(checking ? "Checking…" : "Save & check key", action: save)
                        .disabled(checking || keyField.trimmingCharacters(in: .whitespaces).isEmpty)
                    if store.deepLKey != nil {
                        Button("Remove key", role: .destructive) {
                            store.deepLKey = nil
                            keyField = ""
                            checkResult = nil
                        }
                    }
                    if let checkResult {
                        Label(checkResult, systemImage: checkFailed ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(checkFailed ? .red : .green)
                            .font(.footnote)
                    }
                } header: {
                    Text("DeepL (optional)")
                } footer: {
                    Text("Own a DeepL key? Paste it here and AppleSky translates with DeepL instead — better with slang, and it never downloads a language to your iPhone. A free key handles 500,000 characters a month. AppleSky has no key of its own and costs nothing without one.\n\nGet a free key at deepl.com/pro-api.")
                }
            }
        }
        .navigationTitle("Translation")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { keyField = store.deepLKey ?? "" }
    }

    private func save() {
        let key = keyField.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        checking = true
        checkResult = nil
        Task {
            do {
                let used = try await DeepL.verify(key: key)
                store.deepLKey = key
                checkFailed = false
                if let used {
                    checkResult = "Key works — \(Int(used * 100))% of this month's characters used."
                } else {
                    checkResult = "Key works."
                }
            } catch DeepL.Failure.badKey {
                checkFailed = true
                checkResult = "DeepL rejected that key."
            } catch {
                checkFailed = true
                checkResult = "Couldn't reach DeepL. Check your connection and try again."
            }
            checking = false
        }
    }
}
