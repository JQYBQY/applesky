import SwiftUI

extension ProfileLink {
    private static let providers = [
        "backerkit.com":"BackerKit", "bigcartel.com":"Big Cartel", "boosty.to":"Boosty", "booth.pm":"BOOTH",
        "buymeacoffee.com":"Buy Me a Coffee", "cash.app":"Cash App", "crowdfundr.com":"Crowdfundr",
        "donorbox.org":"Donorbox", "etsy.com":"Etsy", "fourthwall.com":"Fourthwall", "givebutter.com":"Givebutter",
        "givesendgo.com":"GiveSendGo", "gofundme.com":"GoFundMe", "gumroad.com":"Gumroad", "indiegogo.com":"Indiegogo",
        "itch.io":"itch.io", "justgiving.com":"JustGiving", "kickstarter.com":"Kickstarter", "ko-fi.com":"Ko-fi",
        "liberapay.com":"Liberapay", "opencollective.com":"Open Collective", "patreon.com":"Patreon",
        "paypal.me":"PayPal", "fanbox.cc":"pixivFANBOX", "redbubble.com":"Redbubble", "skeb.jp":"Skeb",
        "buy.stripe.com":"Stripe", "donate.stripe.com":"Stripe", "substack.com":"Substack", "throne.com":"Throne",
        "venmo.com":"Venmo", "vgen.co":"VGen", "zeffy.com":"Zeffy"
    ]

    static func support(_ url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        func matches(_ name: String) -> Bool { host == name || host.hasSuffix("." + name) }
        let path = url.path.lowercased()
        if matches("github.com"), path.hasPrefix("/sponsors/") { return "GitHub Sponsors" }
        if matches("paypal.com"), path.hasPrefix("/paypalme/") { return "PayPal" }
        if matches("chuffed.org"), path.hasPrefix("/campaign/") || path.hasPrefix("/project/") { return "Chuffed" }
        if matches("inprnt.com"), path.hasPrefix("/gallery/") { return "INPRNT" }
        return providers.first { matches($0.key) }?.value
    }
}

struct ProfileLinkRow: View {
    let profile: ProfileViewDetailed
    @Environment(Router.self) private var router

    var body: some View {
        let links = profile.links?.isEmpty == false ? (profile.links ?? []) : [ProfileLink(url: profile.website)]
        if links.contains(where: { $0.destination != nil }) {
            ProfileLinkLayout {
                ForEach(links.indices, id: \.self) { i in
                    if let url = links[i].destination { pill(links[i], url: url) }
                }
            }
        }
    }

    private func pill(_ link: ProfileLink, url: URL) -> some View {
        let provider = ProfileLink.support(url)
        let custom = link.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = custom.isEmpty ? (provider.map { "Support on " + $0 } ?? url.host ?? url.absoluteString) : custom
        return Button {
            if BskyLink.handles(url) { router.open(url: url) }
            else { router.openBrowser(url: url, post: nil) }
        } label: {
            HStack(spacing: 6) {
                if let raw = link.icon, let icon = URL(string: raw), icon.scheme == "https", icon.host == "cdn.bsky.app" {
                    CachedImage(url: icon, targetWidth: 20, contentMode: .fit)
                        .frame(width: 17, height: 17).clipShape(.rect(cornerRadius: 4))
                } else { Image(systemName: provider == nil ? "globe" : "heart.fill") }
                Text(verbatim: title).lineLimit(1)
                Image(systemName: "arrow.up.right").font(.caption2.bold())
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(provider == nil ? Color.primary : .white)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(provider == nil ? Color(uiColor: .secondarySystemFill) : Color(red: 0.025, green: 0.49, blue: 0.28), in: Capsule())
        }.buttonStyle(.plain)
        .accessibilityHint(url.absoluteString)
        .contextMenu {
            Text(verbatim: url.absoluteString)
            Button("Copy link", systemImage: "link") { UIPasteboard.general.url = url }
            ShareLink(item: url) { Label("Share", image: "SharePlane") }
        }
    }
}

private struct ProfileLinkLayout: Layout {
    private func layout(_ views: Subviews, width: CGFloat, origin: CGPoint, place: Bool) -> CGSize {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, used: CGFloat = 0
        for v in views {
            let size = v.sizeThatFits(.init(width: width, height: nil))
            if x > 0, x + size.width > width { x = 0; y += line + 8; line = 0 }
            if place { v.place(at: CGPoint(x: origin.x + x, y: origin.y + y), anchor: .topLeading, proposal: .init(size)) }
            line = max(line, size.height)
            used = max(used, x + size.width)
            x += size.width + 8
        }
        return .init(width: used, height: y + line)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        layout(subviews, width: proposal.width ?? 500, origin: .zero, place: false)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = layout(subviews, width: bounds.width, origin: bounds.origin, place: true)
    }
}
