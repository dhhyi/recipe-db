import os
import sqlite3
import sys
import unittest
from contextlib import closing
from pathlib import Path
from unittest import mock

import migrate as migration
from migrate import migrate


SCHEMA = """CREATE TABLE Ratings (
    key varchar(100) NOT NULL,
    userId varchar(500) NOT NULL,
    value int NOT NULL,
    CONSTRAINT pk PRIMARY KEY (key, userId)
)"""


def create_v1_data(data_directory, rows=()):
    data_directory = Path(data_directory)
    data_directory.mkdir(parents=True, exist_ok=True)
    (data_directory / "storage-version").write_bytes(b"1\n")
    with closing(sqlite3.connect(data_directory / "db.sqlite")) as connection, connection:
        connection.execute(SCHEMA)
        if rows:
            connection.executemany("INSERT INTO Ratings VALUES (?, ?, ?)", rows)


def fixture_rows():
    return [
        ("soup/🥣", "alice", 4),
        ("soup/🥣", "雪\n\t\x00", 5),
        ("odd=%", "", 1),
        ("odd=%", "a\x01user", 2),
        ("odd=%", "bob", 5),
        ("", "empty-key", 3),
        ("control\n/\x00", "\t", 5),
    ]


def expected_rating_files():
    return {
        "736f75702ff09fa5a3.rating": (
            "2\n4.5\n4\t616c696365\n5\te99baa0a0900\n"
        ),
        "6f64643d25.rating": (
            "3\n2.5\n1\t\n2\t610175736572\n5\t626f62\n"
        ),
        ".rating": "1\n3\n3\t656d7074792d6b6579\n",
        "636f6e74726f6c0a2f00.rating": "1\n5\n5\t09\n",
    }


def verify_v2_data(data_directory):
    data_directory = Path(data_directory)
    expected = expected_rating_files()
    if (data_directory / "storage-version").read_bytes() != b"2\n":
        raise AssertionError("migration did not publish version 2")
    if (data_directory / "db.sqlite").exists():
        raise AssertionError("legacy database remains at the root")
    if not (data_directory / "db.sqlite.v1").is_file():
        raise AssertionError("legacy database backup is missing")
    for filename, contents in expected.items():
        path = data_directory / filename
        if path.read_bytes() != contents.encode("ascii"):
            raise AssertionError(f"incorrect migration output in {filename}")
    actual_rating_files = {
        path.name for path in data_directory.glob("*.rating")
    } | ({".rating"} if (data_directory / ".rating").exists() else set())
    if actual_rating_files != set(expected):
        raise AssertionError(f"unexpected rating files: {actual_rating_files}")


class RatingsMigrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.test_root = Path(os.environ["TEST_ROOT"])
        cls.test_root.mkdir(parents=True, exist_ok=True)

    def setUp(self):
        self.data_directory = self.test_root / self._testMethodName
        self.data_directory.mkdir()
        self.addCleanup(self._remove_data_directory)

    def _remove_data_directory(self):
        for path in self.data_directory.iterdir():
            path.unlink()
        self.data_directory.rmdir()

    def test_migrates_votes_and_preserves_legacy_database(self):
        create_v1_data(self.data_directory, fixture_rows())
        database_path = self.data_directory / "db.sqlite"
        original_database = database_path.read_bytes()

        migrate(self.data_directory)

        verify_v2_data(self.data_directory)
        self.assertFalse(database_path.exists())
        self.assertEqual(
            (self.data_directory / "db.sqlite.v1").read_bytes(), original_database
        )

    def test_empty_database_publishes_version_without_rating_files(self):
        create_v1_data(self.data_directory)
        unrelated = self.data_directory / "shared-file"
        unrelated.write_bytes(b"preserve")

        migrate(self.data_directory)

        self.assertEqual(
            (self.data_directory / "storage-version").read_bytes(), b"2\n"
        )
        self.assertEqual(list(self.data_directory.glob("*.rating")), [])
        self.assertFalse((self.data_directory / ".rating").exists())
        self.assertEqual(unrelated.read_bytes(), b"preserve")
        self.assertFalse((self.data_directory / "db.sqlite").exists())
        self.assertTrue((self.data_directory / "db.sqlite.v1").is_file())

    def test_stores_nearest_half_averages_with_upward_ties(self):
        cases = [
            ("down", [2, 3, 3], "2.5"),
            ("up", [2, 2, 3], "2.5"),
            ("lower-tie", [1, 1, 1, 2], "1.5"),
            ("upper-tie", [1, 1, 2, 3], "2"),
        ]
        rows = [(recipe, str(user), vote)
                for recipe, votes, _ in cases for user, vote in enumerate(votes)]
        create_v1_data(self.data_directory, rows)

        migrate(self.data_directory)

        for recipe, votes, expected in cases:
            with self.subTest(recipe=recipe):
                record = self.data_directory / f"{recipe.encode().hex()}.rating"
                self.assertEqual(record.read_text().splitlines()[:2],
                                 [str(len(votes)), expected])

    def test_rejects_wrong_version_without_changing_source(self):
        create_v1_data(self.data_directory, fixture_rows())
        marker = self.data_directory / "storage-version"
        marker.write_bytes(b"3\n")
        database = (self.data_directory / "db.sqlite").read_bytes()

        with self.assertRaisesRegex(RuntimeError, "expected storage version 1"):
            migrate(self.data_directory)

        self.assertEqual(marker.read_bytes(), b"3\n")
        self.assertEqual((self.data_directory / "db.sqlite").read_bytes(), database)
        self.assertEqual(list(self.data_directory.glob("*.rating")), [])

    def test_rejects_missing_or_incompatible_table_without_changes(self):
        (self.data_directory / "storage-version").write_bytes(b"1\n")
        database_path = self.data_directory / "db.sqlite"
        with closing(sqlite3.connect(database_path)) as connection, connection:
            connection.execute("CREATE TABLE unrelated (value TEXT)")
            connection.execute("INSERT INTO unrelated VALUES ('preserve')")
        original_database = database_path.read_bytes()

        with self.assertRaisesRegex(RuntimeError, "unexpected ratings database tables"):
            migrate(self.data_directory)

        self.assertEqual(database_path.read_bytes(), original_database)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")

    def test_rejects_wrong_primary_key_without_changes(self):
        (self.data_directory / "storage-version").write_bytes(b"1\n")
        database_path = self.data_directory / "db.sqlite"
        with closing(sqlite3.connect(database_path)) as connection, connection:
            connection.execute(
                "CREATE TABLE Ratings (key TEXT, userId TEXT, value INTEGER)"
            )
            connection.execute(
                "INSERT INTO Ratings VALUES ('preserve', 'user', 5)"
            )
        original_database = database_path.read_bytes()

        with self.assertRaisesRegex(RuntimeError, "unexpected Ratings table schema"):
            migrate(self.data_directory)

        self.assertEqual(database_path.read_bytes(), original_database)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")

    def test_rejects_invalid_vote_without_changing_source(self):
        create_v1_data(self.data_directory, [("recipe", "user", 6)])
        database_path = self.data_directory / "db.sqlite"
        original_database = database_path.read_bytes()

        with self.assertRaisesRegex(RuntimeError, "integer from 1 to 5"):
            migrate(self.data_directory)

        self.assertEqual(database_path.read_bytes(), original_database)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")

    def test_rejects_invalid_utf8_identifier_without_changing_source(self):
        create_v1_data(self.data_directory)
        database_path = self.data_directory / "db.sqlite"
        with closing(sqlite3.connect(database_path)) as connection, connection:
            connection.execute(
                "INSERT INTO Ratings VALUES (CAST(x'80' AS TEXT), 'user', 5)"
            )
        original_database = database_path.read_bytes()

        with self.assertRaisesRegex(RuntimeError, "invalid UTF-8 text"):
            migrate(self.data_directory)

        self.assertEqual(database_path.read_bytes(), original_database)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")

    def test_refuses_existing_target_without_overwriting_it(self):
        create_v1_data(self.data_directory, fixture_rows())
        target = self.data_directory / "736f75702ff09fa5a3.rating"
        target.write_bytes(b"preexisting")
        database = (self.data_directory / "db.sqlite").read_bytes()

        with self.assertRaisesRegex(RuntimeError, "ratings output already exists"):
            migrate(self.data_directory)

        self.assertEqual(target.read_bytes(), b"preexisting")
        self.assertEqual((self.data_directory / "db.sqlite").read_bytes(), database)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")
        self.assertFalse((self.data_directory / "6f64643d25.rating").exists())

    def test_refuses_existing_legacy_database_backup(self):
        create_v1_data(self.data_directory, fixture_rows())
        database = self.data_directory / "db.sqlite"
        original_database = database.read_bytes()
        backup = self.data_directory / "db.sqlite.v1"
        backup.write_bytes(b"existing backup")

        with self.assertRaisesRegex(RuntimeError, "legacy database backup already exists"):
            migrate(self.data_directory)

        self.assertEqual(database.read_bytes(), original_database)
        self.assertEqual(backup.read_bytes(), b"existing backup")
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")
        self.assertEqual(list(self.data_directory.glob("*.rating")), [])
        self.assertFalse((self.data_directory / ".rating").exists())

    def test_refuses_unrelated_rating_file_instead_of_mixing_storage(self):
        create_v1_data(self.data_directory)
        target = self.data_directory / "7374726179.rating"
        target.write_bytes(b"1\n5\n5\t75736572\n")
        original = {path.name: path.read_bytes() for path in self.data_directory.iterdir()}

        with self.assertRaisesRegex(RuntimeError, "ratings output already exists"):
            migrate(self.data_directory)

        self.assertEqual(
            {path.name: path.read_bytes() for path in self.data_directory.iterdir()}, original
        )

    def test_rejects_unrepresentable_filename_before_publishing(self):
        create_v1_data(self.data_directory, [("x" * 128, "user", 5)])
        database = (self.data_directory / "db.sqlite").read_bytes()

        with self.assertRaisesRegex(RuntimeError, "encoded filename is too long"):
            migrate(self.data_directory)

        self.assertEqual((self.data_directory / "db.sqlite").read_bytes(), database)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")
        self.assertEqual(list(self.data_directory.glob("*.rating")), [])

    def test_marker_failure_preserves_outputs_and_renamed_source_evidence(self):
        create_v1_data(self.data_directory, fixture_rows())
        database = self.data_directory / "db.sqlite"
        original_database = database.read_bytes()
        with mock.patch.object(
            migration,
            "_publish_version",
            side_effect=RuntimeError("injected marker publication failure"),
        ):
            with self.assertRaisesRegex(
                RuntimeError, "injected marker publication failure"
            ):
                migrate(self.data_directory)

        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")
        self.assertFalse(database.exists())
        self.assertEqual(
            (self.data_directory / "db.sqlite.v1").read_bytes(), original_database
        )
        expected = {
            filename: contents.encode("ascii")
            for filename, contents in expected_rating_files().items()
        }
        actual = {
            path.name: path.read_bytes()
            for path in self.data_directory.iterdir()
            if path.name.endswith(".rating")
        }
        self.assertEqual(actual, expected)

        with self.assertRaisesRegex(RuntimeError, "legacy database backup already exists"):
            migrate(self.data_directory)
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")
        self.assertEqual(
            (self.data_directory / "db.sqlite.v1").read_bytes(), original_database
        )
        self.assertEqual(
            {path.name: path.read_bytes() for path in self.data_directory.iterdir()
             if path.name.endswith(".rating")},
            expected,
        )

    def test_rename_failure_keeps_original_and_cleans_outputs(self):
        create_v1_data(self.data_directory, fixture_rows())
        database = self.data_directory / "db.sqlite"
        original_database = database.read_bytes()
        with mock.patch.object(
            migration.os, "rename", side_effect=OSError("injected rename failure")
        ):
            with self.assertRaisesRegex(OSError, "injected rename failure"):
                migrate(self.data_directory)

        self.assertEqual(database.read_bytes(), original_database)
        self.assertFalse((self.data_directory / "db.sqlite.v1").exists())
        self.assertEqual((self.data_directory / "storage-version").read_bytes(), b"1\n")
        self.assertEqual(
            [
                path.name
                for path in self.data_directory.iterdir()
                if path.name.endswith(".rating")
            ],
            [],
        )


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--create-fixture":
        create_v1_data(sys.argv[2], fixture_rows())
    elif len(sys.argv) == 3 and sys.argv[1] == "--verify":
        verify_v2_data(sys.argv[2])
    else:
        unittest.main(verbosity=2)
