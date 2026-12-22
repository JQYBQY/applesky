import SwiftUI
import AuthenticationServices

/// One sign-in form. Handles and remembered accounts use OAuth, while
/// hosted email addresses reveal an inline password field.
struct LoginScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    @State private var identifier = ""
    @State private var password = ""
    @State private var verificationCode = ""
    @State private var needsCode = false
    @State private var submission: Task<Void, Never>?
    @FocusState private var focus: Field?
    private enum Field { case password, code }

    private var email: String? { LoginIdentifier(identifier).email }
    @State private var busy = false
    @State private var error: String?

    // Handle typeahead
    @State private var suggestions: [ProfileViewBasic] = []
    @State private var lookup: Task<Void, Never>?
    @State private var picked: String?

    // Sign-up
    @State private var showingSignUp = false

    /// The remembered account being signed back in.
    @State private var continuing: String?

    var body: some View {
        NavigationStack {
            Form {
                if let ended = session.endedSession {
                    Section {
                        Label("Sign in again as @\(ended.handle).",
                              systemImage: "clock.arrow.circlepath")
                            .font(.subheadline)
                    }
                }

                if !rememberedLogins.isEmpty {
                    Section {
                        ForEach(rememberedLogins) { login in
                            savedLoginRow(login)
                        }
                    } header: {
                        Text("On this device")
                    } footer: {
                        Text("Swipe an account to remove it from this device.")
                    }
                }

                Section {
                    HStack(spacing: 10) {
                        TextField("Email or handle", text: $identifier)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.emailAddress)
                            .privacySensitive()
                            .disabled(busy)
                            .submitLabel(.go)
                            .onSubmit { submit() }
                        Button {
                            submit()
                        } label: {
                            if busy && continuing == nil {
                                ProgressView()
                            } else {
                                Text("Sign in")
                                    .lineLimit(1)
                            }
                        }
                        .accessibilityIdentifier("Login.submit")
                        .buttonStyle(.borderedProminent)
                        .disabled(busy)
                        .fixedSize()
                    }

                    ForEach(suggestions) { profile in
                        Button {
                            pick(profile)
                        } label: {
                            HStack(spacing: 10) {
                                AvatarView(url: profile.avatar, size: 28)
                                VStack(alignment: .leading, spacing: 1) {
                                    if profile.displayName?.isEmpty == false {
                                        Text(profile.name)
                                            .font(.subheadline)
                                            .lineLimit(1)
                                    }
                                    Text("@\(profile.handle)")
                                        .font(profile.displayName?.isEmpty == false ? .caption : .subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("handle-suggestion")
                    }

                    if email != nil {
                        SecureField("Bluesky password", text: $password)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive()
                            .focused($focus, equals: .password)
                            .submitLabel(.go)
                            .disabled(busy)
                            .onSubmit { submit() }
                            .onChange(of: password) {
                                needsCode = false
                                verificationCode = ""
                                error = nil
                            }
                        if needsCode {
                            TextField("Email verification code", text: $verificationCode)
                                .textContentType(.oneTimeCode)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .keyboardType(.asciiCapable)
                                .privacySensitive()
                                .focused($focus, equals: .code)
                                .submitLabel(.go)
                                .disabled(busy)
                                .onAppear {
                                    // Request focus after the conditional code field is mounted.
                                    focus = .code
                                }
                                .onSubmit { submit() }
                        }
                    }
                } footer: {
                    if email != nil {
                        Text("Use your Bluesky password or an app password. AppleSky sends it directly to Bluesky and does not save it.")
                    } else {
                        Text("Enter your Bluesky email or handle. Start with @ for handle suggestions.")
                    }
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button("Create a new account") {
                        clearCredentials()
                        showingSignUp = true
                    }
                    .disabled(busy)
                }
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        submission?.cancel()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showingSignUp) { SignUpScreen() }
            .onChange(of: identifier) { _, typed in
                clearCredentials()
                suggest(typed)
            }
            .onDisappear {
                lookup?.cancel()
                submission?.cancel()
                clearCredentials()
                session.endedSession = nil
            }
        }
    }

    // MARK: Remembered accounts

    /// Accounts remembered on this phone that aren't signed in right now, the one whose session
    /// just ended first.
    private var rememberedLogins: [SavedLogin] {
        let signedIn = Set(session.accounts.map(\.did))
        var logins = session.savedLogins.filter { !signedIn.contains($0.did) }
        if let ended = session.endedSession, let i = logins.firstIndex(where: { $0.did == ended.did }) {
            logins.insert(logins.remove(at: i), at: 0)
        }
        return logins
    }

    private func savedLoginRow(_ login: SavedLogin) -> some View {
        Button {
            submit(remembered: login)
        } label: {
            HStack(spacing: 12) {
                AvatarView(url: login.avatar, size: 40)
                Text("@\(login.handle)")
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if continuing == login.did {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .swipeActions {
            Button("Remove", role: .destructive) { session.forgetLogin(did: login.did) }
        }
        .accessibilityLabel("Continue as @\(login.handle)")
        .accessibilityIdentifier("saved-login")
    }

    private func clearCredentials() {
        password = ""
        verificationCode = ""
        needsCode = false
        error = nil
    }

    private func submit(remembered: SavedLogin? = nil) {
        guard !busy else { return }
        let login = LoginIdentifier(remembered?.did ?? identifier)
        switch login.route {
        case .incompleteEmail:
            error = HostedEmailLogin.Failure.invalidEmail.localizedDescription
            return
        case .email:
            if password.isEmpty { focus = .password; return }
            if needsCode && verificationCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                focus = .code
                return
            }
        case .oauth:
            clearCredentials()
        }
        lookup?.cancel()
        suggestions = []
        busy = true
        error = nil
        continuing = remembered?.did
        submission = Task {
            defer {
                busy = false
                continuing = nil
                submission = nil
            }
            do {
                try Task.checkCancellation()
                switch login.route {
                case .email(let address):
                    try await session.signInWithEmail(address, password: password, code: verificationCode)
                case .oauth(let value):
                    let pending = try await session.beginOAuth(identifier: value)
                    try Task.checkCancellation()
                    let callback = try await webAuthenticationSession.authenticate(
                        using: pending.authorizeURL,
                        callbackURLScheme: ATOAuth.Config.production.callbackScheme)
                    try Task.checkCancellation()
                    try await session.completeOAuth(pending: pending, callback: callback)
                case .incompleteEmail: return
                }
                clearCredentials()
                finishLogin()
            } catch is CancellationError {
            } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            } catch let failure as HostedEmailLogin.Failure {
                if failure == .verificationRequired || failure == .invalidCode {
                    verificationCode = ""
                    // The field takes focus on appearance for the first challenge.
                    if needsCode { focus = .code }
                    needsCode = true
                } else if failure == .expiredCode || failure == .rejected {
                    needsCode = false
                    verificationCode = ""
                }
                error = failure.localizedDescription
            } catch {
                if login.isEmail {
                    self.error = HostedEmailLogin.Failure.unavailable.localizedDescription
                } else {
                    self.error = friendlyError(error)
                }
            }
        }
    }

    // MARK: Handle typeahead

    /// Suggests accounts as you type. The AppView's typeahead covers the federated network
    /// — whatever PDS an account lives on — and an exact handle is resolved directly, so
    /// servers the AppView has never indexed still turn up.
    private func suggest(_ typed: String) {
        lookup?.cancel()
        guard let query = LoginIdentifier(typed).suggestionQuery else { suggestions = []; return }
        // Picking a suggestion writes it into the field; don't turn around and re-suggest it.
        guard query != picked?.lowercased() else { suggestions = []; return }
        lookup = Task {
            try? await Task.sleep(for: .milliseconds(250))   // debounce a keystroke burst
            guard !Task.isCancelled else { return }
            let transport = session.transport
            var found = (try? await BskyAPI.searchActorsTypeahead(transport, q: query, limit: 8)) ?? []
            if query.contains("."),
               !found.contains(where: { $0.handle.caseInsensitiveCompare(query) == .orderedSame }),
               let did = try? await BskyAPI.resolveHandleAnywhere(transport, handle: query) {
                found.insert(ProfileViewBasic(did: did, handle: query, displayName: nil,
                                              avatar: nil, labels: nil, viewer: nil,
                                              associated: nil), at: 0)
            }
            guard !Task.isCancelled else { return }
            suggestions = found
        }
    }

    private func pick(_ profile: ProfileViewBasic) {
        lookup?.cancel()
        picked = profile.handle
        identifier = profile.handle
        suggestions = []
    }

    private func finishLogin() {
        session.endedSession = nil
        InteractionStore.shared.reset()
        BoardsStore.shared.reset()
        dismiss()
    }
}
