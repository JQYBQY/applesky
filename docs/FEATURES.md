# AppleSky ↔ artsky feature parity

This document catalogs every user-facing feature of the [artsky](https://github.com/purpleskyart/artsky)
PWA and maps it to its AppleSky (native iOS) equivalent. artsky is a Bluesky / AT Protocol client
focused on art: a masonry media feed with artboards (saved-post collections), comments, chat, and
moderation tools.

Legend: ✅ implemented · 🚧 partial / planned · 📋 documented design, needs external service

## Accounts & auth

| artsky | Detail | AppleSky |
|---|---|---|
| Bluesky OAuth login | `@atproto/oauth-client-browser`, browser redirect flow | 🚧 App-password sign-in via `com.atproto.server.createSession` (Keychain-stored). AT Protocol OAuth for native apps needs hosted client metadata + DPoP; planned follow-up ([docs/OAUTH.md](OAUTH.md)) |
| Multi-account | Stored per-DID, account switcher in nav | ✅ Multi-account in Keychain, switcher in Profile tab |
| Session refresh / auto-recover | Token refresh, failure counters | ✅ `refreshSession` retry on `ExpiredToken` |
| Guest mode | Curated artist accounts feed + preview when logged out | ✅ Same curated handle list, via public AppView API |
| Logout | Per-account, revokes session | ✅ `deleteSession` + Keychain removal |

## Feed

| artsky | Detail | AppleSky |
|---|---|---|
| Following timeline | `getTimeline` | ✅ |
| Custom feeds | For You, Popular With Friends, Art + saved feeds from Bluesky preferences | ✅ Same built-in list + saved feeds (`getSavedFeedsFromPreferences`) |
| Add feed by URL/search | resolve `bsky.app` feed URLs, `putPreferences` | ✅ Add/remove saved feeds |
| Feed mixing | Blend N feeds by percentage with per-source cursors | ✅ `FeedMixer` port of `getMixedFeed` |
| Masonry grid | 1/2/3/all columns, aspect-ratio aware | ✅ Column-balanced masonry (`LazyVStack` columns, shortest-column placement). **Fixed at 2 columns** — the column picker was removed by request in 0.6.0 |
| Card view modes | Full cards / Art Only / Minimalist | ✅ Model keeps all three; the quick toggle switches **Full Cards ↔ Art Only** (Minimalist has no control since 0.6.0) |
| Media filter | All / Media / Video / Text posts | ✅ Model keeps all four; the quick toggle switches **All ↔ Media** only (Video/Text have no control since 0.6.0) |
| NSFW modes | SFW / Blurred (tap to reveal) / NSFW, label-based | ✅ Same label set (`porn`, `sexual`, `nudity`, `graphic-media`) |
| Seen posts | Track up to 2000 seen URIs; Home re-tap hides read; long-press restores | ✅ Tap Home tab again = hide read; restore in menu |
| Hide reposts per-account | Local DID list | ✅ |
| Repost visibility | Repost attribution chip | ✅ |
| Pull to refresh + infinite scroll | | ✅ `refreshable` + pagination |
| Video in feed | HLS via hls.js, visibility-based autoplay, mute | ✅ AVPlayer (native HLS), autoplay-on-visible, muted |
| Progressive images | thumb→full, load queue, aspect cache | ✅ Downsampled decode (ImageIO), memory+capped disk LRU cache |

## Posts & threads

| artsky | Detail | AppleSky |
|---|---|---|
| Post detail + thread | `getPostThread`, nested replies | ✅ |
| Comments / replies | Reply composer with reply refs | ✅ |
| Like / unlike | With optimistic overrides | ✅ |
| Repost / un-repost | | ✅ |
| Quote posts | Create quote, view quotes list (`getQuotes`) | ✅ |
| Downvotes | Custom lexicon `app.purplesky.feed.downvote`; counts via Constellation (microcosm.blue) | ✅ Same records + same count API |
| Rich text | Facets: mentions, links, hashtags | ✅ AttributedString from facets (UTF-8 byte offsets) |
| Spoiler text | `\|\|text\|\|` tap-to-reveal | ✅ Same syntax both render + compose |
| Image lightbox | Zoom, swipe between images, download | ✅ Native pinch-zoom pager, save to Photos |
| External link embeds / GIFs | Tenor GIFs play inline | ✅ |
| Share / copy link | bsky.app URLs | ✅ ShareLink with bsky.app URL |
| Opening links | Opens in a new browser tab | ✅ **In-app browser** (X-style): page fills the screen, the sharing post stays docked in a sheet below it — drag up for the full post + comments without losing the page, ✕ returns to the feed |
| Report post | Spam / Harassment / Misleading / Other | ✅ `createReport` same reason set |
| Mute thread | | ✅ |
| Delete own post | | ✅ |
| Show more/less like this | `sendInteractions` on feeds that accept it | ✅ |
| Translate / open in Bluesky | external links | ✅ Open in bsky.app |

## Artboards (collections)

| artsky | Detail | AppleSky |
|---|---|---|
| Record format | `app.purplesky.collection` (title, slug, private, items[≤2000], createdAt), rkey `base36-random` | ✅ Identical records — boards sync between artsky and AppleSky |
| Create / rename / delete board | `putRecord`/`deleteRecord`, slug minting (unique, ≤64 chars) | ✅ Same slug minting |
| Private boards | `private: true`, hidden from other viewers | ✅ |
| Save/remove post to board | Save menu with membership checkmarks, active board quick-save | ✅ Save sheet + long-press quick save to active board |
| Boards index | Grid with cover thumbnails | ✅ |
| View someone else's board | Resolve handle→DID→PDS (plc.directory), `listRecords` on their PDS | ✅ |
| Board post grid | Batched `getPosts` (25/req) | ✅ |

## Profiles

| artsky | Detail | AppleSky |
|---|---|---|
| Profile view | Banner, avatar, stats, bio with facets | ✅ |
| Profile tabs | Posts / Replies / Media / Videos / Likes | ✅ `getAuthorFeed` filters + `getActorLikes` (self) |
| Follow / unfollow | Optimistic | ✅ |
| Followers / following lists | Paginated | ✅ |
| Edit profile | Display name, bio, avatar, banner | ✅ `putRecord app.bsky.actor.profile` + blob upload |
| Block / unblock, mute / unmute | | ✅ |
| Suggested follows | `getSuggestedFollowsByActor` + suggestions | ✅ |
| Activity subscriptions | Notify on posts from account | ✅ `putActivitySubscription` |
| User's feeds | `getActorFeeds` | ✅ |

## Search & tags

| artsky | Detail | AppleSky |
|---|---|---|
| Typeahead actor search | `searchActorsTypeahead` | ✅ |
| Post search | `searchPosts` (query, phrase+tags) | ✅ |
| Tag pages | `searchPosts` tag filter, tap hashtags anywhere | ✅ |
| Trending/suggested feeds | `getSuggestedFeeds` | ✅ |

## Chat (DMs)

| artsky | Detail | AppleSky |
|---|---|---|
| Conversation list + unread badge | `chat.bsky.convo.*` via service proxy | ✅ Same XRPC proxy header (`atproto-proxy: did:web:api.bsky.chat#bsky_chat`) |
| Message view / send | Polling refresh | ✅ |
| Message requests | Accept / leave | ✅ |
| Mute / leave convo, report | | ✅ |
| Allow-incoming setting | all / following / none (declaration record) | ✅ |

## Notifications

| artsky | Detail | AppleSky |
|---|---|---|
| Notifications panel | like, repost, follow, mention, reply, quote; grouped display, unread count, mark seen | ✅ Notifications tab |
| Web push | Requires self-hosted backend (`PUSH_NOTIFICATIONS.md`) | 📋 Same: needs a backend + APNs; documented in [docs/PUSH.md](PUSH.md). In-app polling badge works out of the box |

## Composer

| artsky | Detail | AppleSky |
|---|---|---|
| New post, 300 chars | Character ring | ✅ |
| Images | Up to 10 (>4 auto-splits; artsky uses `embed.gallery` >4 — AppleSky splits into a thread instead), alt text per image | ✅ PhotosPicker, alt text editor |
| Thread segments | Multi-post thread composer | ✅ |
| Mention/tag autocomplete | Typeahead | ✅ |
| Content warnings | Media sensitive → self-label `graphic-media`; text spoiler → `\|\|…\|\|` | ✅ Identical |
| Facet detection | Links/mentions/tags on post | ✅ |

## Moderation & settings

| artsky | Detail | AppleSky |
|---|---|---|
| Blocked & muted lists | View + undo | ✅ |
| Muted words | Bluesky preferences, targets, expiry | ✅ |
| NSFW preference | Per-account | ✅ |
| Theme | Light / Dark / System | ✅ (system-integrated, Liquid Glass) |
| Storage usage + clear caches | Byte breakdown, clear image cache / all local data | ✅ Same: live byte count, clear buttons |
| Update check (PWA SW) | n/a on native | — App Store / TestFlight handles updates |
| Offline indicator | | ✅ Network-path monitor banner |

## artsky features intentionally different on iOS

- **PWA install / service worker** — native app, not applicable.
- **Keyboard grid navigation** (desktop) — replaced by native touch/VoiceOver support.
- **Scroll restoration / modal URL routes** — native `NavigationStack` state.
- **`app.artsky.collab.project` lexicon** — present in artsky's lexicon folder but has no UI in the
  PWA yet; tracked as future work for both.

## Performance & storage budget (why it stays fast on an iPhone 12)

- No local database; the only persisted app data is preferences + seen-post URIs (< 200 KB) and
  Keychain sessions.
- Image cache lives in `Caches/` (purgeable by iOS), LRU-capped at 64 MB, cleanable in Settings.
- Images are downsampled at decode time to the cell's pixel size (ImageIO thumbnailing — no
  full-size `UIImage` decodes for feed cells).
- Feed pages are plain value-type models; off-screen cells are recycled by `LazyVStack`.
- HLS video via AVPlayer (hardware decode), one active player at a time.
- No third-party dependencies; single small binary.
