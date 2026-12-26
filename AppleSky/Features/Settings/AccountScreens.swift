import SwiftUI

/// Everything about the account itself rather than the app: handle, email, app passwords,
/// a copy of your data, and the two ways to leave.
///
/// All of it talks to your PDS directly. Nothing here is possible for an OAuth session that
/// wasn't granted the scope, so failures surface the server's own message rather than
/// pretending the action isn't available.
struct AccountScreen: View {
    @Environment(SessionStore.self) private var session

    @State private var showingHandle = false
    @State private var showingEmail = false
    @State private var showingDelete = false
    @State private var confirmDeactivate = false
    @State private var exporting = false
    @State private var exportURL: URL?
    @State private var error: String?
    @State private var notice: String?

    var body: some View {
        List {
            if let account = session.active {
                Section("Signed in as") {
                    LabeledContent("Handle", value: "@\(account.handle)")
                    LabeledContent("DID", value: account.did)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    LabeledContent("Host", value: account.pds.host() ?? account.pds.absoluteString)
                    LabeledContent("Sign-in", value: account.isOAuth ? "OAuth" : "App password")
                }

                Section("Identity") {
                    Button("Change handle", systemImage: "at") { showingHandle = true }
                    Button("Change email", systemImage: "envelope") { showingEmail = true }
                }

                Section {
                    NavigationLink {
                        AppPasswordsScreen()
                    } label: {
                        Label("App passwords", systemImage: "key")
                    }
                } footer: {
                    Text("App passwords let other Bluesky clients sign in without your real password. Revoking one signs that client out.")
                }

                Section {
                    Button {
                        Task { await exportRepo(account) }
                    } label: {
                        if exporting {
                            HStack { ProgressView(); Text("Exporting…") }
                        } else {
                            Label("Export my data", systemImage: "square.and.arrow.down")
                        }
                    }
                    .disabled(exporting)
                    if let exportURL {
                        ShareLink(item: exportURL) {
                            Label("Share export", image: "SharePlane")
                        }
                    }
                } header: {
                    Text("Your data")
                } footer: {
                    Text("A CAR file containing every record you've written — posts, likes, follows, boards. Blobs (images and video) aren't included.")
                }

                Section {
                    Button("Deactivate account", role: .destructive) { confirmDeactivate = true }
                    Button("Delete account permanently", role: .destructive) { showingDelete = true }
                } header: {
                    Text("Leaving")
                } footer: {
                    Text("Deactivating hides your account and can be undone by signing in again. Deleting is permanent and cannot.")
                }

                if let notice {
                    Section { Label(notice, systemImage: "checkmark.circle").foregroundStyle(.green) }
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                }
            } else {
                ContentUnavailableView("Not signed in", systemImage: "person.crop.circle")
            }
        }
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingHandle) { ChangeHandleSheet { notice = $0 } }
        .sheet(isPresented: $showingEmail) { ChangeEmailSheet { notice = $0 } }
        .sheet(isPresented: $showingDelete) { DeleteAccountSheet() }
        .confirmationDialog("Deactivate your account?", isPresented: $confirmDeactivate, titleVisibility: .visible) {
            Button("Deactivate", role: .destructive) { Task { await deactivate() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your posts stop being served. Signing in again reactivates it.")
        }
    }

    private func exportRepo(_ account: Account) async {
        exporting = true
        defer { exporting = false }
        error = nil
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(account.handle)-\(Int(Date().timeIntervalSince1970)).car")
        do {
            try await session.withAuthRetry { [did = account.did] t in
                try await BskyAPI.exportRepo(t, did: did, to: destination)
            }
            exportURL = destination
            notice = "Export ready — share it to save it somewhere."
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func deactivate() async {
        do {
            try await session.withAuthRetry { t in try await BskyAPI.deactivateAccount(t) }
            if let did = session.activeDid { await session.logout(did: did) }
        } catch {
            self.error = friendlyError(error)
        }
    }
}

// MARK: - Handle

private struct ChangeHandleSheet: View {
    var onDone: (String) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var handle = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("you.bsky.social", text: $handle)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                } footer: {
                    Text("A hosted handle (…\u{200B}.bsky.social) is available immediately. A domain you own only works once its DNS TXT record or /.well-known/atproto-did points at your DID.")
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .navigationTitle("Change handle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(busy || handle.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await session.withAuthRetry { [handle] t in try await BskyAPI.updateHandle(t, handle: handle) }
            // The stored account still carries the old handle until the session refreshes.
            if let did = session.activeDid { try? await session.refresh(did: did) }
            onDone("Handle changed to @\(handle).")
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

// MARK: - Email

private struct ChangeEmailSheet: View {
    var onDone: (String) -> Void

    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var token = ""
    @State private var tokenRequired = false
    @State private var requested = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("New email", text: $email)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.emailAddress)
                } footer: {
                    Text("Most servers email a confirmation code to your current address before letting you change it.")
                }

                if tokenRequired {
                    Section("Confirmation code") {
                        TextField("Code from your current email", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button(requested ? "Resend code" : "Send confirmation code") {
                        Task { await requestCode() }
                    }
                    .disabled(busy)
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .navigationTitle("Change email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "Saving…" : "Save") { Task { await save() } }
                        .disabled(busy || email.trimmingCharacters(in: .whitespaces).isEmpty
                                  || (tokenRequired && token.isEmpty))
                }
            }
        }
    }

    private func requestCode() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            let requirement = try await session.withAuthRetry { t in try await BskyAPI.requestEmailUpdate(t) }
            tokenRequired = requirement.tokenRequired ?? false
            requested = true
            if !tokenRequired { error = "This server doesn't need a code — just save." }
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func save() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await session.withAuthRetry { [email, token] t in
                try await BskyAPI.updateEmail(t, email: email, token: token)
            }
            onDone("Email updated. Check the new address for a confirmation link.")
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}

// MARK: - App passwords

struct AppPasswordsScreen: View {
    @Environment(SessionStore.self) private var session

    @State private var passwords: [BskyAPI.AppPassword] = []
    @State private var loading = false
    @State private var creating = false
    @State private var newName = ""
    @State private var privileged = false
    @State private var created: BskyAPI.CreatedAppPassword?
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach(passwords) { password in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(password.name)
                        HStack(spacing: 6) {
                            if let createdAt = password.createdAt {
                                let age = relativeTime(createdAt)
                                Text(age == "now" ? "Created just now" : "Created \(age) ago")
                            }
                            if password.privileged == true {
                                Label("Can access DMs", systemImage: "bubble.left")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Revoke", role: .destructive) {
                            Task { await revoke(password) }
                        }
                    }
                }
                if passwords.isEmpty && !loading {
                    Text("No app passwords.").foregroundStyle(.secondary)
                }
            } footer: {
                Text("Swipe to revoke. Anything signed in with a revoked password is signed out immediately.")
            }

            Section("New app password") {
                TextField("Name (e.g. “Laptop browser”)", text: $newName)
                Toggle("Allow access to DMs", isOn: $privileged)
                Button(creating ? "Creating…" : "Create") { Task { await create() } }
                    .disabled(creating || newName.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if let created {
                Section {
                    Text(created.password)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                    Button("Copy", systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = created.password
                    }
                } header: {
                    Text("“\(created.name)”")
                } footer: {
                    Text("Copy it now — your server will never show it again.")
                }
            }

            if let error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
            }
        }
        .navigationTitle("App passwords")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            passwords = try await session.withAuthRetry { t in try await BskyAPI.appPasswords(t) }
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func create() async {
        creating = true
        defer { creating = false }
        error = nil
        do {
            created = try await session.withAuthRetry { [newName, privileged] t in
                try await BskyAPI.createAppPassword(t, name: newName.trimmingCharacters(in: .whitespaces),
                                                    privileged: privileged)
            }
            newName = ""
            privileged = false
            await load()
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func revoke(_ password: BskyAPI.AppPassword) async {
        do {
            try await session.withAuthRetry { [name = password.name] t in
                try await BskyAPI.revokeAppPassword(t, name: name)
            }
            passwords.removeAll { $0.name == password.name }
        } catch {
            self.error = friendlyError(error)
        }
    }
}

// MARK: - Deletion

private struct DeleteAccountSheet: View {
    @Environment(SessionStore.self) private var session
    @Environment(\.dismiss) private var dismiss

    @State private var token = ""
    @State private var password = ""
    @State private var requested = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("This cannot be undone. Your posts, likes, follows and boards are removed from the network.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }

                Section {
                    Button(requested ? "Resend deletion code" : "Email me a deletion code") {
                        Task { await requestCode() }
                    }
                    .disabled(busy)
                } footer: {
                    Text("Your server emails a one-time code to confirm it's really you.")
                }

                if requested {
                    Section("Confirm") {
                        TextField("Deletion code", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Your password", text: $password)
                            .textContentType(.password)
                    }
                }

                if let error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
            }
            .navigationTitle("Delete account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .destructiveAction) {
                    Button(busy ? "Deleting…" : "Delete forever", role: .destructive) {
                        Task { await deleteAccount() }
                    }
                    .disabled(busy || !requested || token.isEmpty || password.isEmpty)
                }
            }
        }
    }

    private func requestCode() async {
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await session.withAuthRetry { t in try await BskyAPI.requestAccountDelete(t) }
            requested = true
        } catch {
            self.error = friendlyError(error)
        }
    }

    private func deleteAccount() async {
        guard let did = session.activeDid else { return }
        busy = true
        defer { busy = false }
        error = nil
        do {
            try await session.withAuthRetry { [token, password] t in
                try await BskyAPI.deleteAccount(t, did: did, password: password, token: token)
            }
            await session.logout(did: did)
            session.forgetLogin(did: did)
            dismiss()
        } catch {
            self.error = friendlyError(error)
        }
    }
}
