import SwiftUI

struct TranslationSettingsScreen: View {
    @State private var store = TranslationStore.shared
    @State private var keyField = ""
    @State private var editing = false
    @State private var checking = false
    @State private var result: String?
    @State private var failed = false

    private var target: String { TranslationPolicy.name(for: TranslationPolicy.targetLanguage) }

    var body: some View {
        List {
            Section {
                Toggle("Translate automatically", isOn: $store.isEnabled)
                if store.isEnabled {
                    LabeledContent("Translate to", value: target)
                    LabeledContent("Engine", value: store.engine == .deepL ? "DeepL" : "Apple (on device)")
                }
            }
            Section {
                Link(destination: URL(string: "https://app.deepl.com/your-account/keys")!) {
                    Label("Create a DeepL key", systemImage: "arrow.up.right.square")
                }
                if store.deepLKey == nil || editing {
                    SecureField("DeepL API key", text: $keyField)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(checking)
                        .onSubmit(check)
                    Button(checking ? "Checking…" : "Save & check key", action: check)
                        .disabled(checking || newKey.isEmpty)
                }
                if editing {
                    Button("Cancel") {
                        editing = false
                        keyField = ""
                        result = nil
                    }
                    .disabled(checking)
                } else if store.deepLKey != nil {
                    Menu(checking ? "Checking…" : "Manage key") {
                        Button("Check usage", systemImage: "chart.bar", action: check)
                        Button("Replace key", systemImage: "key") {
                            editing = true
                            result = nil
                        }
                        Button("Remove key", systemImage: "trash", role: .destructive) {
                            store.deepLKey = nil
                            result = nil
                        }
                    }
                    .disabled(checking)
                }
                if let result {
                    Label(result, systemImage: failed ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(failed ? .red : .green)
                        .font(.footnote)
                }
            } header: {
                Text(store.deepLKey == nil ? "DeepL (optional)" : "DeepL connected")
            } footer: {
                Text("With a key, post text is sent to DeepL for translation.")
            }
        }
        .navigationTitle("Translation")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: checking) {
            guard checking else { return }
            await verify(keyToCheck)
        }
    }

    private var newKey: String { keyField.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var keyToCheck: String { editing || store.deepLKey == nil ? newKey : store.deepLKey ?? "" }

    private func check() {
        guard !checking, !keyToCheck.isEmpty else { return }
        result = nil
        checking = true
    }

    private func verify(_ key: String) async {
        defer { checking = false }
        do {
            let used = try await DeepL.verify(key: key)
            guard !Task.isCancelled else { return }
            if store.deepLKey != key { store.deepLKey = key }
            keyField = ""
            editing = false
            failed = false
            result = used.map { "Connected · \($0.formatted(.percent.precision(.fractionLength(0)))) used" } ?? "Connected"
        } catch {
            guard !Task.isCancelled else { return }
            failed = true
            result = (error as? DeepL.Failure) == .badKey ? "Invalid DeepL key." : "Couldn’t verify key. Try again."
        }
    }
}
