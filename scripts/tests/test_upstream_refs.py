"""Tests of scripts/upstream_refs.py with a fake GitHub API: `python3 -m unittest discover -s scripts/tests`."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import upstream_refs as ur  # noqa: E402

PATCH_A = """# Purged-snaps scrub.
# Upstream: ceph/ceph#100 (main, merged), carried here as the backport ceph/ceph#101 (open; one commit abcdef12, cherry-picked
# from 1111222a). Trackers: https://tracker.ceph.com/issues/5001 and /5002.
# Why: so ceph/ceph#102 (the same plus more) is not needed; see tracker #5003.
# Drop when: a release has it.
diff
"""
PATCH_B = """# Own patch. Overlaps upstream tracker 6001 / PR #103 (default ports); related: ceph/ceph#101.
# Drop when: x.
"""


class Parse(unittest.TestCase):
    def test_references(self):
        prs, trackers, shas = ur.references(PATCH_A)
        self.assertEqual(prs, ["100", "101", "102"])
        self.assertEqual(trackers, ["5001", "5002", "5003"])
        self.assertEqual(shas, ["1111222a", "abcdef12"])
        prs, trackers, _ = ur.references(PATCH_B)
        self.assertEqual((prs, trackers), (["101", "103"], ["6001"]))

    def test_tracker_url_with_a_backport_issue(self):
        # the header style of 0004 and 0005: the backport's tracker issue after the main one
        _, trackers, _ = ur.references("# Upstream: ceph/ceph#1. Trackers: https://tracker.ceph.com/issues/81171, backport /81200.")
        self.assertEqual(trackers, ["81171", "81200"])

    def test_carried_is_the_upstream_field(self):
        self.assertEqual(ur.carried(PATCH_A), {"100", "101"})
        self.assertEqual(ur.carried(PATCH_B), set())


def fake_api(prs, commits, tags, contained):
    """gh api stand-in: prs {num: dict}, commits {num: [sha]}, tags {prefix: [tag]}, contained {(sha, tag)}."""

    def api(args):
        path = args[0]
        if path.startswith("repos/ceph/ceph/git/matching-refs/tags/v"):
            prefix = path.rsplit("/v", 1)[1]
            return [{"ref": f"refs/tags/{t}"} for t in tags.get(prefix, [])]
        if "/compare/" in path:
            tag, sha = path.rsplit("/", 1)[1].split("...")
            return "behind" if (sha, tag) in contained else "ahead"
        if "/pulls/" in path and "/commits" in path:
            num = path.split("/pulls/")[1].split("/")[0]
            return [{"sha": c} for c in commits.get(num, [])]
        if "/pulls/" in path:
            num = path.rsplit("/", 1)[1]
            if num not in prs:
                raise RuntimeError("HTTP 404: Not Found")
            return prs[num]
        raise AssertionError(path)

    return api


def pr(state="open", merged=None, base="main", updated="2026-12-01T00:00:00Z", head="h" * 40, merge_sha=None, title="t"):
    return {
        "title": title, "state": state, "merged_at": merged, "base": {"ref": base}, "updated_at": updated,
        "head": {"sha": head}, "merge_commit_sha": merge_sha,
    }


class Report(unittest.TestCase):
    def run_report(self, prs, commits=None, contained=()):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d) / "nix/pkgs/ceph/patches"
            base.mkdir(parents=True)
            (base / "0001-a.patch").write_text(PATCH_A)
            (base / "0002-b.patch").write_text(PATCH_B)
            (Path(d) / "nix/pkgs/ceph/default.nix").write_text('cephSource "20.2.5" x\ncephSource "21.2.0" y\n')
            self.assertEqual(ur.default_versions(d), {"tentacle": "20.2.5", "umbrella": "21.2.0"})
            tags = {"20.2.": ["v20.2.4", "v20.2.5", "v20.2.6", "v20.2.6-rc1"], "21.2.": ["v21.2.0"]}
            api = fake_api(prs, commits or {}, tags, set(contained))
            return ur.report(d, {"tentacle": "20.2.5", "umbrella": "21.2.0"}, api)

    def test_flags(self):
        out = self.run_report(
            {
                "100": pr("closed", merged="2026-11-01T00:00:00Z", merge_sha="m100"),
                "101": pr(updated="2026-12-05T00:00:00Z"),
                "102": pr("closed"),
                "103": pr("closed", merged="2026-03-01T00:00:00Z", merge_sha="m103"),
            },
            commits={"101": ["ffffffffffff"]},  # our header's abcdef12 and 1111222a are gone: rewritten
            contained={("m103", "v20.2.6"), ("m103", "v21.2.0")},
        )
        needs = out.split("### Needs a look")[1].split("| PR |")[0]
        self.assertIn("#100", needs)
        self.assertIn("MERGED", needs)
        self.assertIn("#101 (`patches/0001-a`, `patches/0002-b`): CHANGED", needs)
        self.assertIn("#102 (`patches/0001-a`): CLOSED", needs)
        self.assertIn("#103 (`patches/0002-b`): MERGED RELEASED(v20.2.6)", needs)
        self.assertIn("tentacle: v20.2.6; umbrella: v21.2.0", out)  # in a newer tag, and in the carried 21.2.0
        self.assertIn("none of the carried releases", out)  # #100 is in no tag
        self.assertNotIn("v20.2.4", out)
        self.assertNotIn("rc1", out)
        self.assertIn("[5001](https://tracker.ceph.com/issues/5001)", out)

    def test_open_pr_with_our_commit_is_unchanged(self):
        out = self.run_report(
            {"100": pr("closed", merged="2026-11-01T00:00:00Z"), "101": pr(), "102": pr(), "103": pr()},
            commits={"101": ["abcdef12" + "0" * 32]},
        )
        self.assertNotIn("CHANGED", out)
        self.assertNotIn("UPDATED", out)

    def test_network_errors_are_notes(self):
        out = self.run_report({})
        self.assertIn("### Notes", out)
        self.assertIn("#100 (`patches/0001-a`) not read: HTTP 404", out)


if __name__ == "__main__":
    unittest.main()
