"""Self-checks for which catalogs the tools read and write.

`english_hashes.py` and `translation_io.py` used to glob `**/*.xcstrings` from
the repo root. A checkout with a local DerivedData folder under `build/` (33 GB
in one worktree) made that walk run for ever, and it found catalog copies there
and in the worktrees under `.claude/worktrees/`, which `translation_io.py
import --apply` would then have written into.
"""
import os
import subprocess
import tempfile

import xcstrings


def _write(root, relative, text="{}"):
    path = os.path.join(root, relative)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as handle:
        handle.write(text)


def _git(root, *args):
    subprocess.run(["git", "-C", root, *args], check=True, capture_output=True)


def test_catalog_paths_skips_ignored_build_output_and_nested_worktrees():
    with tempfile.TemporaryDirectory() as root:
        root = os.path.realpath(root)
        _git(root, "init", "-q")
        _write(root, ".gitignore", "build/\n.claude/worktrees/\n")
        _write(root, "App/Localizable.xcstrings")
        _git(root, "add", ".")
        _write(root, "Widgets/Localizable.xcstrings")  # new, not yet added: still a catalog
        _write(root, "build/dd/Build/Products/App.app/Localizable.xcstrings")
        _write(root, ".claude/worktrees/other/App/Localizable.xcstrings")
        _git(os.path.join(root, ".claude/worktrees/other"), "init", "-q")

        assert xcstrings.catalog_paths(root) == [
            os.path.join(root, "App/Localizable.xcstrings"),
            os.path.join(root, "Widgets/Localizable.xcstrings"),
        ]


def test_catalog_paths_skips_a_tracked_catalog_deleted_from_the_working_tree():
    with tempfile.TemporaryDirectory() as root:
        root = os.path.realpath(root)
        _git(root, "init", "-q")
        _write(root, "App/Localizable.xcstrings")
        _write(root, "Old/Localizable.xcstrings")
        _git(root, "add", ".")
        os.remove(os.path.join(root, "Old/Localizable.xcstrings"))

        assert xcstrings.catalog_paths(root) == [os.path.join(root, "App/Localizable.xcstrings")]


if __name__ == "__main__":
    import sys
    import traceback

    cases = [(n, f) for n, f in sorted(globals().items()) if n.startswith("test_")]
    failures = 0
    for name, case in cases:
        try:
            case()
            print(f"  ok    {name}")
        except Exception:
            failures += 1
            print(f"  FAIL  {name}")
            traceback.print_exc()
    print(f"\n{len(cases) - failures}/{len(cases)} passed")
    sys.exit(1 if failures else 0)
