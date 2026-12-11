"""Self-checks for the Mac-target union in sync_catalogs.py."""
import json
import os

import pytest

import sync_catalogs as sc


def stringsdata(root, target, name, keys):
    folder = os.path.join(root, "Build", "Intermediates.noindex", "YourPods.build", "Debug-sdk",
                          f"{target}.build", "Objects-normal", "arm64")
    os.makedirs(folder, exist_ok=True)
    data = {"source": f"/src/{name}.swift",
            "tables": {"Localizable": [{"key": key, "comment": f"c-{key}"} for key in keys]}}
    with open(os.path.join(folder, f"{name}.stringsdata"), "w") as handle:
        json.dump(data, handle)


def test_the_app_catalog_reads_the_union_of_the_ios_and_mac_targets(tmp_path):
    stringsdata(tmp_path, "YourPods", "View", ["Shared", "iOS only"])
    stringsdata(tmp_path, "YourPodsMac", "MacCommands", ["Shared", "Mac only"])
    assert set(sc.sources_for(str(tmp_path), "YourPods")) == {"Shared", "iOS only", "Mac only"}


def test_another_catalog_is_not_widened_by_the_mac_target(tmp_path):
    stringsdata(tmp_path, "YourPodsWatch", "Watch", ["Watch only"])
    stringsdata(tmp_path, "YourPodsMac", "MacCommands", ["Mac only"])
    assert set(sc.sources_for(str(tmp_path), "YourPodsWatch")) == {"Watch only"}


def test_a_missing_mac_build_stops_the_sync(tmp_path):
    stringsdata(tmp_path, "YourPods", "View", ["iOS only"])
    with pytest.raises(SystemExit, match="YourPodsMac"):
        sc.sources_for(str(tmp_path), "YourPods")


def test_the_removed_orphan_is_no_longer_pinned():
    assert "Export saved to: %@" not in sc.KEEP_UNEXTRACTED
