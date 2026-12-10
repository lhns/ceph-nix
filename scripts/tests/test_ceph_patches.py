"""Fixture tests of scripts/ceph_patches.py: `python3 -m unittest discover -s scripts/tests`."""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import ceph_patches as cp  # noqa: E402

BASE = "nix/pkgs/ceph"

HEADER_OK = """# Fix a thing in cephadm. It breaks without it.
# Upstream: ceph/ceph#1 (merged)
# Why: because
# Test: tests/test_x.py fails without the patch
# Drop when: a release has it.
diff --git a/x b/x
"""

ADR = """# 15. Test

| Patch | Upstream | Why |
| --- | --- | --- |
| `0001-first` | ceph/ceph#1 | w |
| `0002-second` | none | w |
| `0025-blkdev-stacked-devices` | none | w |

| Patch | Umbrella | Why |
|---|---|---|
| 0001 | yes, variant | w |
| 0002 | no | in 21 |
| 0025 | yes | w |
"""


def write(root, rel, text):
    p = Path(root) / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(text)


def tree(root, **over):
    """A consistent repository; over replaces files by repo path (None deletes)."""
    files = {
        f"{BASE}/patches/tentacle/0001-first.patch": HEADER_OK,
        f"{BASE}/patches/umbrella/0001-first.patch": HEADER_OK,
        f"{BASE}/patches/tentacle/0002-second.patch": HEADER_OK.replace("Upstream: ceph/ceph#1 (merged)", "Own patch, not upstream"),
        f"{BASE}/patches/common/0025-blkdev-stacked-devices.patch": "common/blkdev: follow slaves\n\nbody\n",
        "docs/adr/0015-carry-upstream-backports-on-tentacle.md": ADR,
    }
    files.update({k.replace("__", "/"): v for k, v in over.items()})
    for rel, text in files.items():
        if text is not None:
            write(root, rel, text)


def lists(**over):
    store = "/nix/store/h-source/" + BASE + "/"
    d = {
        "tentacle": [
            "/nix/store/n-nixpkgs/pkgs/ceph/s3select.patch",  # nixpkgs' own patch: ignored
            store + "patches/common/0025-blkdev-stacked-devices.patch",
            store + "patches/tentacle/0001-first.patch",
            store + "patches/tentacle/0002-second.patch",
        ],
        "umbrella": [store + "patches/common/0025-blkdev-stacked-devices.patch", store + "patches/umbrella/0001-first.patch"],
    }
    d.update(over)
    return {k: cp.repo_paths(v) for k, v in d.items()}


class Check(unittest.TestCase):
    def run_check(self, files=None, lst=None):
        with tempfile.TemporaryDirectory() as d:
            tree(d, **(files or {}))
            return cp.check(d, lst or lists())

    def test_consistent(self):
        errors, warnings = self.run_check()
        self.assertEqual(errors, [])
        self.assertEqual(warnings, [])

    def test_repo_paths_ignores_foreign_patches(self):
        self.assertEqual(
            cp.repo_paths(["/nix/store/a-source/pkgs/x.patch", "/nix/store/b-source/nix/pkgs/ceph/patches/0001-a.patch"]),
            ["nix/pkgs/ceph/patches/0001-a.patch"],
        )

    def test_unapplied_file(self):
        errors, _ = self.run_check({f"{BASE}__patches__tentacle__0003-new.patch": HEADER_OK})
        self.assertIn(f"{BASE}/patches/tentacle/0003-new.patch: patch file is not applied by any track", errors)

    def test_listed_but_missing(self):
        store = "/nix/store/h-source/" + BASE + "/"
        lst = lists(umbrella=[store + "patches/common/0025-blkdev-stacked-devices.patch", store + "patches/umbrella/0009-gone.patch"])
        errors, _ = self.run_check(lst=lst)
        self.assertTrue(any("0009-gone.patch is listed but does not exist" in e for e in errors), errors)

    def test_tentacle_patch_without_adr_row(self):
        adr = ADR.replace("| `0002-second` | none | w |\n", "")
        errors, _ = self.run_check({"docs__adr__0015-carry-upstream-backports-on-tentacle.md": adr})
        self.assertIn("tentacle: patch 0002 has no row in ADR 0015's tables", errors)

    def test_row_name_must_match_file(self):
        adr = ADR.replace("`0002-second`", "`0002-other`")
        errors, _ = self.run_check({"docs__adr__0015-carry-upstream-backports-on-tentacle.md": adr})
        self.assertTrue(any("0002-other" in e and "does not match" in e for e in errors), errors)

    def test_row_without_applied_patch(self):
        adr = ADR + "| `0003-third` | none | w |\n"
        errors, _ = self.run_check({"docs__adr__0015-carry-upstream-backports-on-tentacle.md": adr})
        self.assertIn("ADR 0015 has a row for patch 0003 but tentacle does not apply it", errors)

    def test_umbrella_table_must_agree(self):
        store = "/nix/store/h-source/" + BASE + "/"
        # applied on umbrella but the table says no
        lst = lists(umbrella=[store + "patches/common/0025-blkdev-stacked-devices.patch", store + "patches/umbrella/0001-first.patch", store + "patches/tentacle/0002-second.patch"])
        errors, _ = self.run_check(lst=lst)
        self.assertTrue(any("0002" in e and "says 'no'" in e for e in errors), errors)
        # the table says yes but it is not applied
        lst = lists(umbrella=[store + "patches/common/0025-blkdev-stacked-devices.patch"])
        errors, _ = self.run_check(lst=lst)
        self.assertIn("ADR 0015's Umbrella table says 'yes' for 0001 but umbrella does not apply it", errors)

    def test_blkdev_is_a_numbered_patch_without_header(self):
        adr = ADR.replace("| `0025-blkdev-stacked-devices` | none | w |\n", "")
        errors, _ = self.run_check({"docs__adr__0015-carry-upstream-backports-on-tentacle.md": adr})
        self.assertIn("tentacle: patch 0025 has no row in ADR 0015's tables", errors)

    def test_unnumbered_file_name(self):
        store = "/nix/store/h-source/" + BASE + "/"
        lst = lists(tentacle=[store + "patches/tentacle/stray.patch"])
        errors, _ = self.run_check({f"{BASE}__patches__tentacle__stray.patch": HEADER_OK}, lst=lst)
        self.assertIn(f"{BASE}/patches/tentacle/stray.patch: file name has no four-digit number", errors)

    def test_duplicate_number(self):
        store = "/nix/store/h-source/" + BASE + "/"
        lst = lists(umbrella=[store + "patches/umbrella/0001-first.patch", store + "patches/tentacle/0001-first.patch"])
        errors, _ = self.run_check(lst=lst)
        self.assertTrue(any("applied twice" in e for e in errors), errors)

    def test_folder_says_where_it_applies(self):
        store = "/nix/store/h-source/" + BASE + "/"
        blkdev = store + "patches/common/0025-blkdev-stacked-devices.patch"
        # a common/ file one track does not apply
        errors, _ = self.run_check(lst=lists(umbrella=[store + "patches/umbrella/0001-first.patch"]))
        self.assertIn(f"{BASE}/patches/common/0025-blkdev-stacked-devices.patch: in common/ but not applied by umbrella",
                      errors)
        # a tentacle/ file that umbrella applies too
        lst = lists(umbrella=[blkdev, store + "patches/umbrella/0001-first.patch", store + "patches/tentacle/0002-second.patch"])
        errors, _ = self.run_check(lst=lst)
        self.assertIn(f"{BASE}/patches/tentacle/0002-second.patch: in tentacle/ but also applied by umbrella", errors)
        # a file outside the folders
        lst = lists(tentacle=[blkdev, store + "patches/tentacle/0001-first.patch", store + "patches/0002-second.patch"])
        errors, _ = self.run_check({f"{BASE}__patches__0002-second.patch": HEADER_OK, f"{BASE}__patches__tentacle__0002-second.patch": None}, lst=lst)
        self.assertIn(f"{BASE}/patches/0002-second.patch: not in common/ or a track's folder (tentacle, umbrella)", errors)

    def test_header_fields(self):
        for drop, needle in [
            ("Upstream: ceph/ceph#1 (merged)\n", "neither `Upstream:` nor `Own patch`"),
            ("Test: tests/test_x.py fails without the patch\n", "does not say how it is tested"),
            ("Drop when: a release has it.\n", "no `Drop when:`"),
        ]:
            text = "".join(f"# {l}\n" for l in HEADER_OK.splitlines() if l.startswith("#") and l[2:] + "\n" != drop)
            errors, _ = self.run_check({f"{BASE}__patches__tentacle__0001-first.patch": text})
            self.assertTrue(any(needle in e for e in errors), (needle, errors))

    def test_missing_why_only_warns(self):
        text = HEADER_OK.replace("# Why: because\n", "")
        errors, warnings = self.run_check({f"{BASE}__patches__tentacle__0001-first.patch": text})
        self.assertEqual(errors, [])
        self.assertEqual(len(warnings), 1)
        self.assertIn("no `Why:` label", warnings[0])

    def test_variant_header_conventions(self):
        # Umbrella variants name the upstream or the own patch in their second line, not at its start
        text = "# Variant. Upstream: ceph/ceph#1.\n# Test: x\n# Drop when: later.\n"
        errors, _ = self.run_check({f"{BASE}__patches__umbrella__0001-first.patch": text})
        self.assertEqual(errors, [])

    def test_cli(self):
        with tempfile.TemporaryDirectory() as d:
            tree(d)
            store = "/nix/store/h-source/"
            data = {t: [store + p for p in ps] for t, ps in lists().items()}
            write(d, "lists.json", json.dumps(data))
            self.assertEqual(cp.main(["check", "--root", d, "--lists", f"{d}/lists.json"]), 0)
            (Path(d) / BASE / "patches/tentacle/0001-first.patch").unlink()
            self.assertEqual(cp.main(["check", "--root", d, "--lists", f"{d}/lists.json"]), 1)


class Notes(unittest.TestCase):
    def test_summary(self):
        self.assertEqual(cp.summary(HEADER_OK), "Fix a thing in cephadm.")
        self.assertEqual(cp.summary("subject line\n\nbody\n"), "subject line")
        wrapped = "# cephadm: check x before an OSD\n# redeploy, and skip y. Further words.\n# Upstream: z\n"
        self.assertEqual(cp.summary(wrapped), "cephadm: check x before an OSD redeploy, and skip y.")
        self.assertTrue(cp.summary("# " + "word " * 100 + "\n").endswith("..."))

    def test_notes_with_changes(self):
        with tempfile.TemporaryDirectory() as new, tempfile.TemporaryDirectory() as old:
            tree(new)
            tree(old)
            # old release: no 0002, an old blkdev; 0001 differs; 0009 was applied and is gone now
            (Path(old) / BASE / "patches/tentacle/0002-second.patch").unlink()
            write(old, f"{BASE}/patches/tentacle/0001-first.patch", HEADER_OK + "old line\n")
            write(old, f"{BASE}/patches/tentacle/0009-gone.patch", HEADER_OK)
            cur = lists()["tentacle"]
            prev = [p for p in cur if "0002" not in p] + [f"{BASE}/patches/tentacle/0009-gone.patch"]
            md = cp.notes(new, cur, (old, prev), "v20.2.5-3")
        self.assertEqual(
            md,
            "### Source patches\n\n"
            "Applied to the Ceph source, in apply order (3; ADR 0015, 0014):\n\n"
            "1. `0025-blkdev-stacked-devices`: common/blkdev: follow slaves\n"
            "2. `0001-first`: Fix a thing in cephadm.\n"
            "3. `0002-second`: Fix a thing in cephadm.\n\n"
            "#### Changes since v20.2.5-3\n\n"
            "- added: `0002-second`: Fix a thing in cephadm.\n"
            "- removed: `0009-gone`\n"
            "- changed: `0001-first` (file content differs)\n",
        )

    def test_notes_unchanged_and_first_release(self):
        with tempfile.TemporaryDirectory() as new:
            tree(new)
            cur = lists()["umbrella"]
            same = cp.notes(new, cur, (new, cur), "v21.2.0-1")
            self.assertTrue(same.endswith("No patch added, removed or changed.\n"))
            first = cp.notes(new, cur, None, None)
            self.assertTrue(first.endswith("No previous release to compare with.\n"))
            failed = cp.notes(new, cur, None, "v21.2.0-1")
            self.assertIn("#### Changes since v21.2.0-1", failed)
            self.assertTrue(failed.endswith("The patches of v21.2.0-1 could not be evaluated, so no comparison.\n"))

    def test_cli_notes(self):
        with tempfile.TemporaryDirectory() as d:
            tree(d)
            store = "/nix/store/h-source/"
            write(d, "lists.json", json.dumps({t: [store + p for p in ps] for t, ps in lists().items()}))
            import contextlib
            import io

            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = cp.main(["notes", "--root", d, "--lists", f"{d}/lists.json", "--track", "umbrella",
                              "--prev-root", d, "--prev-lists", f"{d}/lists.json", "--prev-name", "v21.2.0-1"])
            self.assertEqual(rc, 0)
            self.assertIn("1. `0025-blkdev-stacked-devices`", out.getvalue())
            self.assertIn("No patch added, removed or changed.", out.getvalue())


if __name__ == "__main__":
    unittest.main()
