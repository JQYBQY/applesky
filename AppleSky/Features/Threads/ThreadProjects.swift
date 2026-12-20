import SwiftUI

enum ThreadSource {
    static let resolver = XRPCTransport(service: URL(string: "https://slingshot.microcosm.blue")!)
    static let tangled = XRPCTransport(service: URL(string: "https://api.tangled.org")!)
    static let lichen = XRPCTransport(service: URL(string: "https://lichen.wiki")!)

    static func identifier(_ owner: String) async throws -> String {
        let info: JSONValue = try await resolver.get("blue.microcosm.identity.resolveMiniDoc", params: ["identifier": owner])
        guard let did = info.string("did"), did.hasPrefix("did:"),
              did == owner || info.string("handle")?.lowercased() == owner.lowercased() else {
            throw URLError(.cannotParseResponse)
        }
        return did
    }

    static func path(_ url: URL, hosts: [String]) -> [String]? {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(), hosts.contains(host),
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
            $0.allSatisfy { $0.isLetter || $0.isNumber || "_@.:-~+".contains($0) } }) else { return nil }
        return parts
    }
}

struct TangledProject: Hashable {
    let owner: String
    let name: String
    let source: URL
    var url: URL { URL(string: "https://tangled.org")!.appending(component: owner).appending(component: name) }

    init?(_ link: URL) {
        guard let path = ThreadSource.path(link, hosts: ["tangled.org", "tangled.sh"]), path.count >= 2,
              path[0].contains(".") || path[0].hasPrefix("did:") else { return nil }
        owner = path[0].trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        name = path[1].hasSuffix(".git") ? String(path[1].dropLast(4)) : path[1]
        guard !name.isEmpty else { return nil }
        source = link
    }

    struct Ticket: Identifiable {
        let title, state, number: String
        let id: URL
        let date: Date?
    }

    func tickets(_ did: String, pulls: Bool) async throws -> [Ticket] {
        let result: JSONValue = try await ThreadSource.tangled.get("org.tangled.repo." + (pulls ? "listPulls" : "listIssues"),
            params: ["subject": did, "limit": "10"])
        return result.array("items").compactMap { item in
            guard let uri = item.string("uri"), let at = ATUri(uri), at.did == did, Int(at.rkey) != nil,
                  let value = item["value"], let title = value["title"]?.string("text") ?? value.string("title") else { return nil }
            let link = url.appending(path: pulls ? "pulls" : "issues").appending(component: at.rkey)
            return Ticket(title: title, state: item.string("state") ?? "", number: at.rkey,
                          id: link, date: value.string("createdAt").flatMap(parseISODate))
        }
    }
}

struct TangledProjectView: View {
    let project: TangledProject
    let add: ((String) -> Void)?
    @State private var info: JSONValue?
    @State private var issues: [TangledProject.Ticket] = []
    @State private var pulls: [TangledProject.Ticket] = []
    @State private var loading = true
    @State private var failed = false

    var body: some View {
        List {
            Section {
                Label(project.owner + "/" + project.name, systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.headline)
                if let about = info?.string("description") { Text(verbatim: about) }
                if let policy = info?.string("contributionPolicy") { LabeledContent("Contributions", value: policy) }
                if project.source != project.url { Link("Open original link", destination: project.source) }
                Link("Contribute on Tangled", destination: project.url)
                if let add {
                    Button { add("[Project] " + project.url.absoluteString) } label: {
                        Label("Share project link", image: "SharePlane")
                    }
                }
            }
            if loading { ProgressView("Checking project activity") }
            if failed { Button("Couldn’t load all activity. Retry") { Task { await load() } } }
            activity("Issues", path: "issues", items: issues)
            activity("Pull requests", path: "pulls", items: pulls)
        }
        .navigationTitle("Tangled").navigationBarTitleDisplayMode(.inline)
        .task { await load() }.refreshable { await load() }
    }

    private func activity(_ title: String, path: String, items: [TangledProject.Ticket]) -> some View {
        Section(title) {
            ForEach(items) { ticket in
                VStack(alignment: .leading, spacing: 6) {
                    Link(ticket.title, destination: ticket.id)
                    HStack {
                        Text("#\(ticket.number) · \(ticket.state)")
                        if let date = ticket.date { Text(date, style: .date) }
                        Spacer()
                        if let add {
                            Button {
                                add("[Update] " + String(ticket.title.prefix(110)) + " " + ticket.id.absoluteString)
                            } label: {
                                Label("Share update", image: "SharePlane")
                            }.buttonStyle(.borderless).labelStyle(.iconOnly)
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }.buttonStyle(.borderless)
            }
            Link("View all on Tangled", destination: project.url.appending(path: path))
        }
    }

    private func load() async {
        loading = true
        failed = false
        defer { loading = false }
        do {
            let owner = try await ThreadSource.identifier(project.owner)
            let result: JSONValue = try await ThreadSource.tangled.get("org.tangled.repo.getRepoByName",
                params: ["owner": owner, "name": project.name])
            guard let uri = result.string("uri"), let repo = ATUri(uri),
                  result["value"]?["declaration"]?.string("owner") == owner else { throw URLError(.badServerResponse) }
            info = result["value"]
            async let recentIssues = project.tickets(repo.did, pulls: false)
            async let recentPulls = project.tickets(repo.did, pulls: true)
            issues = try await recentIssues
            pulls = try await recentPulls
        } catch { if !Task.isCancelled { failed = true } }
    }
}
