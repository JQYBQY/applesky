import SwiftUI

/// Create an account on any AT Protocol server.
///
/// Self-hosted PDS hosts accept `com.atproto.server.createAccount` straight from a client.
/// bsky.social puts a captcha in front of signup, which no native client can complete on its
/// own — when the server says so, this hands off to Bluesky's own signup page and comes back
/// to the sign-in screen afterwards.
struct SignUpScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var host = "https://bsky.social"
    @State private var description: SessionStore.ServerDescription?
    @State private var describing = false

    @State private var email = ""
    @State private var handle = ""
    @State private var domain = ".bsky.social"
    @State private var password = ""
    @State private var inviteCode = ""
    @State private var busy = false
    @State private var error: String?
    @State private var needsWebSignup = false

    private var domains: [String] { description?.availableUserDomains ?? [".bsky.social"] }
    private var inviteRequired: Bool { description?.inviteCodeRequired == true }
    private var fullHandle: String { handle.trimmingCharacters(in: .whitespaces) + domain }
    private var canSubmit: Bool {
        !busy && !email.isEmpty && !handle.isEmpty && password.count >= 8
            && (!inviteRequired || !inviteCode.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://bsky.social", text: $host)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .onSubmit { Task { await describe() } }
                    if describing { ProgressView() }
                } header: {
                    Text("Server")
                } footer: {
                    Text("The server that will host your account and your posts. You can move to another one later without losing your handle or followers.")
                }

                Section("Your account") {
                    TextField("Email", text: $email)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.emailAddress)

                    HStack(spacing: 4) {
                        TextField("handle", text: $handle)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if domains.count > 1 {
                            Picker("", selection: $domain) {
                                ForEach(domains, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                        } else {
                            Text(domain).foregroundStyle(.secondary)
                        }
                    }

                    SecureField("Password (8+ characters)", text: $password)
                        .textContentType(.newPassword)

                    if inviteRequired {
                        TextField("Invite code", text: $inviteCode)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                if !handle.isEmpty {
                    Section { LabeledContent("You'll be", value: "@\(fullHandle)") }
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        if needsWebSignup {
                            Button("Sign up on the web instead") {
                                openURL(URL(string: "https://bsky.app/")!)
                            }
                        }
                    }
                }

                if let links = description?.links {
                    Section {
                        if let terms = links.termsOfService, let url = URL(string: terms) {
                            Link("Terms of service", destination: url)
                        }
                        if let privacy = links.privacyPolicy, let url = URL(string: privacy) {
                            Link("Privacy policy", destination: url)
                        }
                    } footer: {
                        Text("Creating an account means agreeing to this server's terms.")
                    }
                }
            }
            .navigationTitle("Create account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Creating…" : "Create") { Task { await create() } }
                        .disabled(!canSubmit)
                }
            }
            .onChange(of: host) { Task { await describe() } }
            .task { await describe() }
        }
    }

    private func describe() async {
        guard let url = normalizedHost() else { return }
        describing = true
        defer { describing = false }
        description = try? await session.describeServer(url)
        if let first = description?.availableUserDomains?.first { domain = first }
    }

    private func normalizedHost() -> URL? {
        var text = host.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        return URL(string: text)
    }

    private func create() async {
        guard let url = normalizedHost() else { return }
        busy = true
        defer { busy = false }
        error = nil
        needsWebSignup = false
        do {
            try await session.createAccount(service: url, email: email, handle: fullHandle,
                                            password: password, inviteCode: inviteCode)
            dismiss()
        } catch let e as XRPCError {
            error = e.message ?? e.code ?? "Sign-up failed."
            // bsky.social gates signup behind hCaptcha, which a native client can't answer.
            let text = ((e.message ?? "") + (e.code ?? "")).lowercased()
            needsWebSignup = text.contains("captcha") || text.contains("verification")
        } catch {
            self.error = friendlyError(error)
        }
    }
}
