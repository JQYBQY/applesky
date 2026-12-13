import unittest
from discovery import build

A = "did:plc:" + "a" * 24
B = "did:plc:" + "b" * 24


def item(did, key):
    return {"post": {"uri": f"at://{did}/app.bsky.feed.post/{key}",
                     "author": {"did": did}, "indexedAt": key}}


class DiscoveryTests(unittest.TestCase):
    def test_balances_artists_and_skips_duplicates_reposts_and_foreign_posts(self):
        feeds = [[item(A, "9"), item(A, "9"), item(B, "8"), item(A, "7")],
                 [dict(item(B, "6"), reason={"type": "repost"}), item(B, "5")]]
        result = build([A, B], feeds, 123)
        self.assertEqual(result["posts"], [item(d, k)["post"]["uri"]
                                           for d, k in [(A, "9"), (B, "5"), (A, "7")]])

    def test_refuses_empty_invalid_or_degraded_snapshot(self):
        for artists, feeds in [([A], [[]]), ([A, B], [[item(A, "1")], None]),
                               ([A], [[item(A, "../x")]]), ([A, A], [[], []])]:
            with self.assertRaises(ValueError):
                build(artists, feeds, 123)


if __name__ == "__main__":
    unittest.main()
