"""Read-only Forum compatibility checks. Explicit --accept after a reviewed change."""
import concurrent.futures
import hashlib
import json
from pathlib import Path
import re
import sys
import urllib.request

BASE = Path(__file__).with_name("forum_protocols.json")
SOURCES = [
    ("atmospheregroups.org/spec", "main", "lexicons/org/atgrp", "org.atgrp", "about config declaration confirmation membership rule role requestJoin cancelJoinRequest leaveGroup authParticipate"),
    ("atmospheregroups.org/spec", "main", "lexicons/org/atgrp/mod", "org.atgrp.mod", "submitReport"),
    ("bretton.dev/coves", "main", "internal/atproto/lexicon/social/coves/community", "social.coves.community", "subscription get list search getModerators"),
    ("bretton.dev/coves", "main", "internal/atproto/lexicon/social/coves/feed", "social.coves.feed", "getFeed vote"),
    ("juprodh.me/lichen.wiki", "main", "lexicons", "wiki.lichen", "note noteRevision getNote getWiki listNotes searchWikis"),
    ("tangled.org/core", "master", "lexicons/org/tangled/repo", "org.tangled.repo", "getRepoByName listPulls listIssues"),
    ("bluesky-social/atproto", "main", "lexicons/com/atproto/space", "com.atproto.space", "listRecords putRecord deleteRecord authorizeSpaceSync getDelegationToken"),
    ("bluesky-social/bsky", "main", "lexicons/app/bsky/feed", "app.bsky.feed", "defs post like searchPosts searchPostsV2 searchTopics getPostThread"),
]
PROBES = {
    "relay": ("https://bsky.network/xrpc/com.atproto.sync.listReposByCollection?collection=org.atgrp.declaration&limit=1", "repos"),
    "coves": ("https://coves.social/xrpc/social.coves.community.list?limit=1&visibility=public", "communities"),
    "garden-host": ("https://gh1.host.atmo.garden/.well-known/oauth-authorization-server", "pushed_authorization_request_endpoint"),
    "robocracy-host": ("https://groups.robocracy.org/.well-known/oauth-authorization-server", "pushed_authorization_request_endpoint"),
    "grain-host": ("https://groups.grain.social/.well-known/oauth-authorization-server", "pushed_authorization_request_endpoint"),
    "tangled": ("https://api.tangled.org/xrpc/org.tangled.repo.getRepoByName?owner=did:plc:wshs7t2adsemcrrd4snkeqli&name=core", "uri"),
    "lichen": ("https://lichen.wiki/xrpc/wiki.lichen.searchWikis?limit=1", "wikis"),
    "bluesky": ("https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile?actor=bsky.app", "did"),
    "identity": ("https://slingshot.microcosm.blue/xrpc/blue.microcosm.identity.resolveMiniDoc?identifier=bsky.app", "pds"),
}

def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": "AppleSky/ForumCompatibility"})
    with urllib.request.urlopen(req, timeout=18) as response:
        return response.read(4000000).decode()

def sources():
    yield "spec", "https://tangled.org/atmospheregroups.org/spec/raw/main/spec.md", "doc"
    yield "spaces", "https://raw.githubusercontent.com/bluesky-social/proposals/main/0016-permissioned-data/README.md", "doc"
    for repo, ref, path, ns, names in SOURCES:
        # Bluesky maintains the app schemas separately from the protocol schemas.
        if repo.startswith("bluesky-social/"):
            yield "catalog/" + ns, f"https://api.github.com/repos/{repo}/contents/{path}?ref={ref}", "github"
            raw = f"https://raw.githubusercontent.com/{repo}/{ref}/{path}/"
        else:
            base = "https://tangled.org/" + repo
            yield "catalog/" + ns, f"{base}/tree/{ref}/{path}", "tree"
            raw = f"{base}/raw/{ref}/{path}/"
        for name in names.split():
            nsid = ns + "." + name
            yield nsid, raw + (nsid if ns == "wiki.lichen" else name) + ".json", "schema"
    for name, (url, field) in PROBES.items():
        yield "live/" + name, url, "probe:" + field

def check(job):
    name, url, kind = job
    text = fetch(url)
    if kind == "doc":
        if len(text) < 2000 or text.lstrip().startswith("<"):
            raise ValueError("unexpected document")
        value = text
    elif kind == "tree":
        path = url.split("tangled.org/", 1)[1].replace("/tree/", "/blob/")
        names = re.findall('href="/' + re.escape(path) + r'/([^"/]+\.json)"', text)
        if not names:
            raise ValueError("catalog unavailable")
        return sorted(set(names))
    elif kind == "github":
        return sorted(item["name"] for item in json.loads(text) if item["name"].endswith(".json"))
    elif kind.startswith("probe:"):
        if kind[6:] not in json.loads(text):
            raise ValueError("missing " + kind[6:])
        return None
    else:
        value = json.loads(text)
        required = {"postView", "interaction"} if name == "app.bsky.feed.defs" else {"main"}
        if value.get("id") != name or not required.issubset(value["defs"]):
            raise ValueError("wrong schema")
        if name == "app.bsky.feed.post":
            field = value["defs"]["main"]["record"]["properties"]["text"]
            print("Bluesky post limits", field.get("maxGraphemes"), field.get("maxLength"))
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()

def main():
    old = json.loads(BASE.read_text()) if BASE.exists() else {}
    snapshot = {}
    errors = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
        jobs = {pool.submit(check, job): job for job in sources()}
        for future, (name, url, kind) in jobs.items():
            try:
                result = future.result()
                if result is not None:
                    snapshot[name] = result
            except Exception as exc:
                print("UNVERIFIED", name, url, exc)
                errors += 1
                continue
            if old and result != old.get(name):
                print("REVIEW", name, url)
                if isinstance(result, list):
                    print("added", sorted(set(result) - set(old.get(name, []))), "removed", sorted(set(old.get(name, [])) - set(result)))
    print(len(snapshot), "checked sources,", len(PROBES), "live probes,", errors, "unverified")
    if errors:
        return 2
    if "--accept" in sys.argv:
        BASE.write_text(json.dumps(snapshot, sort_keys=True, indent=2) + "\n")
        return 0
    return int(snapshot != old)

if __name__ == "__main__":
    sys.exit(main())
