# Post editing research (Anisota-compatible)

Status: **research only** — not implemented in AppleSky yet.

Goal: when we add “Edit post”, edits made here should interoperate with
[anisota.net](https://anisota.net)’s Edit Posts feature (and vice versa), and remain
usable on Bluesky’s AppView where possible.

## What Anisota does

From Anisota’s author ([@dame.is](https://bsky.app/profile/dame.is) / @anisota.net),
editing a published Bluesky post is:

1. **Delete** the existing `app.bsky.feed.post` record.
2. **Create** a new `app.bsky.feed.post` at the **same `rkey`**.

The AT URI (`at://did/…/app.bsky.feed.post/<rkey>`) stays stable, so replies, likes,
quotes, and other strong refs that point at the URI keep resolving. Engagement
*counts* in bsky.app sometimes reset in places that key off CID rather than URI;
Anisota notes that explicitly. There is **no client-side time limit** on Anisota
edits. Edit history is “doable, just not implemented.”

Anisota also has separate Atmosphere lexicons (`net.anisota.feed.post`,
`net.anisota.feed.draft`) for Anisota-native content. Those are **not** what Edit
Posts uses for ordinary Bluesky posts — Bluesky posts stay `app.bsky.feed.post`.

## Why not plain `putRecord`?

`com.atproto.repo.putRecord` on the same collection/rkey succeeds at the PDS
(lexicon-agnostic), but **Bluesky’s AppView historically ignores in-place post
updates** and keeps serving the first indexed version for threads/feeds
([atproto discussion #3038](https://github.com/bluesky-social/atproto/discussions/3038)).
Clients that only `putRecord` look “edited” on `getRecord` / sometimes `getPosts`,
but not on `getPostThread` / bsky.app.

Delete + recreate-at-same-rkey is what third-party tools (Anisota, pdsls “recreate”,
Lazurite) use so the AppView reindexes.

## Recommended AppleSky approach (when we build it)

Match Anisota:

```
1. getRecord(repo, app.bsky.feed.post, rkey)  → current value + cid
2. Build updated record:
   - Keep $type, createdAt (original), reply, embed (unless we allow media edits),
     langs, labels, tags, facets regenerated from new text
   - Replace text (+ facets)
   - Do not invent unofficial fields (no editedAt on app.bsky.feed.post)
3. deleteRecord(…, rkey)
4. createRecord(…, rkey: same, record: updated)
   — or putRecord after delete; same URI either way
```

Optional hardening:

- `swapRecord` / retry on races if we ever put without delete.
- Warn that likes/repost **counts** may look wrong on bsky.app after an edit
  (CID-mismatched backlinks — see social-app #8781 / #10506).
- Show an “Edited” affordance locally if we can detect CID ≠ first commit
  (AppView does not give a first-class edited flag today).

### UI scope for a first version

- Own posts only, from `PostContextMenu`.
- Text (+ facets) only; keep existing images/video/external embeds unchanged
  (matches Bluesky’s own long-term edit sketch).
- Re-open `ComposeScreen` seeded with the post URI + current text.

### Explicitly out of scope for Anisota parity

- Writing `net.anisota.feed.post` / drafts — different product surface.
- Waiting for Bluesky’s official guarded edit protocol (time window, once-only,
  version history). If/when that ships, re-evaluate; Anisota’s delete+recreate
  may become legacy.

## Bluesky official direction (context)

Bluesky has discussed first-class edits (short window, once, “edited” badge,
history). That is **not** shipping as of this note and is **not** what Anisota
implements. Prefer Anisota’s delete+same-rkey for cross-client parity *now*;
revisit when AppView grows real edit semantics.

## Checklist when implementing

- [ ] `createRecord` / `putRecord` with explicit `rkey` already available in `BskyAPI`
- [ ] Menu item only when `post.author.did == session.activeDid`
- [ ] Preserve `createdAt` and `reply` from the original record
- [ ] Regenerate facets the same way compose does
- [ ] Refresh thread / feed after edit (seed `PostSeed` / invalidate caches)
- [ ] Manual check: edit in AppleSky → visible in Anisota; edit in Anisota → visible here
- [ ] Manual check: replies under the post still load (same URI)
