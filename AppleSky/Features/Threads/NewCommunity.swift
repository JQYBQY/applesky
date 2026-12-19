import SwiftUI
import AuthenticationServices

struct NewCommunity: View {
    let watch: ForumWatch
    let perform: (CommunityAction) -> Void
    @Environment(\.webAuthenticationSession) private var browser
    @Environment(SessionStore.self) private var session
    @State private var selection = AtmosphereDirectory.hosts[0]
    @State private var custom = ""
    @State private var working = false
    @State private var created: ForumSpace?
    @State private var message: String?
    @State private var attempted = false

    private var host: URL? {
        AtmosphereDirectory.domain(selection.isEmpty ? custom.trimmingCharacters(in: .whitespacesAndNewlines) : selection)
    }

    var body: some View {
        Form {
            if let created {
                Section("Your community") {
                    NavigationLink {
                        ForumSpacePage(space: created, watch: watch, perform: perform)
                    } label: {
                        Label("Open @\(created.handle)", systemImage: "person.3.fill")
                    }
                    Text("Saved to your communities on this device. New groups can take time to appear in search.")
                }
            } else {
                Section {
                    Picker("Group host", selection: $selection) {
                        ForEach(AtmosphereDirectory.hosts, id: \.self) { Text($0).tag($0) }
                        Text("Another host").tag("")
                    }.pickerStyle(.inline)
                    if selection.isEmpty {
                        TextField("Host domain", text: $custom).keyboardType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                } header: { Text("Choose where your group lives") } footer: {
                    Text("Your host manages the group’s identity, roles and membership. Choose a host you trust. Some require an invitation.")
                }.disabled(working)
                Section {
                    Label("Sign in with your personal account", systemImage: "person.crop.circle")
                    Label("Choose the group’s name and handle", systemImage: "at")
                    Label("Set how people can join", systemImage: "person.badge.plus")
                } header: { Text("On the host’s approval screen") } footer: {
                    Text("The host controls available profile options. AppleSky keeps you signed in as yourself.")
                }
                Section {
                    Button { Task { await create() } } label: {
                        HStack {
                            Text(working ? "Waiting for approval…" : "Create community")
                            Spacer()
                            if working { ProgressView() }
                        }
                    }.disabled(host == nil || working || attempted)
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                    if let host { Link("Open host directly", destination: host) }
                }
            }
        }
        .navigationTitle("New community").navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(working)
    }

    private func create() async {
        guard let host, let did = session.activeDid, session.forum === watch, !working else { return }
        working = true
        message = nil
        defer { working = false }
        do {
            let pending = try await ATOAuth.createGroup(at: host)
            try Task.checkCancellation()
            let callback = try await browser.authenticate(using: pending.authorizeURL,
                callbackURLScheme: ATOAuth.Config.production.callbackScheme)
            attempted = true
            var config = ATOAuth.Config.production
            config.scope = "atproto"
            // Never add this session to the personal account list or replace its tokens.
            let account = try await ATOAuth.complete(config: config, pending: pending, callback: callback)
            guard HTTPOrigin(account.pds) == HTTPOrigin(host), let domain = host.host,
                  account.did != did else { throw ATOAuth.OAuthError.identityMismatch }
            let space = try AtmosphereDirectory.group(did: account.did, handle: account.handle, host: domain)
            _ = try await space.verifiedHost()
            guard session.forum === watch, session.activeDid == did else { return }
            if !ForumSpaceBookmarks.list(did).contains(where: { $0.id == space.id }) {
                ForumSpaceBookmarks.toggle(space, did: did)
            }
            created = space
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            message = nil
        } catch {
            message = attempted ? "Approval returned, but the group couldn’t be verified. Check the host or search for its handle before creating another." :
                "Couldn’t start group creation. Check the host’s signup options or try another host."
        }
    }
}
