# AppleSky

A **native iOS** client for [Bluesky](https://bsky.app) (AT Protocol), focused on art — the native
counterpart to the [artsky](https://github.com/purpleskyart/artsky) PWA. Image/video-first **masonry
feed**, **artboards** (saved-post boards that sync with artsky), threads/comments,
search, chat, and more.

Built with **SwiftUI** on **iOS 26+** using the system **Liquid Glass** design language (the same
componentry iOS 27 makes mandatory), tuned to use almost no local storage and to stay fast on older
devices — iPhone 12 with a degraded battery is the performance floor.

## Features

Full parity map with artsky: [docs/FEATURES.md](docs/FEATURES.md). Highlights:

- **Feed** — Following + custom feeds (For You / Popular With Friends / Art / your saved feeds)
  in one panel where **− / + set how much of each feed you get** (0 = off) and the blend happens
  live, masonry grid, card modes (Full / Art Only / Minimalist),
  media filters (All / Media / Video / Text), SFW / Blurred / NSFW modes, seen-post hiding,
  per-account repost hiding, guest mode with curated artists. Two columns on a phone in portrait,
  more as the screen gets wider (landscape, iPad).
- **Home is three panes you swipe between** (Instagram-style, with Apple's native paging: the panes follow your finger
  and settle on a pane when you let go, with no bounce at the ends, and the tab bar stays put). Swipe **left**
  for **Flow** — one post at a time, full screen, swipe down for the next, with its actions down the right-hand side like TikTok, swiping sideways through every image of a multi-image post, opening on whatever card you
  were looking at. Swipe **right** for **saved threads**:
  everything you've saved to a board as a forum, bumped to the top whenever someone replies, with
  a badge on threads that moved since you last looked. Every pane keeps its place when you swipe
  away and back.
- **Double tap to like** — on feed cards, on Flow pages, and on comments in a thread. The heart pops right where you tapped.
- **Video player** — scrub line, playback speed, mute, Picture in Picture and full screen, used in the
  post detail, Flow and the lightbox.
- **Multi-image posts** stack in the feed. In Forum, swipe through the photos horizontally.
- **Bottom bar** — Home, Search, New post, Messages and Profile. The Notifications bell is at
  the top right of Home. Messages and Notifications each show their own unread count.
  Tapping Home again scrolls to the top.
- **Profiles** keep Follow beside the menu for accounts you can follow. The eye button controls
  cards, post type and SFW / Blurred / NSFW (Text and Replies always show).
- **Swipe left on a post for its author** — on a post screen and in Flow. On a
  profile, sideways swipes move between its sections (right from the first goes back).
- **Artboards** — `app.purplesky.collection` records, byte-compatible with artsky: create, rename,
  public/private, quick-save (long-press bookmark), view anyone's public boards.
- **Posts** — **properly threaded comments** (nesting guides, collapse a subtree, reply straight to
  any comment, continue deep chains on their own screen), likes, reposts, quote posts, ||spoiler|| text, sensitive-media labels,
  lightbox with save-to-Photos, HLS video (AVPlayer), share/report/mute/block/delete.
- **Composer** — one composer for everything: new posts, **replies with images/video/alt text**,
  quotes, drafts and anything shared in from another app. 300-char ring, thread segments, up to 10
  **images in a single post** (`embed.gallery`), **video up to 300 MB**, **link cards**,
  alt text, mention typeahead, content warnings, **reply controls** (who can reply, quotes on/off),
  and a post language.
- **Profiles** — tabs (Posts / Media / Videos / Likes), follow lists, edit profile, suggested follows,
  **verification marks**, pronouns, **"followed by …"**, and **pinned posts**.
- **Search** — **trending topics**, people typeahead, post grid (Latest / Top), tag pages, suggested feeds.
- **Chat** — Bluesky DMs via the chat service proxy, **emoji reactions**, **replies**, quoted posts,
  message requests, mute/leave.
- **Notifications** — likes/reposts/follows/mentions/replies/quotes with subject previews,
  **server-side filter chips**, and **per-type preferences** synced to your account.
- **Lists & starter packs** — browse and create user lists, read a list as a feed, mute or block a
  moderation list, open a starter pack and follow everyone in it.
- **Moderation & settings** — subscribe to third-party **labellers** and set what each label does,
  blocked/muted lists, synced muted words, storage usage + cache clearing.
- **Share extension** — post a link, some text or up to four images from any app's share sheet.
- **Account** — change your handle or email, manage app passwords, export your repo, deactivate or delete.
- **Bookmarks** — Bluesky's private bookmarks, alongside (not instead of) artboards.
- **iPad** — a sidebar at regular width; the phone keeps its two glass circles.
- **Deep links** — every `bsky.app` link inside the app opens on the right native screen instead of
  bouncing to a browser; `applesky://open?uri=<at-uri>` opens any record from another app.

## Tiny-storage / old-phone performance budget

Measured after browsing a full feed in the simulator: **~1.1 MB** total app data, of which
~0.9 MB is the image cache (lives in `Caches/`, purgeable by iOS, LRU-capped at 64 MB, clearable
in Settings). There is **no local database**. Sessions use Keychain and a file-protected recovery copy.
See the [AT Protocol review and image sharing guide](docs/ATPROTO-REVIEW.md).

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

Sign up on bsky.social or another AT Protocol server. To sign in, enter your handle
for **Bluesky OAuth**, or enter your Bluesky-hosted email and password directly in AppleSky.
A dedicated [app password](https://bsky.app/settings/app-passwords) also works.
See [sign-in details](docs/OAUTH.md) for permissions and session storage.

On an Apple silicon Mac with Xcode 27.3, run `python3 -B scripts/test_catalyst.py`
to run the Swift unit tests without booting a simulator. The runner builds a temporary
Mac Catalyst library, isolates test files and Keychain service names, and runs tests
serially. Use an iOS simulator for the UI suite and for iOS-specific behavior.

## Architecture

- SwiftUI + Observation (`@Observable`); no third-party dependencies.
- Hand-rolled ~small XRPC layer (`Core/ATProto/`): transport, tolerant Codable models, typed
  endpoint wrappers, chat service proxy.
- Auth: AT Protocol OAuth (DPoP + PAR + PKCE, dependency-free — `Core/ATProto/OAuth.swift`,
  `DPoP.swift`). Multi-account, tokens + DPoP keys in the Keychain,
  automatic refresh.
- Custom lexicon shared with artsky: `app.purplesky.collection` (artboards).
- Push notifications need a backend (same as artsky) — design in [docs/PUSH.md](docs/PUSH.md).
- The share extension needs the Keychain Sharing entitlement, which free-account sideloads can't
  have — see [docs/SIDELOADING.md](docs/SIDELOADING.md).

## License

AGPL-3.0-or-later (matching artsky).
