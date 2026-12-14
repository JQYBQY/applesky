# AppleSky ↔ artsky feature parity

This document catalogs every user-facing feature of the [artsky](https://github.com/purpleskyart/artsky)
PWA and maps it to its AppleSky (native iOS) equivalent. artsky is a Bluesky / AT Protocol client
focused on art: a masonry media feed with artboards (saved-post collections), comments, chat, and
moderation tools.

Legend: ✅ implemented · 🚧 partial / planned · 📋 documented design, needs external service

## Accounts & auth

| artsky | Detail | AppleSky |
|---|---|---|
| Bluesky OAuth login | `@atproto/oauth-client-browser`, browser redirect flow | ✅ AT Protocol OAuth with DPoP + PAR + PKCE against hosted client metadata ([docs/OAUTH.md](OAUTH.md)) |
| Create an account | Handled by bsky.app | ✅ `describeServer` + `createAccount` on any PDS, with the server's available domains and invite-code requirement. bsky.social gates signup behind a captcha no native client can answer, so that one hands off to their web signup |
| Multi-account | Stored per-DID, account switcher in nav | ✅ Multi-account in Keychain, switcher in Profile tab |
| Account management | Handled by bsky.app | ✅ Settings → Account: change handle (`updateHandle`), change email (with the confirmation code the PDS mails), app passwords (list / create / revoke, including the DM-access flag), export your repo as a CAR file, deactivate, and delete |
| Session refresh / auto-recover | Token refresh, failure counters | ✅ `refreshSession` retry on `ExpiredToken` |
| Guest mode | Curated artist accounts feed + preview when logged out | ✅ Same curated handle list, via public AppView API |
| — *(AppleSky only, 0.7.0)* | Handle typeahead on the sign-in screen, with the button beside the field | ✅ `searchActorsTypeahead` covers the federated network whatever PDS an account is on; an exact handle also resolves directly (`resolveHandleAnywhere`: AppView, then the handle's own `/.well-known/atproto-did`) |
| Logout | Per-account, revokes session | ✅ `deleteSession` + Keychain removal |

## Feed

| artsky | Detail | AppleSky |
|---|---|---|
| Following timeline | `getTimeline` | ✅ |
| Custom feeds | For You, Popular With Friends, Art + saved feeds from Bluesky preferences | ✅ Same built-in list + saved feeds (`getSavedFeedsFromPreferences`), all listed in the feed panel: fixed-size rows, name centred, − / + either side. Tapping a name shows only that feed; the panel stays open and the button stays visible behind it |
| Add feed by URL/search | resolve `bsky.app` feed URLs, `putPreferences` | ✅ Add/remove saved feeds |
| Feed mixing | Blend N feeds by percentage with per-source cursors | ✅ Buffered per-source pagination with a smooth weighted round-robin, driven straight from the feed panel — switching a feed on gives it the same share as every other one on (two feeds are 50/50, four are 25% each), − / + move it off even, no separate "enable mix" step |
| Masonry grid | 1/2/3/all columns, aspect-ratio aware | ✅ Column-balanced masonry (`LazyVStack` columns, shortest-column placement). No column *control* — that was removed by request in 0.6.0 — but the count follows the width it's given: 2 on a portrait phone, 3–5 in landscape and on iPad |
| Card view modes | Full cards / Art Only / Minimalist | ✅ Model keeps all three; the quick toggle switches **Full Cards ↔ Art Only** (Minimalist has no control since 0.6.0) |
| Media filter | All / Media / Video / Text posts | ✅ Model keeps all four; the quick toggle switches **All ↔ Media** only (Video/Text have no control since 0.6.0) |
| NSFW modes | SFW / Blurred (tap to reveal) / NSFW, label-based | ✅ Same label set (`porn`, `sexual`, `nudity`, `graphic-media`) |
| Return to the app | Navigation after a restart | The active account resumes its tab, Home pane and up to 12 screens. Profile sections and notification filters follow their screen. Home and Flow can resume a card if it appears in the first loaded page. An external link returns to the source post. The protected cache excludes web addresses, post bodies and message text. |
| Seen posts | Track up to 2000 seen URIs; Home re-tap hides read; long-press restores | ✅ Hide/show read posts from the feed menu (the Home tab tap scrolls to the top instead) |
| Hide reposts per-account | Local DID list | ✅ |
| Repost visibility | Repost attribution chip | ✅ |
| Pull to refresh + infinite scroll | | ✅ `refreshable` + pagination |
| Video in feed | HLS via hls.js, visibility-based autoplay, mute | ✅ AVPlayer (native HLS), autoplay-on-visible, muted; revealing a blurred video starts it playing, and a blurred one never plays behind the cover |
| Progressive images | thumb→full, load queue, aspect cache | ✅ Downsampled decode (ImageIO), memory+capped disk LRU cache |
| — *(AppleSky only, 0.7.0)* | Home is three swipeable panes (`HomePager`), Instagram-style: one swipe moves one whole pane, tab bar stays | ✅ A horizontal `ScrollView` with Apple's native `.paging`: the panes follow your finger and settle on a pane when you let go. The rubber-band at the two ends is switched off on the backing `UIScrollView`, so a fast flick into a side pane lands without bouncing back. Past the one-post pane, `pagerSwipe` handles the one swipe the scroll view can't — left, to the post's author. Each pane owns its header, so the nav bar is hidden. Panes stay alive, so each keeps its scroll position |
| — *(AppleSky only, 0.7.0)* | Double tap to like — feed cards, one-post pages, thread comments | ✅ `doubleTapToLike`: adds a like (never removes one) and pops a heart; a single tap still opens the post |
| Multi-image posts | artsky shows the first image with a count badge | ✅ **Stacked**: every image in the post is shown on the card, no badge. Decodes both `app.bsky.embed.images` and the newer `app.bsky.embed.gallery` (posts using gallery showed no media at all before 0.7.0) |
| — *(AppleSky only, 0.7.0)* | Tapping the Home tab scrolls the feed to the top | ✅ Also leaves any pushed screen and returns to the feed pane. Hiding read posts is its own feed-menu item now |
| — *(AppleSky only, 0.7.0)* | **Right pane** (swipe left): **Flow** — one post at a time, full screen, swipe down for the next | ✅ `ImmersiveFeedPane` — shares the feed's store (same filters + pagination), opens on the topmost visible card, video only plays while the pane is active. Optional **Autoscroll** (from Post info): videos advance when they end, images/text after ~4s (pauses while comments are open, scrubbing, or holding 2×). Reply, repost, like, save and share run down the right-hand side, TikTok-style. The author sits above the post's text, and opening the comments shrinks the post into the top of the screen, whole and still playing, while a panel rises underneath with the replies, the reply field and a row of quick emoji at the very bottom; drag it down, tap the close button or tap the post to close. A post with several images pages through them natively, with an i/N counter; past the first image a right swipe still goes back to the feed, and past the last a left swipe opens the author |
| — *(AppleSky only, 0.7.0)* | **Left pane** (swipe right): saved posts as a forum, bumped by newest reply | ✅ `SavedThreadsScreen` — board items + `getPostThread` activity, new-reply badges, loads only once you swipe toward it |
| — *(AppleSky only)* | Instagram-style bottom bar: Home, Search, New post, Notifications, Profile | ✅ The system tab bar (Liquid Glass), so every screen — pushed ones too — insets its content above it. New post is a button in the bar, never a selected tab; guests get sign-in. Notifications carries the unread badge (moved off the account avatar). `tabBarMinimizeBehavior(.never)`, since a bar that shrinks on scroll swallows the first tap |

## Posts & threads

| artsky | Detail | AppleSky |
|---|---|---|
| Post detail + thread | `getPostThread`, nested replies | ✅ Fetched at **depth 40 / parentHeight 80** (the old defaults of 10/40 quietly truncated any real conversation; the lexicon allows 1000) |
| Threaded comments | Nested replies | ✅ Nesting with a hairline guide per level, indent stepping capped at 5 so deep replies don't end up 2pt wide, **collapse/expand** any subtree from a chevron, and **Continue this thread** past 12 levels or wherever the server stopped sending children |
| Comments / replies | Reply composer with reply refs | ✅ Every comment has Reply, Repost or Quote, View quotes, Like, Save to board and Share. The … menu and long press offer the same post actions. Replies target the selected comment and keep the original thread root. |
| Like / unlike | With optimistic overrides | ✅ |
| Repost / un-repost | | ✅ |
| Quote posts | Create quote, view quotes list (`getQuotes`) | ✅ A Quotes button with the count sits in every post's action row — under a post, and down the side of one-post mode; |
| Downvotes | Custom lexicon `app.purplesky.feed.downvote`; counts via Constellation (microcosm.blue) | — Removed from AppleSky |
| Rich text | Facets: mentions, links, hashtags | ✅ AttributedString from facets (UTF-8 byte offsets); a plain \"@name\" with no mention facet (bios, captions, unresolved mentions) opens that profile too, taking a bare name as name.bsky.social |
| Spoiler text | `\|\|text\|\|` tap-to-reveal | ✅ Same syntax both render + compose |
| Image lightbox | Zoom, swipe between images, download | ✅ A single photo follows a dismiss swipe in any direction as the backdrop fades in place. In albums, swipe sideways to change images or vertically to close. Drag to pan while zoomed. Full-screen presentation with the Save button in a bottom toolbar, within thumb reach; Native pinch-zoom pager, save to Photos — **video included**, exported out of the HLS stream to an MP4 first |
| Reply controls | Threadgate: who can reply; postgate: quotes on/off | ✅ Set in the composer before posting, and editable afterwards from the thread (`app.bsky.feed.threadgate` + `app.bsky.feed.postgate`) |
| Hide a reply | Threadgate `hiddenReplies` | ✅ Use … or long-press someone else’s reply in a thread you started. Hidden replies collapse behind a "Show N hidden replies" row for everyone |
| Detach a quote | Postgate `detachedEmbeddingUris` | ✅ Swipe a quote in the quotes list of your own post. Distinct from turning quotes off, which only stops new ones |
| Thread sorting | `threadViewPref` | ✅ Settings → Reply order offers Bluesky default, oldest, newest, most liked and random. Bluesky default keeps the order returned by the server. |
| Video player | hls.js with browser controls | ✅ **`MinimalVideoPlayer`** everywhere a video is the thing you came to watch (post detail, one-post mode, lightbox): drag-anywhere scrub line, play/pause, position/duration, playback speed (0.5–2×), mute, Picture in Picture, full screen. The masonry feed keeps silent autoplaying thumbnails |
| Fullscreen video gestures | — | Double-tap the left or right third to rewind or advance 10 seconds. Swipe left, right or down to exit fullscreen. The video follows the swipe while the background fades in place. In Flow, swiping left still opens the author. Swipe up to play the next eligible video in the current profile section, keep paging in Flow, or exit from a standalone post. |
| — *(AppleSky only, 0.7.0)* | Opening a post from the feed | — The card-to-post zoom is gone: posts push normally, so the stack's own back swipe can bring Home back in under your finger |
| — *(AppleSky only, 0.7.1)* | Closing a post: drag right anywhere to go back | ✅ The navigation stack's own back swipe, which on iOS 26 works from anywhere on the screen and slides Home back in under your finger as the post leaves. `swipeLeftAction` handles only the leftward swipe to the author |
| — *(AppleSky only)* | Swipe left on a post for its author | ✅ Drag left on a post or past the last image in Flow. The author and available posts follow the swipe. Release to open, or drag back to cancel. The profile reuses the two reads started during the gesture. |
| — *(AppleSky only)* | Swipe sideways on a profile to change section | ✅ `pagerSwipe` on the profile: one swipe, one section, easing onto the tab with no bounce; right from the first section goes back. The leading 24pt stays with the system's edge swipe |
| — *(AppleSky only)* | Hold a video's side for 2×, drag down to lock | ✅ A UIKit long press whose movement allowance ends when the hold lands — so a sideways swipe over a video stays a swipe, and a cancelled hold always drops the speed back (it used to stick at 2×) |
| External link embeds / GIFs | GIFs play inline | ✅ An external embed whose URL path ends in `.gif` renders inline as a GIF, whatever host it came from |
| Share / copy link | bsky.app URLs | ✅ ShareLink with bsky.app URL |
| — *(AppleSky only)* | Post info: same-link discussion + reverse image search | ✅ `Post info` from any post menu (and the one-post action rail) opens a bottom drawer. Link posts open a Reddit-style list (`searchPosts` `url=` filter) with expandable replies; media opens Google Lens / TinEye / Yandex in the in-app browser via the CDN URL. Flow autoscroll is toggled here |
| Opening links | Opens in a new browser tab | ✅ **In-app browser** keeps the link controls just above the sharing post. Scrolling leaves a full-width row for comments, repost, like, save and share. Tap the bubble or pull up for the thread without losing the page. Links in replies start with just the action row. The thread shows earlier posts on request. |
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
| Profile view | Banner, avatar, stats, bio with facets | ✅ Plus pronouns, website, the verification mark, and the **LIVE** badge when an account has set `app.bsky.actor.status` (expiry respected, so a stale status doesn't show forever). On your own profile: **Go live…** / **End live** / **Update live link** from the ⋯ menu — writes the singleton `app.bsky.actor.status` record (`rkey: self`) with a duration and a stream-link embed on Bluesky's allow-list (Twitch, YouTube, Streamplace, …), so bsky.app shows the badge too |
| Verification | Blue check / trusted verifier | ✅ `verificationState` decoded and drawn on profiles, feed cards, thread rows, search results and notifications. Only `valid` shows, so a revoked verification disappears |
| Known followers | "Followed by X, Y and 3 others" | ✅ `getKnownFollowers` under the bio |
| Pinned post | Pin one of your posts to your profile | ✅ Pin / unpin from a post's menu (a strongRef merged into your `app.bsky.actor.profile` record) |
| Profile tabs | Posts / Replies / Media / Videos / Likes | ✅ **Posts** (images, video and GIF posts that aren't replies), **Text** (their text-only posts), **Replies**, **Reposts**, and **Likes** on your own profile — no separate Media or Videos, since Posts is exactly that. A compact centred row of icons, with the current section's name wiping out of its icon on one line; the strip pins under the navigation bar on the page background. Each section keeps its own posts and the neighbours load in the background, so switching shows posts straight away instead of emptying the grid, and the page only jumps to the strip if the header had already scrolled away. The same eye button as Home: cards and SFW / Blurred / NSFW apply to every section, and the post-type choice narrows Posts, Reposts and Likes — never Text or Replies, which always show what they're named for. Swipe sideways to move between sections |
| Follow / unfollow | Optimistic | ✅ |
| Followers / following lists | Paginated | ✅ |
| Edit profile | Display name, bio, avatar, banner | ✅ `putRecord app.bsky.actor.profile` + blob upload, merged into the existing record. Also **pronouns** and **website**, the two fields the profile lexicon has since gained |
| Block / unblock, mute / unmute | | ✅ |
| Suggested follows | `getSuggestedFollowsByActor` + suggestions | ✅ |
| Activity subscriptions | Notify on posts from account | ✅ `putActivitySubscription` |
| User's feeds | `getActorFeeds` | ✅ |

## Search & tags

| artsky | Detail | AppleSky |
|---|---|---|
| Typeahead actor search | `searchActorsTypeahead` | ✅ |
| Post search | `searchPosts` (query, phrase+tags) | ✅ With a Latest / Top ranking toggle |
| Tag pages | `searchPosts` tag filter, tap hashtags anywhere | ✅ |
| Trending/suggested feeds | `getSuggestedFeeds` | ✅ |

## Chat (DMs)

| artsky | Detail | AppleSky |
|---|---|---|
| Conversation list + unread badge | `chat.bsky.convo.*` via service proxy | ✅ Same XRPC proxy header (`atproto-proxy: did:web:api.bsky.chat#bsky_chat`) |
| Message view / send | Polling refresh | ✅ |
| Reactions | Emoji on a message | ✅ `addReaction` / `removeReaction`, grouped with counts, long-press to react |
| Replies | `replyTo` on a message | ✅ Long-press → Reply; the quoted line shows above the composer and above the sent message |
| Quoted posts in DMs | `app.bsky.embed.record` | ✅ Rendered inline. Note there is **no image attachment in DMs** — the lexicon allows only a record embed or a join link, so no client can send one |
| Message requests | Accept / leave | ✅ |
| Mute / leave convo, report | | ✅ |
| Allow-incoming setting | all / following / none (declaration record) | ✅ |

## Notifications

| artsky | Detail | AppleSky |
|---|---|---|
| Notifications panel | like, repost, follow, mention, reply, quote; grouped display, unread count, mark seen | ✅ Notifications tab, with **filter chips** (All / Replies / Mentions & quotes / Likes / Reposts / Follows / Subscribed) that filter on the server. Only consecutive notifications from the same author with the same reason group together. Subscriptions, replies, mentions and quotes use full feed rows in Notifications. Reactions and the account panel keep compact previews. |
| Notification preferences | Per-type control | ✅ Expand a category to adjust the Bluesky list, alerts and audience. Changes sync to the account. |
| Background alerts | Web push | ✅ Optional [local alerts](PUSH.md) for new unread activity. iOS schedules the checks. Native remote push requires a different signing profile. |

## Discovery

| artsky | Detail | AppleSky |
|---|---|---|
| Trending topics | — | ✅ **AppleSky only**: `app.bsky.unspecced.getTrends` at the top of Search, with post counts and who's posting. Unspecced means Bluesky may change it, so an empty or failed response is treated as "no trends", never as an error |
| Bookmarks | — | ✅ **AppleSky only**: Bluesky's own private bookmarks (`app.bsky.bookmark.*`), so a post you bookmarked in the official app is here and vice versa. Deliberately separate from artboards — a board is a public, shared, curated `app.purplesky.collection` record; a bookmark is a private server-side note to yourself |
| Like a feed | Like a feed generator | ✅ From the feed's own header |

## Lists, starter packs & labellers

| artsky | Detail | AppleSky |
|---|---|---|
| User lists | `app.bsky.graph.list` | ✅ Feeds & mix and Lists are at the top of Settings when signed in. Browse anyone's lists, create curate or moderation lists, read a curate list as a feed (`getListFeed`), mute (`muteActorList`) or block (`app.bsky.graph.listblock`) a moderation list |
| Starter packs | `app.bsky.graph.starterpack` | ✅ Open a pack, see its people and feeds, follow everyone in one tap |
| Third-party labellers | Subscribe + per-label visibility | ✅ `app.bsky.labeler.getServices`, `labelersPref` + `contentLabelPref` in Bluesky preferences, and the `atproto-accept-labelers` header on every request (without it non-Bluesky labels never arrive) |

## Composer

| artsky | Detail | AppleSky |
|---|---|---|
| New post, 300 chars | Character ring | ✅ |
| Images | Up to 10 (artsky uses `embed.gallery` >4) | ✅ **10 images in one post**, same as artsky: `embed.images` for up to 4, `app.bsky.embed.gallery` beyond that (it holds 20; its own description tells authoring clients to stop at 10). No more splitting a 10-image post into a thread of three. Alt text per image, and each file is re-encoded until it genuinely fits the **2 MB** blob limit — the lexicon raised it from 1 MB |
| Video | — | ✅ **AppleSky only**: up to the lexicon's full **300 MB**, with a "loop silently like a GIF" toggle that sets `presentation: "gif"`. An MP4 that already qualifies (H.264/HEVC, under the cap) is uploaded **untouched** — re-encoding a file that's already fine is pure quality loss — and anything else is transcoded starting from the highest quality that fits. Uploaded through `app.bsky.video.uploadVideo` with a scoped service-auth token and job polling; `getUploadLimits` is checked first so a 200 MB transfer isn't wasted on a spent daily quota. Alt text and WebVTT caption tracks per language |
| Link cards | Unfurled preview | ✅ **AppleSky only**: Open Graph tags read from the page itself (no third-party unfurler unless the page refuses a plain fetch), thumbnail uploaded as a blob, dismissable |
| GIFs | GIF picker | — No in-app GIF search: every provider needs an API key, which an open-source app can't ship without it being scraped. Pasting a GIF link still posts it as the same external embed, and GIF posts from anyone render inline |
| Replies | Reply composer | ✅ The same composer as a new post — images, video, alt text, spoilers, content warnings. A quick text-only bar stays on the thread screen for one-liners |
| Drafts | — | ✅ **AppleSky only**: saved to Application Support (not `Caches/`, which iOS may purge), attachments kept as files beside a small JSON index |
| Post language | `langs` on the record | ✅ Device language by default, changeable in the composer. Previously omitted, which hid AppleSky posts from anyone filtering by language |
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
| Appearance | Theme and accent color | ✅ System, Light or Dark. Blue is the default accent. Teal, green, orange, pink, purple and indigo are available across accounts. |
| Moderation services | Labeller subscriptions | ✅ Settings → Moderation settings collects adult content, blocked and muted accounts, moderation services and muted words on one page. |
| Storage usage + clear caches | Byte breakdown, clear image cache / all local data | ✅ Same: live byte count, clear buttons |
| Update check (PWA SW) | n/a on native | — App Store / TestFlight handles updates |
| Offline indicator | | ✅ Network-path monitor banner |

## Native-only additions

| Feature | Detail |
|---|---|
| Share extension | Post a link, text or up to four images from any app's share sheet. Reads the account from a shared Keychain group — no shared container, no App Group. Free-account sideloads can't carry that entitlement and the extension says so rather than failing silently ([docs/SIDELOADING.md](SIDELOADING.md)) |
| Deep links | `applesky://open?uri=<at-uri>` opens any record AppleSky can show, for apps handing us one (a bare `at://` URL doesn't always survive being passed between apps — its authority holds colons). `bsky.app` links tapped anywhere in the app open the native screen — profiles, posts, feeds, lists, starter packs, hashtags — resolving handles to DIDs when needed. `applesky://` links open the app from outside. (`at://` cannot be registered as a scheme at all — iOS can't construct such a URL, because a DID's colons are illegal in a URL authority.) iOS only allows universal links for domains you own, so a `bsky.app` link tapped in Safari still can't be claimed |
| Translation | Automatic translation uses Apple on device by default. Settings → Translation links to [DeepL API Keys](https://app.deepl.com/your-account/keys) and lets you verify, replace or remove your key. With a key, DeepL receives the text to translate. Tap a translation to see the original. |
| Privacy manifest | `PrivacyInfo.xcprivacy` declaring no tracking, no collected data, and the required-reason APIs actually used |
| iPad & landscape | A sidebar replaces the two glass circles at regular width, with the phone layout untouched at compact. Masonry columns follow the width: 2 on a portrait phone, up to 5 on a 13-inch iPad |
| Accessibility | Each feed card is one VoiceOver stop reading author, verification, text, image alt text (and saying plainly when there *is* no alt text) and counts. Column balancing follows Dynamic Type so large text doesn't leave one column stranded |
| Captions | Video captions play through AVFoundation's own subtitle selection, preferring the reader's language, with a CC button in the player |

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
