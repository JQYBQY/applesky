import SwiftUI
import UniformTypeIdentifiers

/// LiveContainer's guest folder is the launch target. Standalone installs
/// can use Apple's registered custom scheme directly.
struct BlueskyLinkSettings: View {
    @State private var exporting = false
    @State private var script: SafariScript?
    @State private var problem: String?

    private var guest: String {
        let bundle = Bundle.main
        let folder = bundle.bundleURL.lastPathComponent
        return folder == (bundle.bundleIdentifier ?? "") + ".app" ? folder : ""
    }

    var body: some View {
        List {
            Section {
                Link("1. Get Userscripts", destination: URL(string: "https://apps.apple.com/app/id1463298887")!)
                Text("2. Open Userscripts and check which folder it uses. Enable its Safari extension and allow it on bsky.app.")
                Text("3. Save the script below in that folder, then open a Bluesky post in Safari.")
                Button("Save Safari script", systemImage: "square.and.arrow.down") {
                    do {
                        script = try SafariScript(guest: guest)
                        exporting = true
                    } catch {
                        problem = error.localizedDescription
                    }
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            } header: {
                Text("Open links from Safari")
            } footer: {
                Text("When Safari loads a Bluesky post, profile, feed, list, starter pack or hashtag, the script asks to open AppleSky. If Safari requires a tap, choose Open in AppleSky. Disable the script in Userscripts to turn this off.")
            }

            Section {
                if !guest.isEmpty {
                    Text("You can also share a Bluesky link to LiveContainer and choose AppleSky if the LiveContainer share extension is available.")
                }
                Text("If a link opens in the official Bluesky app or another app’s browser, copy the link and paste it into AppleSky Search.")
            } header: {
                Text("Other apps")
            } footer: {
                Text("iOS lets Bluesky choose which app opens bsky.app links directly. Safari extensions only run on pages that reach Safari.")
            }
        }
        .navigationTitle("Open Bluesky links")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $exporting, document: script, contentType: .javaScript,
                      defaultFilename: "AppleSky.user.js") { result in
            if case .failure(let error) = result { problem = error.localizedDescription }
            else { problem = nil }
        }
    }
}

private struct SafariScript: FileDocument {
    static var readableContentTypes: [UTType] { [.javaScript] }
    let contents: Data

    init(guest: String) throws {
        guard let url = Bundle.main.url(forResource: "BlueskyLinks", withExtension: "txt") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let source = try String(contentsOf: url, encoding: .utf8)
        let literal = String(decoding: try JSONEncoder().encode(guest), as: UTF8.self)
        contents = Data(source.replacingOccurrences(of: "'__APPLE_SKY_GUEST__'", with: literal).utf8)
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        contents = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: contents)
    }
}
