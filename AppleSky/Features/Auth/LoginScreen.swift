import SwiftUI
import AuthenticationServices

/// Sign in with Bluesky.
///
/// Primary path is **OAuth**: the password is only ever typed into bsky.social's own page
/// inside a system browser sheet; the app receives DPoP-bound tokens tied to a P-256 key
/// generated on-device and kept in the Keychain. App-password login remains as a fallback
/// (self-hosted PDS setups, older servers).
struct LoginScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    @State private var identifier = ""
    @State private var busy = false
    @State private var error: String?

    // App-password fallback
    @State private var showFallback = false
    @State private var password = ""
    @State private var service = "https://bsky.social"

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Handle (e.g. you.bsky.social)", text: $identifier)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await signInOAuth() } }
                    Button {
                        Task { await signInOAuth() }
                    } label: {
                        if busy && !showFallback {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            Text("Sign in with Bluesky").frame(maxWidth: .infinity)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy)
                } header: {
                    Text("Sign in")
                } footer: {
                    Text("Opens Bluesky in a secure browser sheet — your password is never entered in this app. Leave the handle empty to pick your account on bsky.social.")
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    DisclosureGroup("App password (advanced)", isExpanded: $showFallback) {
                        SecureField("App password", text: $password)
                            .textContentType(.password)
                        TextField("PDS host", text: $service)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        Button(busy && showFallback ? "Signing in…" : "Sign in with app password") {
                            Task { await signInAppPassword() }
                        }
                        .disabled(busy || identifier.isEmpty || password.isEmpty)
                        Link("Create an app password", destination: URL(string: "https://bsky.app/settings/app-passwords")!)
                            .font(.footnote)
                    }
                } footer: {
                    Text("Only needed for servers that don't support OAuth yet. Prefer \"Sign in with Bluesky\" above.")
                }
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func signInOAuth() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let pending = try await session.beginOAuth(
                identifier: identifier.trimmingCharacters(in: .whitespaces).isEmpty ? nil : identifier)
            let callback = try await webAuthenticationSession.authenticate(
                using: pending.authorizeURL,
                callbackURLScheme: ATOAuth.Config.production.callbackScheme)
            try await session.completeOAuth(pending: pending, callback: callback)
            finishLogin()
        } catch is CancellationError {
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func signInAppPassword() async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let url = URL(string: service.trimmingCharacters(in: .whitespaces)) ?? defaultPDS
            try await session.login(identifier: identifier, password: password, service: url)
            finishLogin()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func finishLogin() {
        InteractionStore.shared.reset()
        BoardsStore.shared.reset()
        dismiss()
    }
}
