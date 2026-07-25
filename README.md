# AppleSky

A **native iOS** client for [Bluesky](https://bsky.app) (AT Protocol), focused on art — the native
counterpart to the [artsky](https://github.com/purpleskyart/artsky) PWA. Image/video-first **masonry
feed**, **artboards** (saved-post boards), threads/comments, profiles, and more.

Built with **SwiftUI** targeting **iOS 26+** (Liquid Glass design language), tuned to use very little
local storage and to stay fast on older devices (iPhone 12 with a degraded battery is the performance floor).

## Status

Early development, built in milestones:

- **M1 — Core viewing loop** (in progress): sign in, mixed masonry feed, post/thread view, profiles, artboards, lightbox.
- **M2 — Posting & interaction**: composer, likes/reposts/downvotes, search, notifications.
- **M3 — Full parity**: moderation, DMs/chat, edit profile, push notifications.

## Requirements

- Xcode 26+ (iOS 26 SDK), Swift 6
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Getting started

```bash
xcodegen generate
open AppleSky.xcodeproj
```

The `.xcodeproj` is generated from `project.yml` and is not committed — run `xcodegen generate` after cloning.

## Architecture

- SwiftUI + Observation (`@Observable`), no heavyweight framework.
- [ATProtoKit](https://github.com/MasterJ93/ATProtoKit) for AT Protocol / Bluesky APIs.
- Auth: app-password sign-in stored in the Keychain (isolated behind a protocol so OAuth can be added later).
- Custom lexicons reused from artsky: `app.purplesky.collection` (artboards), `app.purplesky.feed.downvote`.
- Storage kept tiny: no local database; feed data is ephemeral; images use a capped, LRU on-disk cache.

## License

AGPL-3.0-or-later (matching artsky).
