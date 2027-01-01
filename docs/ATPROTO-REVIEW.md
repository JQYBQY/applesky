# AppleSky protocol review

Reviewed December 13, 2026. This review covers the iOS app and its share extension. The checks below include public metadata reads and offline Swift assertions. They do not measure production traffic, certify every third-party PDS or exercise a real user’s credentials.

## Sharing a post as an image

Choose **Share → Share as image** on an eligible post, then Card or Story and Day or Night. Save requests add-only Photos access. Share image hands a PNG to the system share sheet. Story produces a 1080 × 1920 canvas. The [Bluesky announcement](https://bsky.app/profile/bsky.app/post/3n4dlnvtgi22g) also describes Instagram Stories. Upstream offers direct Instagram handoff. AppleSky uses the system sheet for both formats.

Bluesky's [image screen](https://github.com/bluesky-social/social-app/blob/main/src/features/postImage/PostImageScreen.tsx) uses its post query and captures a view locally. AppleSky passes the loaded AppView post straight into [PostImageSheet](../AppleSky/UI/PostImageSheet.swift). Rendering, saving and changing styles make zero XRPC calls, create no records and upload no blobs. On a cold cache, the sheet may load an avatar and up to four thumbnails or image URLs through ImageLoader. Video uses its poster. A direct quote includes author and text with an attachment indicator. Deeper quotes and external card previews are omitted.

[Bluesky's eligibility check](https://github.com/bluesky-social/social-app/blob/main/src/features/postImage/useCanSharePostImage.ts) considers logged-out visibility, moderation decisions, quotes and labeled link cards. AppleSky lacks the full moderation engine. It conservatively declines any author, post, self or external label, including on direct quotes, plus blocked or muted authors and unavailable quotes. This can exclude innocuous labels. Spoiler text is masked. A previously loaded snapshot cannot reflect later deletion or moderation changes. Sharing a link remains available.

## Protocol and service routing

| Area | Observed behavior and impact |
| --- | --- |
| Public reads | [SessionStore](../AppleSky/Core/ATProto/SessionStore.swift) routes guest reads to public.api.bsky.app. Signed-in requests go to the active account's PDS with its credentials. Chat uses the PDS proxy for did:web:api.bsky.chat#bsky_chat. These are Bluesky application services, with availability dependent on the provider. |
| Identity | [BskyAPI](../AppleSky/Core/ATProto/BskyAPI.swift) resolves PLC documents through plc.directory and reads the web DID document at /.well-known/did.json. It checks the document ID, service ID and type, and HTTPS origin. Web identities can use a different PDS host. Relative and DID-qualified service IDs work. |
| Login | [OAuth](../AppleSky/Core/ATProto/OAuth.swift) uses PAR, PKCE, state, DPoP and a subject-to-issuer check. An empty identifier starts at the hosted authorization server. An entered identity goes through the PDS first. Metadata uses the new GitHub Pages domain. Existing grants under the old client ID may require sign-in again. |
| Refresh | SessionStore coalesces refresh by account within each process. App and chat retries check that the original DID is still active before and after refresh. The extension has a separate process and can rotate its shared copy independently. |
| Reads and media | BskyAPI paginates feeds and batches getPosts in groups of 25. PostSeed retains up to 40 opened posts. ImageLoader downsamples, coalesces loads by URL and width bucket, and caches by URL on disk. Different width requests can still overlap on a cold cache. |
| Writes | BskyAPI uses repository procedures, including createRecord, putRecord and deleteRecord. [XRPCClient](../AppleSky/Core/ATProto/XRPCClient.swift) limits ordinary transient retries to GETs. Auth challenges have separate recovery paths. Artboards use the custom app.purplesky.collection lexicon. Treat repository records as public, including when a client hides them in its UI. |
| Video and chat | [VideoUpload](../AppleSky/Core/ATProto/VideoUpload.swift) requests scoped service authorization for video.bsky.app and polls the job at two-second intervals for at most 90 iterations. Open chat polls at six seconds, then twelve when quiet, skipping background reads. Both loops stop on a surfaced 429 or 503. |
| Moderation | The main transport requests the Bluesky labeler with redaction plus subscribed labelers. Export checks the available labels again. AppleSky's content filters are a subset of Bluesky's moderation behavior. |

## Changes and verification

On XOX, XcodeGen regenerated the project without tracked plist changes. A fresh unsigned Xcode 27.2 build-for-testing succeeded for the generic iOS Simulator destination, including the extension and both test targets. The targeted hold-and-slide run stopped at destination selection. There was no installed simulator runtime. No iPhone tests ran.

A temporary macOS Swift package ran **42 Swift Testing tests in 11 suites**. It used selected project tests and two additional fixture tests, with injected network responses, isolated preferences, in-memory session storage and an AppKit adaptation of the image renderer. It did not exercise UIKit, real Keychain access or Photos. No live account writes, blob uploads or user credentials were used.

| Area | Verified or fixed | Still open |
| --- | --- | --- |
| Layout and scrolling | [Quick settings](../AppleSky/Features/Feed/QuickSettingsPanel.swift) uses the measured menu bounds. A sideways release cancels and returning to the eye after moving no longer counts as stationary. Offline checks covered row selection in both directions, cancellation and per-account layout restoration. Added VoiceOver layout actions and corrected the pager test's assumption about the eye's position. Empty link discussions scroll and Flow's empty overlay passes touches to its pager. | Run [the UI tests](../AppleSkyUITests/SmokeTests.swift), including hold-and-slide, stationary hold, tap and relaunch. Check VoiceOver and both vertical edges on Home, profiles, detail, search, notifications, boards, quotes, browser and empty pages. Confirm horizontal paging and back swipes on iOS. |
| Post images | The test rendered long multilingual text, four images and a quote for both formats and both appearances. PNG signatures and decoded width passed, Story was 1080 × 1920, and Day and Night differed. The isolated renderer issued no fixture requests. Tests also checked poster selection, spoilers, labels, and unavailable quotes. | Inspect legibility and the received PNG from an iOS share target. Try cancellation, denied Photos access, cold caches and live network instrumentation. The renderer test cannot verify the receiving app or permission UI. |
| Discovery and login | Public reads verified the hosted issuer directly and via the bsky.app PLC account. The [live client document](https://jqybqy.github.io/applesky/client-metadata.json) matched the repository byte for byte. The callback scheme, redirect URI and scope matched the app. Corrected the obsolete scheme assertion. Offline flows completed blank and entered-handle login through a synthetic callback with the web DID and PDS on separate hosts. | Exercise the actual browser callback, live refresh, a real independent web DID, PDS migration and partial grants. Review broad transition scopes before narrowing permissions. Optional DeepL translation sends text outside the AT network. |
| Refresh | Two simultaneous callers shared one refresh. Synthetic account switches prevented app and chat retries under another DID. A matching newer extension rotation was adopted. Mismatched keys and accounts were rejected. | Separate processes can still race before either publishes new tokens. A simulated shared copy does not verify signed entitlements, actual Keychain access or simultaneous refresh in the app and extension. |

### OAuth and session recovery

Login checks the entered handle against the first valid handle in the DID document. Protected-resource metadata must point back to the PDS and advertise one authorization server. Discovery, PAR and token requests decline redirects. Callbacks require the registered redirect, state and issuer and reject duplicate security parameters. Token checks cover DPoP, the atproto scope and expected subject. DPoP nonces are isolated by origin including port. Late refresh and recovery results check the original refresh token before changing a session.

**Session recovery.** SessionBackup mirrors tokens, the DPoP key and remembered identities into session-vault.json to survive a change of signing team. From 0.8.18, AppleSky ignores any legacy app-password field when reading a remembered login and omits it on subsequent saves. Older copies can still contain that field until rewritten. It is a separate JSON copy outside Keychain. The app requests atomic writes, file protection until first unlock and exclusion from backups. A backup exclusion failure is silently ignored. Signing out can leave a remembered login until it is explicitly forgotten.

Before migrating, verify the effective signed access groups on both targets. The entitlements include AppIdentifierPrefix while the explicit shared-group query uses a bare suffix. Check private and shared copies on a disposable test installation, including a re-signed upgrade. Coordinate refresh across processes and re-read the latest rotation under that coordination before spending a token. Plan a versioned Keychain-first migration with read-back verification, rollback and explicit opt-in for any separately encrypted recovery copy. Test locked-device startup, failed writes, logout, forgetting credentials and re-signing before retiring any fallback. No migration or cleanup ran during this review.

### Request budgets

[XRPCBackoff](../AppleSky/Core/ATProto/XRPCClient.swift) shares 429 and 503 cooldowns across transports in one process by scheme, host and port. New requests fail locally during the pause, including uploads and downloads. A later short delay cannot shorten a longer one. This conservative choice can pause another account or proxy on the same PDS. It does not cancel in-flight work or coordinate separate processes, OAuth form requests or image downloads.

GETs allow two additional transient attempts. Numeric and HTTP-date Retry-After delays over ten seconds suppress automatic retries while preserving the service deadline. Unusable hints suppress automatic retries. Missing or unusable hints give other callers a brief pause of one second for 429 and half a second for 503. A 429 without a hint returns immediately. Auth recovery no longer treats a server failure carrying an expired-token code as permission to replay a write.

[Offline transport fixtures](../AppleSkyTests/TransportTests.swift) sent one request for each throttled origin and blocked all eight concurrent follow-ups per origin. A short 429 delay allowed a single successful GET retry. A POST receiving 500 was sent once. The checks covered deadline extension, expiry, clock skew and port isolation. They do not establish exactly-once delivery after an ambiguous write or measure production volume. Defer aggregate counts and stress testing across real screens, chat and video. Keep identifiers, tokens and content out of diagnostics.

## References

The review follows the [AT Protocol DID specification](https://atproto.com/specs/did), [OAuth specification](https://atproto.com/specs/oauth), [Bluesky API hosts](https://github.com/bluesky-social/bsky-docs/blob/main/docs/advanced-guides/api-directory.mdx) and [service rate limits](https://github.com/bluesky-social/bsky-docs/blob/main/docs/advanced-guides/rate-limits.md). Limits vary by provider. Batched record writes still count toward individual operation budgets.

## Media credits (0.8.42)

AppleSky looks for earlier public uploads without needing a server of its own or a populated browsing history. To try it with a cold cache, open **Post info → Try matching posts from ESA**. Only the two later posts are supplied. AppleSky must discover the earlier photo through the shared article URL and the earlier video through the account mention and caption. The optional live check in [MediaOriginTests](../AppleSkyTests/MediaOriginTests.swift) exercises these lookups when APPLESKY_LIVE_ORIGINS=1.

**From** links to an explicitly referenced earlier post with identical media. **Earlier upload** means the same file was indexed earlier under another account. Each opens that post. Neither establishes who made the work. **Similar image** and **Similar video preview** are visual clues from on-device comparison. A similar video poster does not establish that the clips match.

Cards wait for a short pause before looking up references or making one public search. Open posts and active Reels can check more clues and compare up to eight previews. Queries to api.bsky.app can include a published URL, account, hashtag, or words from captions and alt text. Candidate posts are fetched again with the current viewer’s moderation context. AppleSky never sends image data or visual fingerprints for this lookup. **Settings → Show media credits** disables automatic attribution and clears saved results.

The lookup caches successful record IDs by account, post version and gallery position for up to one day. It checks file IDs again before showing a disk result. In-memory results expire after three minutes. The app does not query a full reverse index of every AT Protocol blob. Unlinked, captionless, edited, or unindexed uploads can be missed. The local index remains available for matching text, draft discussions and private camera-roll searches.

## Earlier posts and visual inspiration (0.8.17, historical)

AppleSky compares the author's [blob references](https://atproto.com/guides/images-and-video) across accounts. An identical raw CID indicates the same uploaded bytes. The image and video keys are distinct. Quotes, previews and native reposts do not supply independent uploads. The text check requires 32 letters outside links, handles and hashtags, then compares the entire text after collapsing whitespace. The app orders matches by AppView indexing time. It can miss re-encoded, cropped, rewritten, unavailable and older unobserved posts. It cannot establish authorship, permission or the first publication on the internet.

The local index holds up to 500 eligible posts in memory and resets on account change. It checks the available moderation snapshot and excludes hidden posts and authors blocked or muted in this session. A stale snapshot can miss later changes. Attribution describes direct references such as a mention or link to the earlier post. A missing reference does not rule out credit in an image, on a website or elsewhere.

Feed badges require no extra network request. Opening **Find similar images** or **Find similar videos** compares the selected image or the video poster with up to 24 other previews, returning up to ten nearest results. This uses Apple Vision on device and the image cache. Cold caches can require HTTPS reads. A small pool can trigger a single author feed read. Submitting a query requests up to 50 Bluesky search results, subject to service availability and authentication. The query is editable. This feature uploads no image, feature print or video. The separate external web search options still send a URL to the chosen provider.

**Post info → Try matching posts from ESA** reads four public posts in one getPosts request. The [ESA Earth image](https://bsky.app/profile/esaearth.esa.int/post/3mzxtpumsnk2e) shares a blob with [ESA's earlier image](https://bsky.app/profile/esa.int/post/3mzxtp77hyc2g). The [ESA video](https://bsky.app/profile/esa.int/post/3mwqpuuiqsk2c) mentions [ESA Science](https://bsky.app/profile/science.esa.int/post/3mwprkl6hwc2x) and shares its video blob. These examples illustrate reuse by related accounts. The app retrieves the current posts and skips unavailable pairs.

On XOX, 51 tests passed in a temporary macOS Swift package using the earlier portable fixtures, seven [match tests](../AppleSkyTests/PostMatchTests.swift) and two additional tests against downloaded public responses and previews. Both exact pairs and attribution states matched. Vision ranked the corresponding preview first for both the image and video poster against an unrelated alternative. This small check does not measure broader style relevance. The generic unsigned iOS build-for-testing passed with SDK stat caching disabled. The Profile hold UI regression test compiled only. No simulator runtime was installed and no reset-based UI tests ran on a personal phone.

## Sign-in, refresh and post previews (0.8.18)

- OAuth handles both new and remembered sign-ins. Removed manual and automatic app-password sign-in. Existing sessions retain their refresh paths. The live Pages metadata matched the checked-in client document.
- A cancelled Home request previously became a source failure inside the concurrent feed loader. Cancellation now stays silent through the group. Changing the active account resets Home, while rotating a token leaves the current feed in place.
- Notifications keep server order and group adjacent events by author DID and reason across page boundaries. Each available post gets its own link. Preview lookups share the existing batched getPosts path, skip non-post records and reuse known subjects. Missing media or an unavailable post can leave a text-only row.
- A tap on Translate starts one Apple translation request. Dismissing a download leaves the post eligible for another tap. There is no separate preparatory download request.
- On XOX, 63 tests passed in a temporary macOS Swift package with isolated storage, fixture networking and media prefetch disabled. The [regression tests](../AppleSkyTests/InteractionRegressionTests.swift) cover retrying translation, cancellation, legacy identity decoding, grouping and distinct photo and video thumbnails. The OAuth fixture also cancelled Home requests after both blank and entered-handle sign-in and checked that loading stopped without errors or dropped sources.
- The generic iOS test build compiles the app and test targets. Interactive checks remain open for the eye tap and hold gestures, VoiceOver, field focus, the native translation sheet and the live notification list. No simulator runtime was installed and no UI tests ran on the personal phone.

## Home after sign-in (0.8.19)

The 0.8.18 cancellation checks covered native Swift errors and cancelled URLs. A follow-up fixture reproduced the reported retry banner by returning a reconstructed Foundation error with domain Swift.CancellationError and code 1. That object no longer passes a Swift type check. Home now checks the domain and code, including underlying errors. Cancelling one source preserves posts from the others. Cancelling the parent still stops the whole load.

A signed-in fixture returned three Following posts without another cursor and a continuing discovery feed. The old mixer hid all three Following posts while discovery kept paging. The mixer now serves buffered posts even after a source has no further cursor. Home binds the account's preferences before loading, rejects stale guest stores and retains visible IDs when a refresh is interrupted.

On XOX, 70 tests passed in the isolated macOS package, including three fullscreen video tests for seeking, swipe routing and profile order. The fixture checked the guest-to-account transition, authenticated timeline and generator requests, a single cancelled source, the Foundation retry banner, pagination after cancellation, viewer changes and Following alone. These checks used synthetic accounts and responses. No personal feed contents were read.

### Email sign-in and notifications (build 75)

- **Sign in with email** starts the [server-first OAuth flow](https://atproto.com/specs/oauth) with Bluesky and no login hint. Email entry happens on the provider page. Use a handle for another host.
- Eleven offline Swift tests passed, including email routing, adjacent groups with overlapping pages, distinct preview requests and per-post media. The deployed metadata matched the checkout, including the redirect URI. Bluesky discovery returned the expected issuer.
- Live email authentication, callback completion and visual checks of the notification list remain untested.
