import UIKit
import SwiftUI
import UniformTypeIdentifiers

/// Share-sheet entry point: pulls text, links and images out of whatever was shared and
/// hands them to a compact composer.
///
/// The extension posts through the same `SessionStore` the app uses, reading the account
/// from the shared Keychain group. Builds signed without the Keychain Sharing entitlement
/// (a free-account sideload can't have it) find no account and say so plainly.
final class ShareViewController: UIViewController {
    private var payload = SharePayload()

    override func viewDidLoad() {
        super.viewDidLoad()
        KeychainStore.readFromSharedGroup = true
        Task { await loadAttachments() }
    }

    private func loadAttachments() async {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let data = await provider.loadImageData() { payload.images.append(data) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    if let url = await provider.loadText(UTType.url.identifier) { payload.appendText(url) }
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    if let text = await provider.loadText(UTType.plainText.identifier) { payload.appendText(text) }
                }
            }
        }
        present()
    }

    private func present() {
        let root = ShareComposeView(payload: payload) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        } onCancel: { [weak self] in
            self?.extensionContext?.cancelRequest(withError: NSError(domain: "AppleSky", code: 0))
        }
        let host = UIHostingController(rootView: root)
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

/// What the share sheet handed over.
struct SharePayload {
    var text = ""
    var images: [Data] = []

    mutating func appendText(_ addition: String) {
        let trimmed = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.contains(trimmed) else { return }
        text = text.isEmpty ? trimmed : text + "\n" + trimmed
    }
}

/// `loadItem` predates async/await and hands back whichever representation the source app
/// felt like providing. Both helpers stay on the main actor — the provider itself isn't
/// Sendable, so nothing about it may cross an isolation boundary — and resume with plain
/// value types.
@MainActor
private extension NSItemProvider {
    func loadText(_ identifier: String) async -> String? {
        await withCheckedContinuation { continuation in
            loadItem(forTypeIdentifier: identifier) { value, _ in
                switch value {
                case let url as URL: continuation.resume(returning: url.absoluteString)
                case let text as String: continuation.resume(returning: text)
                case let data as Data: continuation.resume(returning: String(data: data, encoding: .utf8))
                default: continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Images arrive as raw data, a URL on disk, or a UIImage depending on the source app.
    func loadImageData() async -> Data? {
        await withCheckedContinuation { continuation in
            loadItem(forTypeIdentifier: UTType.image.identifier) { value, _ in
                switch value {
                case let data as Data: continuation.resume(returning: data)
                case let url as URL: continuation.resume(returning: try? Data(contentsOf: url))
                case let image as UIImage: continuation.resume(returning: image.jpegData(compressionQuality: 0.9))
                default: continuation.resume(returning: nil)
                }
            }
        }
    }
}
