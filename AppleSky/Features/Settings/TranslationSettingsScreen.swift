import SwiftUI

enum TranslationDisplay {
    static func mask(_ key: String) -> String {
        let free = key.hasSuffix(":fx")
        let body = key.dropLast(free ? 3 : 0)
        guard body.count >= 8 else { return "••••" }
        return "•••• " + body.suffix(4) + (free ? ":fx" : "")
    }

    static func usage(_ ratio: Double?) -> String {
        guard let ratio, ratio.isFinite, ratio >= 0 else { return "Unavailable" }
        return ratio.formatted(.percent.precision(.fractionLength(0...1))) + " used"
    }
}

struct TranslationSettingsScreen: View {
    @State private var store = TranslationStore.shared
    @Environment(\.scenePhase) private var phase
    @State private var keyField = ""
    @State private var editing = false
    @State private var revealed = false
    @State private var confirmRemoval = false
    @State private var checking = false
    @State private var usage: Double?
    @State private var failure: String?
    @State private var request = 0

    private var target: String { TranslationPolicy.name(for: TranslationPolicy.targetLanguage) }
    private var newKey: String { keyField.trimmingCharacters(in: .whitespacesAndNewlines) }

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
                if let saved = store.deepLKey {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("API key").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: revealed && phase == .active ? saved : TranslationDisplay.mask(saved))
                                .font(.system(.subheadline, design: .monospaced))
                                .fixedSize(horizontal: false, vertical: true)
                                .privacySensitive()
                        }
                        Spacer()
                        Button(revealed ? "Hide key" : "Show key", systemImage: revealed ? "eye.slash" : "eye") {
                            revealed.toggle()
                        }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
                    }
                    VStack(spacing: 8) {
                        HStack {
                            Text("Usage")
                            Spacer()
                            Text(checking && !editing ? "Checking…" : TranslationDisplay.usage(usage))
                                .foregroundStyle(.secondary).monospacedDigit()
                            Button("Refresh usage", systemImage: "arrow.clockwise") { request += 1 }
                                .buttonStyle(.borderless).labelStyle(.iconOnly).disabled(checking || editing)
                        }
                        if let usage { ProgressView(value: min(1, max(0, usage))) }
                    }
                    if !editing {
                        Button("Replace key") { editing = true; revealed = false; failure = nil }
                            .disabled(checking)
                        Button("Remove key", role: .destructive) { confirmRemoval = true }
                            .disabled(checking)
                            .confirmationDialog("Remove this DeepL key?", isPresented: $confirmRemoval, titleVisibility: .visible) {
                                Button("Remove key", role: .destructive) {
                                    revealed = false; failure = nil; usage = nil; store.deepLKey = nil
                                }
                            }
                    }
                }
                if store.deepLKey == nil || editing {
                    SecureField("DeepL API key", text: $keyField)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .disabled(checking).onSubmit(save)
                    Button(action: save) {
                        Label(checking ? "Checking…" : "Save & check key", systemImage: "checkmark.shield")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 4)
                            .frame(minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .disabled(checking || newKey.isEmpty)
                    if editing {
                        Button("Cancel") { editing = false; keyField = ""; failure = nil }
                            .disabled(checking)
                    }
                    Link(destination: URL(string: "https://app.deepl.com/your-account/keys")!) {
                        Label("Create a DeepL key", systemImage: "arrow.up.right.square")
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red).font(.footnote) }
            } header: {
                Text(store.deepLKey == nil ? "DeepL (optional)" : "DeepL")
            } footer: {
                Text("With a key, post text is sent to DeepL for translation.")
            }
        }
        .navigationTitle("Translation")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: phase) { _, next in if next != .active { revealed = false } }
        .onDisappear { revealed = false; keyField = ""; editing = false }
        .task(id: request) { await verify() }
    }

    private func save() {
        guard !checking, !newKey.isEmpty else { return }
        request += 1
    }

    private func verify() async {
        let previous = store.deepLKey
        let replacing = editing || previous == nil
        let key = replacing ? newKey : previous ?? ""
        guard !key.isEmpty else { return }
        checking = true
        failure = nil
        if !replacing { usage = nil }
        defer { checking = false }
        do {
            let ratio = try await DeepL.verify(key: key)
            guard !Task.isCancelled, store.deepLKey == previous else { return }
            if replacing {
                guard key == newKey else { return }
                store.deepLKey = key
                keyField = ""; editing = false; revealed = false
            }
            usage = ratio
        } catch {
            guard !Task.isCancelled, store.deepLKey == previous else { return }
            failure = (error as? DeepL.Failure) == .badKey ? "Invalid DeepL key." :
                (replacing ? "Couldn’t verify key. Try again." : "Couldn’t load usage. Tap refresh to retry.")
        }
    }
}
