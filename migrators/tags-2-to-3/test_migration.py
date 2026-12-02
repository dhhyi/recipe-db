import contextlib
import importlib.util
import io
import os
import shutil
import sqlite3
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

import migrate as migration


EXPECTED_CATEGORIES = [
    ("cuisine", "Küche", "#93c5fd", 0),
    ("dietary-style", "Ernährungsweise", "#86efac", 1),
    ("course", "Gang", "#d8b4fe", 2),
    ("other", "Sonstiges", "#9ca3af", 3),
]


def create_v2_data(directory):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "storage-version").write_text("2\n", encoding="ascii")
    connection = sqlite3.connect(directory / "tags.sqlite")
    connection.executescript(
        """
        CREATE TABLE tags (
          id TEXT PRIMARY KEY NOT NULL,
          category TEXT NOT NULL CHECK (
            category IN ('cuisine', 'dietary-style', 'course', 'other')
          ),
          name TEXT NOT NULL
        );
        CREATE TABLE assignments (
          recipe_id TEXT NOT NULL,
          tag_id TEXT NOT NULL REFERENCES tags(id),
          PRIMARY KEY (recipe_id, tag_id)
        ) WITHOUT ROWID;
        INSERT INTO tags VALUES ('cuisine-thai', 'cuisine', 'Thai');
        INSERT INTO tags VALUES ('dietary-style-vegan', 'dietary-style', 'Vegan');
        INSERT INTO tags VALUES ('course-soup', 'course', 'Soup');
        INSERT INTO tags VALUES ('other-general', 'other', 'General');
        INSERT INTO assignments VALUES ('recipe/one', 'cuisine-thai');
        INSERT INTO assignments VALUES ('recipe/one', 'other-general');
        INSERT INTO assignments VALUES ('recipe/two', 'course-soup');
        """
    )
    connection.close()


def verify_v3_data(directory):
    directory = Path(directory)
    assert (directory / "storage-version").read_text(encoding="ascii") == "3\n"
    connection = sqlite3.connect(directory / "tags.sqlite")
    connection.execute("PRAGMA foreign_keys = ON")
    assert connection.execute(
        "SELECT id, name, color, position FROM categories ORDER BY position, id"
    ).fetchall() == EXPECTED_CATEGORIES
    assert connection.execute("SELECT id, category, name FROM tags ORDER BY id").fetchall() == [
        ("course-soup", "course", "Soup"),
        ("cuisine-thai", "cuisine", "Thai"),
        ("dietary-style-vegan", "dietary-style", "Vegan"),
        ("other-general", "other", "General"),
    ]
    assert connection.execute(
        "SELECT recipe_id, tag_id FROM assignments ORDER BY recipe_id, tag_id"
    ).fetchall() == [
        ("recipe/one", "cuisine-thai"),
        ("recipe/one", "other-general"),
        ("recipe/two", "course-soup"),
    ]
    assert connection.execute("PRAGMA foreign_key_check").fetchall() == []
    connection.close()


class TagsMigrationTest(unittest.TestCase):
    def setUp(self):
        workspace = Path(__file__).resolve().parents[2] / ".generated"
        workspace.mkdir(exist_ok=True)
        self.directory = workspace / f"tags-2-to-3-test-{os.getpid()}-{self._testMethodName}"
        self.directory.mkdir()
        self.addCleanup(shutil.rmtree, self.directory)
        create_v2_data(self.directory)

    def test_preserves_data_and_supports_new_categories(self):
        migration.migrate(self.directory)
        verify_v3_data(self.directory)
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        connection.execute("PRAGMA foreign_keys = ON")
        connection.execute("INSERT INTO categories (id, name, color) VALUES ('z', 'Z', '#123456')")
        connection.execute("INSERT INTO categories (id, name, color) VALUES ('a', 'A', '#abcdef')")
        connection.execute("INSERT INTO tags VALUES ('a-new', 'a', 'New')")
        self.assertEqual(
            connection.execute("SELECT id FROM categories ORDER BY position, id").fetchall(),
            [(category[0],) for category in EXPECTED_CATEGORIES] + [("a",), ("z",)],
        )
        with self.assertRaises(sqlite3.IntegrityError):
            connection.execute("INSERT INTO tags VALUES ('bad', 'missing', 'Bad')")
        for color in ("#abcdex", "#12345", "1234567", "#123456\0bad"):
            with self.assertRaises(sqlite3.IntegrityError):
                connection.execute(
                    "INSERT INTO categories (id, name, color) VALUES (?, 'bad', ?)",
                    ("invalid-color", color),
                )
        connection.close()

    def test_category_ids_are_bounded_ascii_slugs(self):
        migration.migrate(self.directory)
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        for category in ("a", "0", "new-category-2", "x" * 64, "a-" + "b" * 62):
            with self.subTest(valid_category=category):
                connection.execute(
                    "INSERT INTO categories (id, name, color) VALUES (?, 'Extra', '#123456')",
                    (category,),
                )
                connection.execute(
                    "INSERT INTO tags VALUES (?, ?, 'Soup')",
                    (category + "-soup", category),
                )
        for category in (
            "", "a category`with spaces", "x" * 65, "x" * 2100,
            "-leading", "trailing-", "two--parts", "Upper", "a_b", "a/b", "a%b",
            "é", "a\0", "a\0b", "a\nb",
        ):
            with self.subTest(invalid_category=category):
                with self.assertRaises(sqlite3.IntegrityError):
                    connection.execute(
                        "INSERT INTO categories (id, name, color) VALUES (?, 'Extra', '#123456')",
                        (category,),
                    )
        connection.close()

    def test_target_schema_requires_category_id_constraint(self):
        original = migration._validate_database

        def remove_constraint(connection, target=False):
            if target:
                connection.execute("PRAGMA writable_schema = ON")
                connection.execute(
                    "UPDATE sqlite_master SET sql = replace(sql, ?, '') WHERE name = 'categories'",
                    (f" CHECK ({migration.CATEGORY_ID_CHECK})",),
                )
                connection.execute("PRAGMA writable_schema = OFF")
                with self.assertRaisesRegex(RuntimeError, "unexpected category ID constraint"):
                    migration._check_schema(connection, target=True)
            return original(connection, target)

        with patch.object(migration, "_validate_database", side_effect=remove_constraint):
            self.assert_rejected_unchanged()

    def assert_rejected_unchanged(self):
        database = self.directory / "tags.sqlite"
        marker = self.directory / "storage-version"
        before = database.read_bytes()
        with self.assertRaises((RuntimeError, sqlite3.Error)):
            migration.migrate(self.directory)
        self.assertEqual(database.read_bytes(), before)
        self.assertEqual(marker.read_text(encoding="ascii"), "2\n")

    def test_invalid_category_rejected(self):
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        connection.execute("PRAGMA ignore_check_constraints = ON")
        connection.execute("INSERT INTO tags VALUES ('bad', 'unknown', 'Invalid')")
        connection.commit()
        connection.close()
        self.assert_rejected_unchanged()

    def test_invalid_tag_names_rejected_without_changes(self):
        for name in (
            "!!!", "   ", "a\0b", "\u001cA", "A" * 101, "Soup Ж",
            " Soup ", "Cafe\u0301",
        ):
            with self.subTest(name=name):
                connection = sqlite3.connect(self.directory / "tags.sqlite")
                connection.execute("UPDATE tags SET name = ? WHERE id = 'course-soup'", (name,))
                connection.commit()
                connection.close()
                self.assert_rejected_unchanged()

    def test_valid_legacy_names_are_preserved_verbatim(self):
        rows = [
            ("course-soup", "course-cafe", "Café"),
            ("cuisine-thai", "cuisine-strasse", "Straße"),
            ("dietary-style-vegan", "dietary-style-soup", "🍲 Soup"),
            ("other-general", "other-" + "a" * 99, "A" * 99 + "\u1c89"),
        ]
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        for old_id, new_id, name in rows:
            connection.execute("UPDATE tags SET id = ?, name = ? WHERE id = ?", (new_id, name, old_id))
            connection.execute("UPDATE assignments SET tag_id = ? WHERE tag_id = ?", (new_id, old_id))
        connection.commit()
        connection.close()
        migration.migrate(self.directory)
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        self.assertEqual(
            connection.execute("SELECT id, name FROM tags ORDER BY id").fetchall(),
            [(new_id, name) for _, new_id, name in rows],
        )
        self.assertEqual(
            connection.execute("SELECT recipe_id, tag_id FROM assignments ORDER BY recipe_id, tag_id").fetchall(),
            [("recipe/one", "cuisine-strasse"), ("recipe/one", "other-" + "a" * 99), ("recipe/two", "course-cafe")],
        )
        connection.close()

    def test_mismatched_tag_id_rejected_without_changes(self):
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        connection.execute("UPDATE tags SET id = 'course-id' WHERE id = 'course-soup'")
        connection.execute("UPDATE assignments SET tag_id = 'course-id' WHERE tag_id = 'course-soup'")
        connection.commit()
        connection.close()
        self.assert_rejected_unchanged()

    def test_orphan_assignment_rejected(self):
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        connection.execute("INSERT INTO assignments VALUES ('recipe', 'missing')")
        connection.commit()
        connection.close()
        self.assert_rejected_unchanged()

    def test_unexpected_schema_rejected(self):
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        connection.execute("CREATE TABLE unexpected (id TEXT)")
        connection.commit()
        connection.close()
        self.assert_rejected_unchanged()

    def test_version_rejected(self):
        marker = self.directory / "storage-version"
        marker.write_text("1\n", encoding="ascii")
        before = (self.directory / "tags.sqlite").read_bytes()
        with self.assertRaises(RuntimeError):
            migration.migrate(self.directory)
        self.assertEqual((self.directory / "tags.sqlite").read_bytes(), before)
        self.assertEqual(marker.read_text(encoding="ascii"), "1\n")

    def test_target_validation_failure_rolls_back(self):
        original = migration._validate_database

        def fail_target(connection, target=False):
            if target:
                raise RuntimeError("simulated invalid target")
            return original(connection)

        with patch.object(migration, "_validate_database", side_effect=fail_target):
            self.assert_rejected_unchanged()

    def test_invalid_result_name_rolls_back(self):
        original = migration._validate_database

        def corrupt_target(connection, target=False):
            if target:
                connection.execute("UPDATE tags SET name = '!!!' WHERE id = 'course-soup'")
            return original(connection, target)

        with patch.object(migration, "_validate_database", side_effect=corrupt_target):
            self.assert_rejected_unchanged()

    def test_mismatched_result_id_rolls_back(self):
        original = migration._validate_database

        def corrupt_target(connection, target=False):
            if target:
                connection.execute("UPDATE tags SET id = 'course-id' WHERE id = 'course-soup'")
                connection.execute(
                    "UPDATE assignments SET tag_id = 'course-id' WHERE tag_id = 'course-soup'"
                )
            return original(connection, target)

        with patch.object(migration, "_validate_database", side_effect=corrupt_target):
            self.assert_rejected_unchanged()

    def test_mismatched_unicode_version_fails_closed(self):
        with patch.object(migration.unicodedata, "unidata_version", "16.0.0"):
            self.assert_rejected_unchanged()

    def test_publication_failure_is_reported_as_failure(self):
        output = io.StringIO()
        errors = io.StringIO()
        migration_impl = migration.migrate
        with patch.object(migration, "_publish_version", side_effect=OSError("publication failed")):
            with patch.object(migration, "migrate", side_effect=lambda: migration_impl(self.directory)):
                with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
                    self.assertEqual(migration.main(), 1)
        self.assertNotIn("storage migrated", output.getvalue())
        self.assertIn("publication failed", errors.getvalue())
        self.assertEqual((self.directory / "storage-version").read_text(), "2\n")
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        migration._validate_database(connection, target=True)
        connection.close()
        migration.migrate(self.directory)
        verify_v3_data(self.directory)

    def test_incomplete_target_is_not_published_on_retry(self):
        with patch.object(migration, "_publish_version", side_effect=OSError("publication failed")):
            with self.assertRaises(OSError):
                migration.migrate(self.directory)
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        connection.execute("DELETE FROM categories WHERE id = 'other'")
        connection.commit()
        connection.close()
        with self.assertRaises(RuntimeError):
            migration.migrate(self.directory)
        self.assertEqual((self.directory / "storage-version").read_text(), "2\n")

    def test_existing_v1_migrator_chains_into_v3(self):
        shutil.rmtree(self.directory)
        spec = importlib.util.spec_from_file_location(
            "legacy_test", Path(__file__).parent.parent / "tags-1-to-2" / "test_migration.py"
        )
        legacy_test = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(legacy_test)
        legacy_test.create_v1_data(self.directory)
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        for old_id, new_id in [("legacy-course", "course-soup"), ("legacy-cuisine", "cuisine-thai")]:
            connection.execute("UPDATE tags SET id = ? WHERE id = ?", (new_id, old_id))
            connection.execute("UPDATE assignments SET tag_id = ? WHERE tag_id = ?", (new_id, old_id))
        connection.commit()
        connection.close()
        spec = importlib.util.spec_from_file_location(
            "legacy_migrate", Path(__file__).parent.parent / "tags-1-to-2" / "migrate.py"
        )
        legacy = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(legacy)
        legacy.migrate(self.directory)
        migration.migrate(self.directory)
        connection = sqlite3.connect(self.directory / "tags.sqlite")
        self.assertEqual(
            connection.execute("SELECT id, category, name FROM tags ORDER BY id").fetchall(),
            [("course-soup", "course", "Soup"), ("cuisine-thai", "cuisine", "Thai")],
        )
        self.assertEqual(
            connection.execute(
                "SELECT recipe_id, tag_id FROM assignments ORDER BY recipe_id, tag_id"
            ).fetchall(),
            [
                ("recipe/one", "course-soup"),
                ("recipe/one", "cuisine-thai"),
                ("recipe/two", "course-soup"),
            ],
        )
        self.assertEqual((self.directory / "storage-version").read_text(), "3\n")
        connection.close()


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--create-fixture":
        create_v2_data(sys.argv[2])
    elif len(sys.argv) == 3 and sys.argv[1] == "--verify":
        verify_v3_data(sys.argv[2])
    else:
        unittest.main()
