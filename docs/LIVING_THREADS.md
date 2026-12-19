# Living Threads

A good idea should become more valuable over time. Keep useful work connected to the original discussion and its authors. Age alone should never make a contribution less useful.

## What readers see

Open a Forum discussion and tap Living Thread. The collection includes links from the original post and visible replies, plus contributions identified by a label at the start of a reply. Search by text, handle or URL, or read from oldest to newest. Show in discussion jumps to the source. The highlight menu on a reply can credit earlier work by including its permanent Bluesky URL in a new contribution.

The collection is a view of the discussion returned by the server. It cannot recover deleted records, unavailable branches or replies omitted by the server. Moderation still applies. The app never follows a nomination to retrieve a hidden post. Watched search can also scan visible replies while the conversation is cached.

## Public replies

Add to thread opens the existing composer with an editable prefix. The contribution is public only after the user posts it. No app-specific lexicon is needed. The durable identity of the discussion is the original post's AT URI.

| Prefix | Intended use |
| --- | --- |
| [Resource] | Reference, research, example or tool |
| [Update] | Progress, experiment or changed circumstances |
| [Solution] | A suggested fix, with credit to the person who found it |
| [Project] | Implementation, prototype or repository |
| [Wiki] | Evolving article or documentation |

A solution label is a contributor's suggestion. It grants no authority or endorsement. Multiple contributions may discuss the same URL. Preserve each author's context. A project link in an update can be found under both categories.

## Connected services

- Group discovery lists public org.atgrp.declaration records on the relay. AppleSky resolves candidate identities through Slingshot and confirms the DID document, handle, host and declaration on selection. Grain is an optional host. Coves communities use the Coves directory. Following a hashtag and saving a shortcut are local preferences. Group admission and Coves subscriptions use separate services. Administrative actions use the host's own permissions and interface.
- Bluesky likes count as upvotes. See [Forum votes](FORUM_VOTES.md) for public downvotes and indexing.
- Tangled previews use public repository manifests, issues and pull requests. Contribution actions open Tangled. A preview fetches live project activity only when opened.
- Lichen readers browse public articles and revision records. Editing checks the viewer's permission and current revision before writing. New notes and their initial full-text revision use a single repository transaction. Check acceptance on Lichen before sharing the link. Private wikis are outside this flow.
- Watch, recent activity, mixed discovery and Revisit keep old conversations available without reposting them. A contribution uses the normal reply and watch flow.


## Public community discussions

Open Forum → Communities → Groups. Choose a group or select Create community and approve setup on the selected host. The host authorizes signup and controls its available profile and membership settings. Group credentials stay separate from your personal login. Member information requires a separate request. Saving a group shortcut never joins the group.

Start a discussion publishes ordinary public Bluesky posts under the author’s account. The channel uses the standard additional tags field on app.bsky.feed.post. The tag is the prefix `atgrp` followed by the first 16 bytes of SHA-256 of the group DID in UTF-8, expressed in lowercase hexadecimal. It identifies the discussion through handle changes. Anyone can tag a public post. It provides no membership, endorsement or access control. No private group content is mirrored.

AppleSky carries this tag through continuations and Forum replies to tagged posts. Discovery mixes recent, top and older search results, checks the original post’s tags, and applies the viewer’s visibility settings. Search depends on indexing and is incomplete. The device remembers up to 25 recent topic URIs per account and group so it can request fresh posts during indexing. Across saved groups combines channels. The community library reads visible contributions from loaded discussions in batches.

## Writing long posts

Forum topics and replies split at 300 extended grapheme clusters or 3,000 UTF-8 bytes per post, including spoiler markers. Check the blue separators in Review, add paragraph breaks, or choose Edit as separate posts. Links, handles, hashtags and inline spoilers that exceed a single post require editing. Media and quotes stay on the first part of each original segment. A detected link card follows the link.

Publishing creates a normal chain of replies. Keep the composer open if a send fails. Resume skips confirmed posts. A lost response can leave the last write uncertain, so check Bluesky before retrying after a connection loss.

## Compatibility checks

Run `python3 -B scripts/check_forum_protocols.py` on XOX. Exit 1 indicates upstream changes and exit 2 indicates unavailable sources. Inspect schema and catalog changes and update the affected code and tests before accepting a new baseline with `--accept`. Never infer removal from a failed probe.
