# AppleSky protocol review

This source review covers the iOS app and its share extension. The checks below include public metadata reads and offline Swift assertions. They do not measure production traffic, certify every third-party PDS or exercise a real user’s credentials.

## Sharing a post as an image

Choose **Share → Share as image** on an eligible post, then Card or Story and Day or Night. Save requests add-only Photos access. Share image hands a PNG to the system share sheet. Story produces a 1080 × 1920 canvas. No Instagram-specific integration is required.

Bluesky's [image screen](https://github.com/bluesky-social/social-app/blob/main/src/features/postImage/PostImageScreen.tsx) uses its post query and captures a view locally. AppleSky passes the loaded AppView post straight into [PostImageSheet](../AppleSky/UI/PostImageSheet.swift). Rendering, saving and changing styles make zero XRPC calls, create no records and upload no blobs. On a cold cache, the sheet may load an avatar and up to four thumbnails or image URLs through ImageLoader. Video uses its poster. A direct quote includes author and text with an attachment indicator. Deeper quotes and external card previews are omitted.

[Bluesky's eligibility check](https://github.com/bluesky-social/social-app/blob/main/src/features/postImage/useCanSharePostImage.ts) considers logged-out visibility, moderation decisions, quotes and labeled link cards. AppleSky lacks the full moderation engine. It conservatively declines any author, post, self or external label, including on direct quotes, plus blocked or muted authors and unavailable quotes. This can exclude innocuous labels. Spoiler text is masked. A previously loaded snapshot cannot reflect later deletion or moderation changes. Sharing a link remains available.

## Protocol and service routing

| Area | Observed behavior and impact |
| --- | --- |
| Public reads | [SessionStore](../AppleSky/Core/ATProto/SessionStore.swift) routes guest reads to public.api.bsky.app. Signed-in requests go to the active account's PDS with its credentials. Chat uses the PDS proxy for did:web:api.bsky.chat#bsky_chat. These are Bluesky application services, with availability dependent on the provider. |
| Identity | [BskyAPI](../AppleSky/Core/ATProto/BskyAPI.swift) resolves PLC documents through plc.directory and now reads the web DID document at /.well-known/did.json. It checks the document ID, service ID and type, and HTTPS origin. Web identities can use a different PDS host. Relative and DID-qualified service IDs work. |
| Login | [OAuth](../AppleSky/Core/ATProto/OAuth.swift) uses PAR, PKCE, state, DPoP and a subject-to-issuer check. An empty identifier now starts at the hosted authorization server. An entered identity goes through the PDS first. Metadata uses the new GitHub Pages domain. Existing grants under the old client ID may require sign-in again. |
| Refresh | SessionStore coalesces refresh by account within each process. App and chat retries now check that the original DID is still active before and after refresh. The extension has a separate process and can rotate its shared copy independently. |
| Reads and media | BskyAPI paginates feeds and batches getPosts in groups of 25. PostSeed retains up to 40 opened posts. ImageLoader downsamples, coalesces loads by URL and width bucket, and caches by URL on disk. Different width requests can still overlap on a cold cache. |
| Writes | BskyAPI uses repository procedures, including createRecord, putRecord and deleteRecord. [XRPCClient](../AppleSky/Core/ATProto/XRPCClient.swift) limits ordinary transient retries to GETs. Auth challenges have separate recovery paths. Artboards use the custom app.purplesky.collection lexicon. Treat repository records as public, including when a client hides them in its UI. |
| Video and chat | [VideoUpload](../AppleSky/Core/ATProto/VideoUpload.swift) requests scoped service authorization for video.bsky.app and polls the job at two-second intervals for at most 90 iterations. Open chat polls at six seconds, then twelve when quiet, skipping background reads. Both loops now stop on a surfaced 429 or 503. |
| Moderation | The main transport requests the Bluesky labeler with redaction plus subscribed labelers. Export checks the available labels again. AppleSky's content filters are a subset of Bluesky's moderation behavior. |

## Rate limits and remaining priorities

1. **Session storage**. SessionBackup mirrors tokens, the DPoP key and saved logins, potentially including app passwords, into session-vault.json to survive sideload re-signing. iOS file protection applies until first unlock and the app requests exclusion from backups. This is a separate JSON copy outside Keychain. Prefer Keychain-only storage or explicit opt-in recovery with separately protected encryption keys. Plan migration before removing the existing fallback.
2. **Request budgets**. GETs permit two extra attempts for transient errors. A 429 without Retry-After returns immediately. A numeric delay up to ten seconds is respected. Longer or unrecognized delays now end automatic retries instead of being shortened to ten seconds. No shared host-wide cooldown coordinates independent screens. Add per-service cooldowns and aggregate counts of requests, response status and retries, excluding tokens, user identifiers and content. Exercise simultaneous refresh, rapid feed changes, chat and uploads under simulated throttling before making capacity claims.
3. **Identity and permissions**. Test more independent PDS implementations, handle-to-DID back-links, issuer redirects, account migration and concurrent app/extension refresh. Review broad transition scopes as granular authorization becomes practical. Optional DeepL translation sends text outside the AT network. Keep that distinction visible to users.
4. **On-device acceptance**. Confirm browser callback and token refresh, card and story images with long and multilingual posts, Photos denial, VoiceOver, hold-and-slide selection and top/bottom bounce on an iPhone. A build for testing compiles the test targets but does not execute the UI suite.

## Verification and references

Public checks confirmed the deployed client ID, callback and scopes, and discovered the hosted issuer both directly and through a public PLC account's PDS. Offline Swift checks exercised export eligibility, spoiler masking, web DID discovery and retry policy. No user records or blobs were created for these checks.

The review follows the [AT Protocol DID specification](https://atproto.com/specs/did), [OAuth specification](https://atproto.com/specs/oauth), [Bluesky API hosts](https://docs.bsky.app/docs/advanced-guides/api-directory) and [service rate limits](https://github.com/bluesky-social/bsky-docs/blob/main/docs/advanced-guides/rate-limits.md). Limits vary by provider. Batched record writes still count toward individual operation budgets.
