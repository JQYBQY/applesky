# Guest discovery

AppleSky keeps selected public feeds first. When those are unavailable or exhausted,
the guest feed uses [v1.json](https://raw.githubusercontent.com/JQYBQY/applesky/discovery/v1.json).
Guest Search uses the same artists. Signed-in timelines and writes stay on AT Protocol.

Edit [GuestArtists.json](../AppleSky/Resources/GuestArtists.json) on main to rotate the
list without an app release. The handle is a human-readable note. Verify the stable
did:plc identifier before adding an artist. Order determines the first ten suggestions.
This file is also bundled with each build for when the catalog is unavailable.

The Guest discovery workflow runs on relevant pushes, manual dispatch and every six
hours. It reads up to ten media posts per artist from public AppView, skips reposts,
and interleaves by recency within each round. It appends a commit to the discovery
branch, separate from Pages and OAuth. Empty builds and builds with more than 25%
failed artist requests leave the last publication intact. Check Actions on failure.

The public JSON contains version 1, generatedAt (Unix seconds), artists (1–60 DIDs)
and posts (1–600 unique AT URIs). Public references remain in Git history. No post
bodies, media or viewer data are published. A client can fetch up to 25 URIs per
getPosts request, skip unavailable records and apply its normal moderation rules.
AppleSky caches the index in memory for 15 minutes, rejects snapshots over a day
old at load time, and pins one ordering until refresh. Live artist feeds provide
the fallback. Both paths require Bluesky connectivity.

Run from the repository root on macOS using Xcode's Swift compiler.

~~~sh
mkdir -p build/discovery
python3 -B scripts/test_discovery.py
python3 scripts/discovery.py > build/discovery/v1.json
cp AppleSky/Resources/GuestArtists.json build/discovery/
swiftc -swift-version 6 AppleSky/Core/DiscoveryCatalog.swift AppleSky/Core/ATProto/Models.swift AppleSky/Core/RichText.swift scripts/check-discovery.swift -o build/discovery/check
build/discovery/check build/discovery/v1.json
build/discovery/check
~~~

The last two checks use public APIs. The final one reads the deployed index.
