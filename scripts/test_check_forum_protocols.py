import json
import unittest
from unittest.mock import patch

import check_forum_protocols as forum


class ForumProtocolTests(unittest.TestCase):
    def test_github_catalogs_and_schemas_use_their_maintained_repositories(self):
        urls = {name: url for name, url, _ in forum.sources()}
        for ns, repo, names in [
            ("app.bsky.feed", "bsky", ["defs", "post", "searchPostsV2", "searchTopics"]),
            ("com.atproto.space", "atproto", ["listRecords", "putRecord"]),
        ]:
            path = "lexicons/" + ns.replace(".", "/")
            self.assertEqual(urls["catalog/" + ns],
                             f"https://api.github.com/repos/bluesky-social/{repo}/contents/{path}?ref=main")
            for name in names:
                self.assertEqual(urls[ns + "." + name],
                                 f"https://raw.githubusercontent.com/bluesky-social/{repo}/main/{path}/{name}.json")

    def test_shared_definitions_and_record_schemas_have_distinct_requirements(self):
        def check(name, definitions):
            schema = {"id": name, "defs": {key: {"type": "object"} for key in definitions}}
            with patch.object(forum, "fetch", return_value=json.dumps(schema)):
                return forum.check((name, "unused", "schema"))

        shared = ["postView", "interaction"]
        self.assertTrue(check("app.bsky.feed.defs", shared))
        with self.assertRaisesRegex(ValueError, "wrong schema"):
            check("app.bsky.feed.defs", ["interaction"])
        with self.assertRaisesRegex(ValueError, "wrong schema"):
            check("app.bsky.feed.post", shared)


if __name__ == "__main__":
    unittest.main()
