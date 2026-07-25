import SwiftUI

/// App-password sign-in. Passwords go straight into `createSession` over TLS and are
/// never stored — only the resulting tokens are kept (in the Keychain).
struct LoginScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var identifier = ""
    @State private var password = ""
    @State private var service = "https://bsky.social"
    @State private var showAdvanced = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Handle or email", text: $identifier)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("App password", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("Sign in with Bluesky")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Use an **app password** — create one in the Bluesky app under Settings → Privacy and Security → App Passwords. Your main password is never needed.")
                        Link("Create an app password", destination: URL(string: "https://bsky.app/settings/app-passwords")!)
                    }
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        TextField("PDS host", text: $service)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button {
                        Task { await signIn() }
                    } label: {
                        if busy {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Text("Sign in").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || identifier.isEmpty || password.isEmpty)
                }
                .listRowBackground(Color.clear)
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func signIn() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let url = URL(string: service.trimmingCharacters(in: .whitespaces)) ?? defaultPDS
            try await session.login(identifier: identifier, password: password, service: url)
            InteractionStore.shared.reset()
            BoardsStore.shared.reset()
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}
