#!/usr/bin/env python3
import importlib.util
import io
import json
import os
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import threading
import unittest
from unittest.mock import patch
from urllib.error import HTTPError


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "ghcr_housekeeping", ROOT / ".scripts/ghcr-housekeeping.py"
)
HOUSEKEEPING = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = HOUSEKEEPING
SPEC.loader.exec_module(HOUSEKEEPING)

NOW = datetime(2026, 12, 3, 12, tzinfo=timezone.utc)


def digest(number):
    return "sha256:" + f"{number:064x}"


def version(identifier, value, created_at, tags=()):
    return {
        "id": identifier,
        "name": digest(value),
        "created_at": created_at.isoformat(),
        "metadata": {"container": {"tags": list(tags)}},
    }


def package(name):
    return {"name": name, "repository": {"full_name": "dhhyi/recipe-db"}}


class FakeAPI:
    def __init__(self, packages, versions, releases):
        self.packages = packages
        self.versions = versions
        self.releases = releases
        self.deleted = []
        self.fail_versions = set()
        self.fail_deletions = set()
        self.fail_releases = False

    def list_packages(self, owner):
        return self.packages

    def list_versions(self, owner, name):
        if name in self.fail_versions:
            raise HOUSEKEEPING.HousekeepingError("incomplete page")
        return self.versions[name]

    def list_releases(self, owner, repository):
        if self.fail_releases:
            raise HOUSEKEEPING.HousekeepingError("release API denied")
        return self.releases

    def delete_version(self, owner, name, identifier):
        if (name, identifier) in self.fail_deletions:
            raise HOUSEKEEPING.HousekeepingError("permission denied")
        self.deleted.append((name, identifier))


class FakeRegistry:
    def __init__(self):
        self.manifests = {}
        self.tags = {}
        self.blobs = {}

    def add_manifest(self, repository, value, document):
        key = (repository.lower(), digest(value))
        self.manifests[key] = (key[1], document)
        return key[1]

    def get_manifest(self, repository, reference):
        repository = repository.lower()
        reference = self.tags.get((repository, reference), reference)
        try:
            return self.manifests[(repository, reference)]
        except KeyError as error:
            raise HOUSEKEEPING.HousekeepingError(
                f"manifest not found {repository}@{reference}"
            ) from error

    def get_blob(self, repository, blob_digest):
        try:
            return self.blobs[(repository.lower(), blob_digest)]
        except KeyError as error:
            raise HOUSEKEEPING.HousekeepingError(
                f"blob not found {repository}@{blob_digest}"
            ) from error


def image_graph(registry, repository, root_value, amd_value, arm_value):
    amd = registry.add_manifest(repository, amd_value, {"manifests": []})
    arm = registry.add_manifest(repository, arm_value, {"manifests": []})
    root = registry.add_manifest(
        repository,
        root_value,
        {
            "mediaType": "application/vnd.oci.image.index.v1+json",
            "manifests": [
                {"digest": amd, "platform": {"os": "linux", "architecture": "amd64"}},
                {"digest": arm, "platform": {"os": "linux", "architecture": "arm64"}},
            ],
        },
    )
    return root, amd, arm


def build_fixture():
    registry = FakeRegistry()
    release_package = "dhhyi/recipe-db-releases"
    app_package = "dhhyi/recipe-db-recipes"
    migrator_package = "dhhyi/recipe-db-migrator-recipes-1-to-2"
    smoke_package = "dhhyi/recipe-db-smoke-test"
    cache_package = "dhhyi/recipe-db-recipes-cache"
    retired_package = "dhhyi/recipe-db-retired-project"
    unknown_package = "dhhyi/linked-package"

    app_versions = []
    release_rows = []
    inventory_rows = []
    migrator_child_versions = []
    release_times = [
        NOW - timedelta(days=1095),
        NOW - timedelta(days=731),
        NOW - timedelta(days=365),
        NOW - timedelta(days=100),
        NOW - timedelta(days=50),
        NOW - timedelta(days=1),
    ]
    for index, released_at in enumerate(release_times, start=1):
        image_value = 100 + index
        image_root, _, _ = image_graph(
            registry, app_package, image_value, 200 + index, 300 + index
        )
        image_created_at = (
            NOW - timedelta(days=1500) if index == 3 else released_at
        )
        app_versions.append(
            version(1000 + index, image_value, image_created_at, [f"sha-v{index}"])
        )
        app_versions.extend(
            [
                version(1100 + index * 2, 200 + index, image_created_at),
                version(1101 + index * 2, 300 + index, image_created_at),
            ]
        )
        inventory_value = 400 + index
        blob_digest = digest(500 + index)
        inventory = {
            "schemaVersion": 3 if index == 6 else 2,
            "revision": f"{index:040x}",
            "images": {"recipes": f"ghcr.io/dhhyi/recipe-db-recipes@{image_root}"},
            "migrations": [],
        }
        if index == 6:
            smoke_root, _, _ = image_graph(registry, smoke_package, 950, 951, 952)
            inventory["smokeTest"] = f"ghcr.io/dhhyi/recipe-db-smoke-test@{smoke_root}"
        if index == 2:
            migrator_root, _, _ = image_graph(
                registry, migrator_package, 600, 700, 701
            )
            migrator_child_versions = [
                version(3003, 700, NOW - timedelta(days=2000)),
                version(3004, 701, NOW - timedelta(days=2000)),
            ]
            inventory["migrations"] = [
                {
                    "service": "recipes",
                    "fromVersion": 1,
                    "toVersion": 2,
                    "timeoutSeconds": 300,
                    "image": f"ghcr.io/dhhyi/recipe-db-migrator-recipes-1-to-2@{migrator_root}",
                }
            ]
        artifact = {
            "schemaVersion": 2,
            "layers": [
                {
                    "mediaType": "application/json",
                    "digest": blob_digest,
                    "annotations": {"org.opencontainers.image.title": "release.json"},
                }
            ],
        }
        registry.add_manifest(release_package, inventory_value, artifact)
        registry.blobs[(release_package, blob_digest)] = json.dumps(inventory).encode()
        inventory_rows.append(
            version(2000 + index, inventory_value, released_at, [f"sha-v{index}"])
        )
        release_rows.append(
            {
                "id": index,
                "tag_name": f"v{index}",
                "draft": False,
                "prerelease": False,
                "published_at": released_at.isoformat(),
                "body": (
                    f"Release: ghcr.io/dhhyi/recipe-db-releases@{digest(inventory_value)}"
                ),
            }
        )

    app_versions.extend(
        [
            version(1010, 110, NOW - timedelta(days=1), ["latest"]),
            version(1011, 111, NOW - timedelta(days=1500), ["sha-old-unreferenced"]),
        ]
    )
    registry.add_manifest(app_package, 110, {"manifests": []})
    registry.add_manifest(app_package, 111, {"manifests": []})

    migrator_versions = [
        version(3001, 600, NOW - timedelta(days=1500), ["sha-migration"]),
        version(3002, 601, NOW - timedelta(days=1900), ["sha-old-migration"]),
    ] + migrator_child_versions
    image_graph(registry, migrator_package, 601, 702, 703)

    cache_versions = [
        version(4001, 800, NOW - timedelta(days=30), ["latest"]),
        version(4002, 801, NOW - timedelta(days=7)),
        version(4003, 802, NOW - timedelta(days=7, seconds=1)),
    ]
    for value in (800, 801, 802):
        registry.add_manifest(cache_package, value, {"manifests": []})
    registry.tags[(cache_package, "latest")] = digest(800)

    retired_versions = [
        version(5001, 900, NOW - timedelta(days=2000), ["sha-retired"])
    ]
    registry.add_manifest(retired_package, 900, {"manifests": []})
    registry.add_manifest(unknown_package, 902, {"manifests": []})

    package_rows = [
        package("recipe-db-releases"),
        package("recipe-db-recipes"),
        package("recipe-db-migrator-recipes-1-to-2"),
        package("recipe-db-smoke-test"),
        package("recipe-db-recipes-cache"),
        package("recipe-db-retired-project"),
        package("recipe-db-devcontainer-recipes"),
        package("linked-package"),
        {"name": "other-owner-package"},
    ]
    versions = {
        "recipe-db-releases": inventory_rows,
        "recipe-db-recipes": app_versions,
        "recipe-db-migrator-recipes-1-to-2": migrator_versions,
        "recipe-db-smoke-test": [
            version(8001, 950, NOW - timedelta(days=2000)),
            version(8002, 951, NOW - timedelta(days=2000)),
            version(8003, 952, NOW - timedelta(days=2000)),
        ],
        "recipe-db-recipes-cache": cache_versions,
        "recipe-db-retired-project": retired_versions,
        "recipe-db-devcontainer-recipes": [
            version(6001, 901, NOW - timedelta(days=1), ["latest"])
        ],
        "linked-package": [version(7001, 902, NOW - timedelta(days=10), ["latest"])],
    }
    return FakeAPI(package_rows, versions, release_rows), registry


class GhcrHousekeepingTests(unittest.TestCase):
    def test_retention_age_boundaries(self):
        cache_cutoff = NOW - timedelta(days=7)
        self.assertTrue(HOUSEKEEPING.is_recent_cache_version(cache_cutoff, NOW))
        self.assertFalse(
            HOUSEKEEPING.is_recent_cache_version(
                cache_cutoff - timedelta(seconds=1), NOW
            )
        )
        production_cutoff = NOW - timedelta(days=7)
        self.assertTrue(
            HOUSEKEEPING.is_recent_production_version(production_cutoff, production_cutoff)
        )
        self.assertFalse(
            HOUSEKEEPING.is_recent_production_version(
                production_cutoff - timedelta(seconds=1), production_cutoff
            )
        )

    def test_final_release_selection_excludes_drafts_prereleases_and_candidates(self):
        releases = [
            {
                "id": 1,
                "tag_name": "v1",
                "published_at": NOW.isoformat(),
                "draft": False,
                "prerelease": False,
            },
            {
                "id": 2,
                "tag_name": "v2-rc.1",
                "published_at": NOW.isoformat(),
                "draft": False,
                "prerelease": False,
            },
            {
                "id": 3,
                "tag_name": "v3",
                "published_at": NOW.isoformat(),
                "draft": False,
                "prerelease": True,
            },
            {
                "id": 4,
                "tag_name": "v4",
                "published_at": NOW.isoformat(),
                "draft": True,
                "prerelease": False,
            },
        ]
        selected = HOUSEKEEPING.final_releases(releases)
        self.assertEqual([release["id"] for _, release in selected], [1])

    def test_unknown_and_retired_packages_are_distinguished(self):
        self.assertEqual(
            HOUSEKEEPING.classify_package("recipe-db-retired-project"),
            ("application", "application"),
        )
        self.assertIsNone(
            HOUSEKEEPING.classify_package("recipe-db-devcontainer-recipes")
        )

    def test_release_inventories_protect_images_indexes_and_migrators(self):
        api, registry = build_fixture()
        api.releases.pop(0)
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 0, "\n".join(messages))
        deleted = set(api.deleted)
        self.assertIn(("recipe-db-recipes", 1001), deleted)
        self.assertIn(("recipe-db-recipes", 1011), deleted)
        self.assertNotIn(("recipe-db-recipes", 1002), deleted)
        self.assertNotIn(("recipe-db-recipes", 1003), deleted)
        self.assertNotIn(("recipe-db-recipes", 1112), deleted)
        self.assertNotIn(("recipe-db-recipes", 1113), deleted)
        self.assertNotIn(("recipe-db-migrator-recipes-1-to-2", 3001), deleted)
        self.assertNotIn(("recipe-db-migrator-recipes-1-to-2", 3003), deleted)
        self.assertNotIn(("recipe-db-migrator-recipes-1-to-2", 3004), deleted)
        self.assertIn(("recipe-db-migrator-recipes-1-to-2", 3002), deleted)
        for identifier in (8001, 8002, 8003):
            self.assertNotIn(("recipe-db-smoke-test", identifier), deleted)
        self.assertIn(("recipe-db-releases", 2001), deleted)
        self.assertNotIn(("recipe-db-releases", 2002), deleted)
        self.assertNotIn(("recipe-db-recipes-cache", 4001), deleted)
        self.assertNotIn(("recipe-db-recipes-cache", 4002), deleted)
        self.assertIn(("recipe-db-recipes-cache", 4003), deleted)
        self.assertNotIn(("recipe-db-retired-project", 5001), deleted)
        self.assertTrue(
            any("UNKNOWN package=recipe-db-devcontainer-recipes" in line for line in messages)
        )
        self.assertTrue(
            any(
                "INVENTORY package=recipe-db-devcontainer-recipes kind=unrecognized versions=1"
                in line
                for line in messages
            )
        )
        self.assertTrue(
            any("UNKNOWN package=linked-package" in line for line in messages)
        )
        self.assertTrue(
            any(
                "UNRECOGNIZED-VERSION package=linked-package version=7001" in line
                for line in messages
            )
        )
        self.assertNotIn(("linked-package", 7001), deleted)
        self.assertTrue(
            any("REVIEW package=recipe-db-retired-project" in line for line in messages)
        )
        self.assertTrue(any("storage-reclaimed=not-measured" in line for line in messages))

    def test_retains_last_twenty_final_releases_and_all_recent_releases(self):
        for days_ago, expected_retained in ((30, 20), (1, 22)):
            with self.subTest(days_ago=days_ago):
                api, registry = build_fixture()
                api.releases = []
                api.versions["recipe-db-releases"] = []
                release_package = "dhhyi/recipe-db-releases"
                for index in range(22):
                    published = NOW - timedelta(days=days_ago, minutes=index)
                    inventory_id = 20000 + index
                    blob = digest(21000 + index)
                    registry.add_manifest(release_package, inventory_id, {
                        "layers": [{"mediaType": "application/json", "digest": blob}]
                    })
                    registry.blobs[(release_package, blob)] = json.dumps({
                        "schemaVersion": 2,
                        "images": {"recipes": f"ghcr.io/dhhyi/recipe-db-recipes@{digest(106)}"},
                        "migrations": [],
                    }).encode()
                    api.versions["recipe-db-releases"].append(
                        version(22000 + index, inventory_id, published)
                    )
                    api.releases.append({
                        "id": index,
                        "tag_name": f"v{index}",
                        "published_at": published.isoformat(),
                        "draft": False,
                        "prerelease": False,
                        "body": f"ghcr.io/dhhyi/recipe-db-releases@{digest(inventory_id)}",
                    })

                messages = []
                result = HOUSEKEEPING.Housekeeper(
                    api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
                ).run()

                self.assertEqual(result, 0, "\n".join(messages))
                deleted = {identifier for name, identifier in api.deleted
                           if name == "recipe-db-releases"}
                self.assertEqual(deleted, set(range(22000 + expected_retained, 22022)))
                self.assertNotIn(("recipe-db-recipes", 1006), api.deleted)
                self.assertNotIn(("recipe-db-recipes", 1112), api.deleted)

    def test_old_unreferenced_production_version_expires_after_one_week(self):
        api, registry = build_fixture()
        name = "recipe-db-recipes"
        repository = f"dhhyi/{name}"
        for identifier, age in ((1200, timedelta(days=7)), (1201, timedelta(days=7, seconds=1))):
            api.versions[name].append(version(identifier, identifier, NOW - age))
            registry.add_manifest(repository, identifier, {"manifests": []})
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()
        self.assertEqual(result, 0, "\n".join(messages))
        self.assertNotIn((name, 1200), api.deleted)
        self.assertIn((name, 1201), api.deleted)
        self.assertTrue(any("version=1200" in message and "last-7-days" in message
                            for message in messages))

    def test_schema_three_requires_a_pinned_smoke_test_image(self):
        image = f"ghcr.io/dhhyi/recipe-db-smoke-test@{digest(950)}"
        inventory = {
            "schemaVersion": 3,
            "images": {"recipes": f"ghcr.io/dhhyi/recipe-db-recipes@{digest(100)}"},
            "migrations": [],
            "smokeTest": image,
        }
        self.assertIn(("recipe-db-smoke-test", digest(950)), HOUSEKEEPING.inventory_references(inventory))
        for invalid in (
            {key: value for key, value in inventory.items() if key != "smokeTest"},
            {**inventory, "smokeTest": "ghcr.io/dhhyi/recipe-db-recipes@sha256:" + "a" * 64},
        ):
            with self.assertRaisesRegex(HOUSEKEEPING.HousekeepingError, "smoke-test image"):
                HOUSEKEEPING.inventory_references(invalid)

    def test_missing_protected_release_inventory_blocks_production_but_not_cache(self):
        api, registry = build_fixture()
        missing = digest(9999)
        api.releases[-1]["body"] = f"release ghcr.io/dhhyi/recipe-db-releases@{missing}"
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 1)
        self.assertEqual(
            [item for item in api.deleted if item[0] != "recipe-db-recipes-cache"], []
        )
        self.assertIn(("recipe-db-recipes-cache", 4003), api.deleted)
        self.assertTrue(
            any("SKIPPED production-version deletion" in line for line in messages)
        )

    def test_unavailable_protected_manifest_blocks_production_but_cleans_cache(self):
        api, registry = build_fixture()
        del registry.manifests[("dhhyi/recipe-db-recipes", digest(206))]
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 1)
        self.assertFalse(any(item[0] == "recipe-db-recipes" for item in api.deleted))
        self.assertIn(("recipe-db-recipes-cache", 4003), api.deleted)
        self.assertTrue(any("protected release inventory" in line for line in messages))

    def test_deletion_failures_are_reported_and_do_not_stop_independent_versions(self):
        api, registry = build_fixture()
        api.releases.pop(0)
        api.fail_deletions.add(("recipe-db-recipes", 1011))
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 1)
        self.assertNotIn(("recipe-db-recipes", 1011), api.deleted)
        self.assertIn(("recipe-db-recipes", 1001), api.deleted)
        self.assertTrue(any("permission denied" in line for line in messages))

    def test_rate_limit_aborts_main_without_further_api_calls(self):
        for phase in ("list_packages", "list_versions", "list_releases",
                      "cache_deletion", "production_deletion"):
            with self.subTest(phase=phase):
                api, registry = build_fixture()
                housekeeper = HOUSEKEEPING.Housekeeper(
                    api, registry, "dhhyi", "recipe-db", now=NOW, output=lambda _: None
                )
                client = HOUSEKEEPING.GitHubAPI("token")
                method = "delete_version" if phase.endswith("_deletion") else phase
                original = getattr(api, method)

                def limited_request(*args):
                    if phase == "production_deletion" and args[1].endswith("-cache"):
                        return original(*args)
                    return client.request(
                        "https://api.github.com/test",
                        method="DELETE" if method == "delete_version" else "GET",
                    )

                error = HTTPError(
                    "https://api.github.com/test", 403, "Forbidden",
                    {"X-RateLimit-Remaining": "0"},
                    io.BytesIO(b'{"message":"API rate limit exceeded for installation."}'),
                )
                output = io.StringIO()
                with patch.dict(os.environ, {
                    "GITHUB_TOKEN": "token", "GHCR_INVENTORY_TOKEN": "inventory",
                    "GITHUB_REPOSITORY": "dhhyi/recipe-db",
                }), patch.object(HOUSEKEEPING, "Housekeeper", return_value=housekeeper), \
                        patch.object(api, method, side_effect=limited_request) as operation, \
                        patch.object(HOUSEKEEPING, "urlopen", side_effect=error) as request, \
                        patch("sys.stdout", output):
                    result = HOUSEKEEPING.main()

                self.assertEqual(result, 1)
                request.assert_called_once()
                expected_calls = len(api.deleted) + 1 if phase == "production_deletion" else 1
                self.assertEqual(operation.call_count, expected_calls)
                self.assertIn("aborting housekeeping", output.getvalue())
                if phase == "production_deletion":
                    self.assertTrue(api.deleted)
                else:
                    self.assertEqual(api.deleted, [])

    def test_incomplete_package_version_inventory_skips_that_package(self):
        api, registry = build_fixture()
        api.fail_versions.add("recipe-db-recipes")
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 1)
        self.assertFalse(any(item[0] == "recipe-db-recipes" for item in api.deleted))
        self.assertIn(("recipe-db-recipes-cache", 4003), api.deleted)
        self.assertTrue(any("could not inventory recipe-db-recipes" in line for line in messages))

    def test_cache_inventory_refresh_protects_new_latest_and_its_children(self):
        api, registry = build_fixture()
        messages = []
        housekeeper = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        )
        housekeeper._record_package_inventory(api.packages)
        name = "recipe-db-recipes-cache"
        image_graph(registry, f"dhhyi/{name}", 803, 804, 805)
        registry.tags[(f"dhhyi/{name}", "latest")] = digest(803)
        api.versions[name] = [
            {**row, "metadata": {"container": {"tags": []}}}
            for row in api.versions[name]
        ] + [
            version(4004, 803, NOW, ["latest"]),
            version(4005, 804, NOW - timedelta(days=30)),
            version(4006, 805, NOW - timedelta(days=30)),
        ]

        housekeeper._clean_cache(housekeeper.packages[name])

        self.assertEqual(housekeeper.failures, [])
        self.assertIn((name, 4003), api.deleted)
        for identifier in (4002, 4004, 4005, 4006):
            self.assertNotIn((name, identifier), api.deleted)
        self.assertTrue(any("REFRESH package=" in message for message in messages))

    def test_cache_refresh_failure_or_persistent_mismatch_prevents_deletion(self):
        for unavailable in (False, True):
            with self.subTest(unavailable=unavailable):
                api, registry = build_fixture()
                housekeeper = HOUSEKEEPING.Housekeeper(
                    api, registry, "dhhyi", "recipe-db", now=NOW, output=lambda _: None
                )
                housekeeper._record_package_inventory(api.packages)
                name = "recipe-db-recipes-cache"
                registry.add_manifest(f"dhhyi/{name}", 803, {"manifests": []})
                registry.tags[(f"dhhyi/{name}", "latest")] = digest(803)
                if unavailable:
                    api.fail_versions.add(name)

                housekeeper._clean_cache(housekeeper.packages[name])

                self.assertEqual(api.deleted, [])

                self.assertEqual(len(housekeeper.failures), 1)

    def test_release_graph_reads_are_bounded_parallel_and_deduplicated(self):
        api, registry = build_fixture()
        api.releases = []
        api.versions["recipe-db-releases"] = api.versions["recipe-db-releases"][-2:]
        images = {}
        for index in range(7):
            root, _, _ = image_graph(
                registry, "dhhyi/recipe-db-recipes",
                10000 + index, 11000 + index, 12000 + index,
            )
            api.versions["recipe-db-recipes"].append(
                version(10000 + index, 10000 + index, NOW)
            )
            images[str(index)] = f"ghcr.io/dhhyi/recipe-db-recipes@{root}"
        images["duplicate"] = images["0"]
        for blob in (505, 506):
            registry.blobs[("dhhyi/recipe-db-releases", digest(blob))] = json.dumps({
                "schemaVersion": 2, "images": images, "migrations": [],
            }).encode()
        housekeeper = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=lambda _: None
        )
        housekeeper._record_package_inventory(api.packages)
        protect = housekeeper._protect_image_reference
        barrier = threading.Barrier(6, timeout=5)
        lock = threading.Lock()
        active = maximum = calls = 0

        def verify(*reference):
            nonlocal active, maximum, calls
            with lock:
                active += 1
                calls += 1
                current = calls
                maximum = max(maximum, active)
            try:
                if current <= 6:
                    barrier.wait()
                return protect(*reference)
            finally:
                with lock:
                    active -= 1

        with patch.object(housekeeper, "_protect_image_reference", side_effect=verify):
            housekeeper._protect_release_inventories(housekeeper.packages)

        self.assertEqual(housekeeper.failures, [])
        self.assertEqual(calls, 7)
        self.assertEqual(maximum, 6)
        self.assertEqual(len(housekeeper.protected["recipe-db-recipes"]), 21)

    def test_malformed_package_inventory_prevents_all_deletion(self):
        api, registry = build_fixture()
        api.packages.append({"repository": {"full_name": "dhhyi/recipe-db"}})
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 1)
        self.assertEqual(api.deleted, [])
        self.assertTrue(
            any("without a package name" in line for line in messages)
        )

    def test_retained_manifest_graph_includes_all_architecture_descriptors(self):
        registry = FakeRegistry()
        root, amd, arm = image_graph(
            registry, "dhhyi/recipe-db-recipes", 100, 101, 102
        )
        graph = HOUSEKEEPING.collect_manifest_graph(
            registry, "dhhyi/recipe-db-recipes", root, require_multiarch=True
        )
        self.assertEqual(graph, {root, amd, arm})

    def test_protected_multiarch_reference_missing_one_architecture_fails_closed(self):
        registry = FakeRegistry()
        root = registry.add_manifest(
            "dhhyi/recipe-db-recipes",
            100,
            {
                "manifests": [
                    {
                        "digest": digest(101),
                        "platform": {"os": "linux", "architecture": "amd64"},
                    }
                ]
            },
        )
        registry.add_manifest("dhhyi/recipe-db-recipes", 101, {"manifests": []})
        with self.assertRaisesRegex(HOUSEKEEPING.HousekeepingError, "both linux"):
            HOUSEKEEPING.collect_manifest_graph(
                registry, "dhhyi/recipe-db-recipes", root, require_multiarch=True
            )

    def test_github_rate_limits_are_fatal_and_report_retry_guidance(self):
        cases = [
            (429, {}, "Too many requests", ""),
            (403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1797336000"},
             "Forbidden", "x-ratelimit-reset=1797336000"),
            (403, {"Retry-After": "60"}, "Forbidden", "retry-after=60"),
            (403, {}, "API rate limit exceeded for installation.", ""),
            (403, {}, "You have exceeded a secondary rate limit.", ""),
        ]
        for status, headers, message, guidance in cases:
            with self.subTest(status=status, headers=headers, message=message):
                error = HTTPError(
                    "https://api.github.com/test", status, "Forbidden", headers,
                    io.BytesIO(json.dumps({"message": message}).encode()),
                )
                with patch.object(HOUSEKEEPING, "urlopen", side_effect=error) as request, \
                        patch.object(HOUSEKEEPING.time, "sleep"):
                    with self.assertRaises(HOUSEKEEPING.GitHubRateLimitError) as raised:
                        HOUSEKEEPING.GitHubAPI("token").request(
                            "https://api.github.com/test"
                        )
                self.assertLessEqual(request.call_count, 2)
                self.assertIn(f"HTTP {status}", str(raised.exception))
                self.assertIn("aborting housekeeping", str(raised.exception))
                self.assertIn(guidance, str(raised.exception))

    def test_github_rate_limit_waits_honor_header_precedence_and_retry_same_request(self):
        cases = [
            (429, {"Retry-After": "60", "X-RateLimit-Remaining": "0",
                   "X-RateLimit-Reset": "1300"}, 60, "Retry-After=60"),
            (403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1100"},
             100.75, "X-RateLimit-Reset=1100"),
            (403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "900"},
             1, "X-RateLimit-Reset=900"),
        ]
        for status, headers, wait, guidance in cases:
            with self.subTest(headers=headers):
                error = HTTPError(
                    "https://api.github.com/test", status, "Forbidden", headers,
                    io.BytesIO(b'{"message":"API rate limit exceeded"}'),
                )
                response = io.BytesIO()
                response.status = 204
                response.headers = {}
                output = io.StringIO()
                with patch.object(HOUSEKEEPING.time, "monotonic", return_value=100), \
                        patch.object(HOUSEKEEPING.time, "time", return_value=1000.25), \
                        patch.object(HOUSEKEEPING.time, "sleep") as sleep, \
                        patch.object(HOUSEKEEPING, "urlopen",
                                     side_effect=[error, response]) as request, \
                        patch("sys.stdout", output):
                    result = HOUSEKEEPING.GitHubAPI("token").request(
                        "https://api.github.com/test", method="DELETE"
                    )
                self.assertEqual(result[0], 204)
                sleep.assert_called_once_with(wait)
                self.assertEqual(request.call_count, 2)
                for call in request.call_args_list:
                    self.assertEqual(call.args[0].full_url, "https://api.github.com/test")
                    self.assertEqual(call.args[0].method, "DELETE")
                self.assertIn(guidance, output.getvalue())
                self.assertIn(f"wait-seconds={wait:g}", output.getvalue())
                self.assertIn("detected", output.getvalue())

    def test_github_rate_limits_abort_without_unsafe_waits(self):
        cases = [
            ({}, "no wait/reset guidance"),
            ({"Retry-After": "invalid"}, "invalid Retry-After"),
            ({"Retry-After": "-1"}, "invalid Retry-After"),
            ({"X-RateLimit-Remaining": "0"}, "invalid X-RateLimit-Reset"),
            ({"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "invalid"},
             "invalid X-RateLimit-Reset"),
            ({"Retry-After": "40"}, "remaining job time budget"),
            ({"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1100"},
             "remaining job time budget"),
        ]
        for headers, reason in cases:
            with self.subTest(headers=headers):
                error = HTTPError(
                    "https://api.github.com/test", 403, "Forbidden", headers,
                    io.BytesIO(b'{"message":"You have exceeded a secondary rate limit."}'),
                )
                with patch.object(HOUSEKEEPING.time, "monotonic", return_value=100), \
                        patch.object(HOUSEKEEPING.time, "time", return_value=1000), \
                        patch.object(HOUSEKEEPING.time, "sleep") as sleep, \
                        patch.object(HOUSEKEEPING, "urlopen", side_effect=error) as request:
                    with self.assertRaisesRegex(HOUSEKEEPING.GitHubRateLimitError, reason):
                        HOUSEKEEPING.GitHubAPI("token", deadline=170).request(
                            "https://api.github.com/test"
                        )
                request.assert_called_once()
                sleep.assert_not_called()

    def test_github_repeated_rate_limit_aborts_after_one_retry(self):
        def limited():
            return HTTPError(
                "https://api.github.com/test", 429, "Too Many Requests",
                {"Retry-After": "60"}, io.BytesIO(b'{"message":"rate limit"}'),
            )

        with patch.object(HOUSEKEEPING.time, "sleep") as sleep, \
                patch.object(HOUSEKEEPING, "urlopen",
                             side_effect=[limited(), limited()]) as request, \
                patch("sys.stdout", io.StringIO()):
            with self.assertRaisesRegex(HOUSEKEEPING.GitHubRateLimitError,
                                        "retry budget exhausted"):
                HOUSEKEEPING.GitHubAPI("token").request("https://api.github.com/test")
        self.assertEqual(request.call_count, 2)
        sleep.assert_called_once_with(60)

    def test_default_api_budget_allows_long_runs_but_stops_before_four_hours(self):
        response = io.BytesIO()
        response.status = 204
        response.headers = {}
        with patch.object(HOUSEKEEPING.time, "monotonic",
                          side_effect=[100, 100 + 75 * 60, 100 + 235 * 60]), \
                patch.object(HOUSEKEEPING, "urlopen", return_value=response) as request:
            api = HOUSEKEEPING.GitHubAPI("token")
            self.assertEqual(api.request("https://api.github.com/test", "DELETE")[0], 204)
            with self.assertRaisesRegex(HOUSEKEEPING.GitHubRateLimitError,
                                        "time budget exhausted"):
                api.request("https://api.github.com/test", "DELETE")
        request.assert_called_once()

    def test_inventory_wait_cannot_extend_the_shared_time_budget(self):
        api = HOUSEKEEPING.GitHubAPI(
            "workflow", inventory_token="inventory", deadline=170
        )
        error = HTTPError(
            "https://api.github.com/test", 429, "Too Many Requests",
            {"Retry-After": "40"}, io.BytesIO(b'{"message":"rate limit"}'),
        )
        with patch.object(HOUSEKEEPING.time, "monotonic", return_value=100), \
                patch.object(HOUSEKEEPING.time, "sleep") as sleep, \
                patch.object(HOUSEKEEPING, "urlopen", side_effect=error) as request:
            with self.assertRaisesRegex(HOUSEKEEPING.GitHubRateLimitError,
                                        "remaining job time budget"):
                api.list_packages("dhhyi")
        request.assert_called_once()
        sleep.assert_not_called()

    def test_github_rechecks_time_budget_after_sleeping(self):
        error = HTTPError(
            "https://api.github.com/test", 429, "Too Many Requests",
            {"Retry-After": "20"}, io.BytesIO(b'{"message":"rate limit"}'),
        )
        with patch.object(HOUSEKEEPING.time, "monotonic", side_effect=[100, 100, 145]), \
                patch.object(HOUSEKEEPING.time, "sleep") as sleep, \
                patch.object(HOUSEKEEPING, "urlopen", side_effect=error) as request, \
                patch("sys.stdout", io.StringIO()):
            with self.assertRaisesRegex(HOUSEKEEPING.GitHubRateLimitError,
                                        "time budget exhausted"):
                HOUSEKEEPING.GitHubAPI("token", deadline=170).request(
                    "https://api.github.com/test"
                )
        request.assert_called_once()
        sleep.assert_called_once_with(20)

    def test_github_permission_failure_is_not_a_rate_limit(self):
        error = HTTPError(
            "https://api.github.com/test", 403, "Forbidden",
            {"X-RateLimit-Remaining": "100"},
            io.BytesIO(b'{"message":"Resource not accessible by integration"}'),
        )
        with patch.object(HOUSEKEEPING, "urlopen", side_effect=error):
            with self.assertRaisesRegex(HOUSEKEEPING.HousekeepingError, "HTTP 403"):
                HOUSEKEEPING.GitHubAPI("token").request("https://api.github.com/test")

    def test_parse_next_link_follows_every_version_page(self):
        api = HOUSEKEEPING.GitHubAPI("token", "https://api.example.test")
        responses = [
            (
                200,
                [{"id": 1}],
                {"Link": '<https://api.example.test/page=2>; rel="next"'},
            ),
            (200, [{"id": 2}], {}),
        ]
        requested = []

        def fake_request(url, method="GET"):
            requested.append(url)
            return responses.pop(0)

        api.request = fake_request
        result = api.pages("first-page")
        self.assertEqual([item["id"] for item in result], [1, 2])
        self.assertEqual(len(requested), 2)

    def test_inventory_uses_separate_token_for_every_page(self):
        api = HOUSEKEEPING.GitHubAPI(
            "workflow-token", "https://api.example.test", inventory_token="inventory-token"
        )
        requests = []

        def fake_request(client, url, method="GET"):
            requests.append((client.token, url, method))
            if len(requests) == 1:
                return 200, [{"id": 1}], {
                    "Link": '<https://api.example.test/page=2>; rel="next"'
                }
            if len(requests) == 2:
                return 200, [{"id": 2}], {}
            if method == "GET":
                return 200, [], {}
            return 204, None, {}

        with patch.object(HOUSEKEEPING.GitHubAPI, "request", fake_request):
            self.assertEqual(len(api.list_packages("dhhyi")), 2)
            api.list_versions("dhhyi", "recipe-db-recipes")
            api.delete_version("dhhyi", "recipe-db-recipes", 123)

        self.assertEqual([request[0] for request in requests], [
            "inventory-token", "inventory-token", "workflow-token", "workflow-token"
        ])
        self.assertEqual(requests[3][2], "DELETE")

    def test_inventory_without_token_fails_closed(self):
        api = HOUSEKEEPING.GitHubAPI("workflow-token")
        with self.assertRaisesRegex(HOUSEKEEPING.HousekeepingError, "GHCR_INVENTORY_TOKEN"):
            api.list_packages("dhhyi")

    def test_registry_reuses_bearer_token_and_refreshes_after_expiry(self):
        registry = HOUSEKEEPING.Registry()
        challenge = 'Bearer realm="https://ghcr.io/token",scope="repository:dhhyi/test:pull"'

        def response(body):
            result = io.BytesIO(body)
            result.headers = {}
            return result

        def unauthorized():
            return HTTPError(
                "https://ghcr.io/v2/dhhyi/test/manifests/latest", 401, "unauthorized",
                {"WWW-Authenticate": challenge}, io.BytesIO(),
            )

        with patch.object(HOUSEKEEPING, "urlopen", side_effect=[
            unauthorized(), response(b'{"token":"first"}'), response(b"one"),
            response(b"two"), unauthorized(), response(b'{"token":"second"}'),
            response(b"three"),
        ]) as opened:
            for reference in ("one", "two", "three"):
                body, _ = registry._request(
                    f"https://ghcr.io/v2/dhhyi/test/manifests/{reference}", "dhhyi/test"
                )
                self.assertEqual(body.decode(), reference)

        requests = [call.args[0] for call in opened.call_args_list]
        self.assertEqual(requests[3].get_header("Authorization"), "Bearer first")
        self.assertEqual(requests[6].get_header("Authorization"), "Bearer second")

    def test_registry_retries_body_timeout_and_transient_http_error(self):
        broken = io.BytesIO()
        broken.headers = {}
        recovered = io.BytesIO(b"ok")
        recovered.headers = {}
        with patch.object(broken, "read", side_effect=TimeoutError("body timed out")), \
                patch.object(HOUSEKEEPING, "urlopen", side_effect=[
            broken,
            HTTPError("https://ghcr.io/test", 503, "unavailable", {}, io.BytesIO()),
            recovered,
        ]) as opened, patch.object(HOUSEKEEPING.time, "sleep") as sleep:
            body, _ = HOUSEKEEPING.Registry()._request("https://ghcr.io/test", "test")

        self.assertEqual(body, b"ok")
        self.assertEqual(opened.call_count, 3)
        self.assertEqual(sleep.call_count, 2)

    def test_registry_stops_after_bounded_retries_and_does_not_retry_not_found(self):
        for status, attempts in ((503, 3), (404, 1)):
            with self.subTest(status=status):
                errors = [
                    HTTPError("https://ghcr.io/test", status, "failure", {}, io.BytesIO())
                    for _ in range(attempts)
                ]
                with patch.object(HOUSEKEEPING, "urlopen", side_effect=errors) as opened, \
                        patch.object(HOUSEKEEPING.time, "sleep"):
                    with self.assertRaisesRegex(HOUSEKEEPING.HousekeepingError, f"HTTP {status}"):
                        HOUSEKEEPING.Registry()._request("https://ghcr.io/test", "test")
                self.assertEqual(opened.call_count, attempts)

    def test_package_version_digest_is_kept_even_without_tags(self):
        result = HOUSEKEEPING.parse_versions(
            [version(1, 123, NOW - timedelta(days=1), tags=())]
        )
        self.assertEqual(result[0].digest, digest(123))
        self.assertEqual(result[0].tags, ())

    def test_registry_manifest_errors_are_explicit(self):
        api, registry = build_fixture()
        api.fail_releases = True
        messages = []
        result = HOUSEKEEPING.Housekeeper(
            api, registry, "dhhyi", "recipe-db", now=NOW, output=messages.append
        ).run()

        self.assertEqual(result, 1)
        self.assertFalse(any(item[0] != "recipe-db-recipes-cache" for item in api.deleted))
        self.assertTrue(any("release API denied" in line for line in messages))
        self.assertIn(("recipe-db-recipes-cache", 4003), api.deleted)


if __name__ == "__main__":
    unittest.main()
