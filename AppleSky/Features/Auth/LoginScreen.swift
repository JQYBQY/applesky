import SwiftUI
import AuthenticationServices

/// OAuth sign-in for new and remembered accounts.
struct LoginScreen: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    @State private var identifier = ""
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
                        TextField("you.bsky.social", text: $identifier)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .submitLabel(.go)
                            .onSubmit { Task { await signInOAuth() } }
                        Button {
                            Task { await signInOAuth() }
                        } label: {
                            if busy && continuing == nil {
                                ProgressView()
                            } else {
                                Text("Sign in")
                                    .lineLimit(1)
                            }
                        }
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

                    Button("Sign in with email", systemImage: "envelope") {
                        Task { await signInOAuth(email: true) }
                    }
                    .disabled(busy)
                } footer: {
                    Text("For email, enter your address on Bluesky’s sign-in page.")
                }

                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    Button("Create a new account") { showingSignUp = true }
                }
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .sheet(isPresented: $showingSignUp) { SignUpScreen() }
            .onChange(of: identifier) { _, typed in suggest(typed) }
            .onDisappear {
                lookup?.cancel()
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
            Task { await continueAs(login) }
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

    private func continueAs(_ login: SavedLogin) async {
        guard !busy else { return }
        continuing = login.did
        defer { continuing = nil }
        picked = login.handle
        identifier = login.handle
        await signInOAuth()
    }

    // MARK: Handle typeahead

    /// Suggests accounts as you type. The AppView's typeahead covers the federated network
    /// — whatever PDS an account lives on — and an exact handle is resolved directly, so
    /// servers the AppView has never indexed still turn up.
    private func suggest(_ typed: String) {
        lookup?.cancel()
        let query = LoginIdentifier(typed).value.lowercased()
        guard !query.hasPrefix("did:") else { suggestions = []; return }
        guard query.count >= 2 else { suggestions = []; return }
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

    private func signInOAuth(email: Bool = false) async {
        guard !busy else { return }
        lookup?.cancel()
        suggestions = []
        let viaEmail = email || LoginIdentifier(continuing ?? identifier).isEmail
        busy = true
        error = nil
        defer { busy = false }
        do {
            let pending = try await session.beginOAuth(
                identifier: viaEmail ? nil : (continuing ?? identifier))
            let callback = try await webAuthenticationSession.authenticate(
                using: pending.authorizeURL,
                callbackURLScheme: ATOAuth.Config.production.callbackScheme,
                preferredBrowserSession: viaEmail ? .ephemeral : nil)
            try await session.completeOAuth(pending: pending, callback: callback)
            finishLogin()
        } catch is CancellationError {
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func finishLogin() {
        session.endedSession = nil
        InteractionStore.shared.reset()
        BoardsStore.shared.reset()
        SavedThreadsStore.shared.reset()
        dismiss()
    }
}
