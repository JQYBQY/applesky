# AppleSky

A **native iOS** client for [Bluesky](https://bsky.app) (AT Protocol), focused on art — the native
counterpart to the [artsky](https://github.com/purpleskyart/artsky) PWA. Image/video-first **masonry
feed**, **artboards** (saved-post boards that sync with artsky), threads/comments, downvotes,
search, chat, and more.

Built with **SwiftUI** on **iOS 26+** using the system **Liquid Glass** design language (the same
componentry iOS 27 makes mandatory), tuned to use almost no local storage and to stay fast on older
devices — iPhone 12 with a degraded battery is the performance floor.

## Features

Full parity map with artsky: [docs/FEATURES.md](docs/FEATURES.md). Highlights:

- **Feed** — Following + custom feeds (For You / Popular With Friends / Art / your saved feeds),
  percentage **feed mixing**, 1–3 column masonry, card modes (Full / Art Only / Minimalist),
  media filters (All / Media / Video / Text), SFW / Blurred / NSFW modes, seen-post hiding,
  per-account repost hiding, guest mode with curated artists.
- **Artboards** — `app.purplesky.collection` records, byte-compatible with artsky: create, rename,
  public/private, quick-save (long-press bookmark), view anyone's public boards.
- **Posts** — threads and comments, likes, reposts, quote posts, **downvotes**
  (`app.purplesky.feed.downvote` + Constellation counts), ||spoiler|| text, sensitive-media labels,
  lightbox with save-to-Photos, HLS video (AVPlayer), share/report/mute/block/delete.
- **Composer** — 300-char ring, thread segments, up to 10 images (auto-chunked into a thread),
  alt text, mention typeahead, content warnings.
- **Profiles** — tabs (Posts / Media / Videos / Likes), follow lists, edit profile, suggested follows.
- **Search** — people typeahead, post grid, tag pages, suggested feeds.
- **Chat** — Bluesky DMs via the chat service proxy, message requests, mute/leave.
- **Notifications** — likes/reposts/follows/mentions/replies/quotes with subject previews.
- **Moderation & settings** — blocked/muted lists, synced muted words, storage usage + cache clearing.

## Tiny-storage / old-phone performance budget

Measured after browsing a full feed in the simulator: **~1.1 MB** total app data, of which
~0.9 MB is the image cache (lives in `Caches/`, purgeable by iOS, LRU-capped at 64 MB, clearable
in Settings). There is **no local database**; preferences + seen-post list are the only persisted
data, and sessions live in the Keychain.

Speed on old hardware comes from: ImageIO downsampled decodes (cells never decode full-size
bitmaps), an NSCache byte-cost memory cache, lazy masonry columns, one live video player at a time
(hardware HLS decode), zero third-party dependencies, and no disk I/O on the scroll path.

## Requirements

- Xcode 26+ (iOS 26 SDK), Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Getting started

```bash
xcodegen generate
open AppleSky.xcodeproj
```

The `.xcodeproj` is generated from `project.yml` and is not committed — run `xcodegen generate`
after cloning. Run the `AppleSky` scheme; tests (`⌘U`) include an XCUITest smoke suite that walks
every tab as a guest.

Sign in with **Bluesky OAuth** (opens the official login page in a secure browser sheet; DPoP-bound
tokens, PKCE, PAR — details in [docs/OAUTH.md](docs/OAUTH.md)). App passwords remain as an advanced
fallback for PDS hosts without OAuth.

## Architecture

- SwiftUI + Observation (`@Observable`); no third-party dependencies.
- Hand-rolled ~small XRPC layer (`Core/ATProto/`): transport, tolerant Codable models, typed
  endpoint wrappers, chat service proxy.
- Auth: AT Protocol OAuth (DPoP + PAR + PKCE, dependency-free — `Core/ATProto/OAuth.swift`,
  `DPoP.swift`); app-password fallback. Multi-account, tokens + DPoP keys in the Keychain,
  automatic refresh.
- Custom lexicons shared with artsky: `app.purplesky.collection` (artboards),
  `app.purplesky.feed.downvote` (+ counts from constellation.microcosm.blue).
- Push notifications need a backend (same as artsky) — design in [docs/PUSH.md](docs/PUSH.md).

## License

AGPL-3.0-or-later (matching artsky).
