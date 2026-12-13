"""Build a public index of references only. Never use an authenticated session."""
import concurrent.futures
import json
from pathlib import Path
import re
import sys
import time
from urllib.parse import urlencode
from urllib.request import urlopen

SOURCE = Path(__file__).resolve().parents[1] / "AppleSky/Resources/GuestArtists.json"


def fetch(did):
    params = urlencode(dict(actor=did, filter="posts_with_media", limit=10))
    url = "https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?" + params
    try:
        with urlopen(url, timeout=15) as response:
            return json.load(response)["feed"]
    except (OSError, ValueError, KeyError) as error:
        print(f"{did}: {error}", file=sys.stderr)
        return None


def build(artists, feeds, now):
    if not 1 <= len(artists) <= 60 or len(set(artists)) != len(artists):
        raise ValueError("Expected 1–60 unique artists")
    if sum(feed is not None for feed in feeds) * 4 < len(artists) * 3:
        raise ValueError("Too many failed requests; keep previous catalog")
    posts = {}
    # Show each artist’s newest work before their second post, and so on.
    for did, feed in zip(artists, feeds):
        if not re.fullmatch(r"did:plc:[a-z2-7]{24}", did):
            raise ValueError(f"Invalid artist DID: {did}")
        rank = 0
        for item in feed or []:
            post = item["post"]
            uri = post["uri"]
            if (item.get("reason") or post["author"]["did"] != did or
                    not re.fullmatch(f"at://{did}/app[.]bsky[.]feed[.]post/[a-z0-9_-]{{1,64}}", uri)):
                continue
            if uri not in posts:
                posts[uri] = (-rank, post["indexedAt"])
                rank += 1
    if not posts:
        raise ValueError("Empty catalog")
    return dict(version=1, generatedAt=now, artists=artists,
                posts=sorted(posts, key=posts.get, reverse=True))


if __name__ == "__main__":
    artists = [row["did"] for row in json.loads(SOURCE.read_text())]
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        feeds = list(pool.map(fetch, artists))
    catalog = build(artists, feeds, int(time.time()))
    print(json.dumps(catalog, separators=(",", ":")))
