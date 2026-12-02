import os
import sqlite3
import stat
import sys
import tempfile
import unicodedata
from pathlib import Path


VERSION_FILE = "storage-version"
DATABASE_FILE = "tags.sqlite"
SOURCE_VERSION = 2
TARGET_VERSION = 3
CATEGORIES = [
    ("cuisine", "Küche", "#93c5fd", 0),
    ("dietary-style", "Ernährungsweise", "#86efac", 1),
    ("course", "Gang", "#d8b4fe", 2),
    ("other", "Sonstiges", "#9ca3af", 3),
]
SOURCE_CATEGORIES = {category[0] for category in CATEGORIES}
COLOR_PATTERN = "#" + "[0-9a-fA-F]" * 6
CATEGORY_ID_CHECK = (
    "length(CAST(id AS BLOB)) BETWEEN 1 AND 64 "
    "AND id NOT GLOB '*[^a-z0-9-]*' "
    "AND id NOT GLOB '-*' AND id NOT GLOB '*-' "
    "AND instr(id, '--') = 0 AND instr(id, char(0)) = 0"
)
UNICODE_WHITE_SPACE = (
    "\u0009\u000a\u000b\u000c\u000d\u0020\u0085\u00a0\u1680"
    "\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a"
    "\u2028\u2029\u202f\u205f\u3000"
)


def _require_regular_file(path):
    try:
        mode = path.lstat().st_mode
    except OSError as error:
        raise RuntimeError(f"cannot inspect {path}: {error}") from error
    if not stat.S_ISREG(mode):
        raise RuntimeError(f"expected a regular file at {path}")


def _check_version(path, expected):
    _require_regular_file(path)
    try:
        contents = path.read_bytes()
    except OSError as error:
        raise RuntimeError(f"cannot read {path}: {error}") from error
    if contents != f"{expected}\n".encode():
        raise RuntimeError(f"expected storage version {expected} at {path}")


def _table_columns(connection, table):
    return [
        (row[1], row[2].upper(), row[3], row[5])
        for row in connection.execute(f"PRAGMA table_info({table})")
    ]


def _check_schema(connection, target):
    tables = {
        row[0]
        for row in connection.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
        )
    }
    if tables != ({"tags", "assignments", "categories"} if target else {"tags", "assignments"}):
        raise RuntimeError("unexpected tags database tables")
    if _table_columns(connection, "tags") != [
        ("id", "TEXT", 1, 1),
        ("category", "TEXT", 1, 0),
        ("name", "TEXT", 1, 0),
    ]:
        raise RuntimeError("unexpected tags table schema")
    if _table_columns(connection, "assignments") != [
        ("recipe_id", "TEXT", 1, 1),
        ("tag_id", "TEXT", 1, 2),
    ]:
        raise RuntimeError("unexpected assignments table schema")
    if _rows(connection, "PRAGMA foreign_key_list(assignments)") != [
        (0, 0, "tags", "tag_id", "id", "NO ACTION", "NO ACTION", "NONE")
    ]:
        raise RuntimeError("unexpected assignments foreign key")

    tags_sql = connection.execute(
        "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'tags'"
    ).fetchone()
    schema_sql = "".join(tags_sql[0].lower().split()) if tags_sql else ""
    if target:
        if _rows(connection, "PRAGMA foreign_key_list(tags)") != [
            (0, 0, "categories", "category", "id", "NO ACTION", "NO ACTION", "NONE")
        ]:
            raise RuntimeError("unexpected tag category foreign key")
        if _table_columns(connection, "categories") != [
            ("id", "TEXT", 1, 1),
            ("name", "TEXT", 1, 0),
            ("color", "TEXT", 1, 0),
            ("position", "INTEGER", 1, 0),
        ]:
            raise RuntimeError("unexpected categories table schema")
        columns = _rows(connection, "PRAGMA table_info(categories)")
        if columns[3][4] != "4":
            raise RuntimeError("unexpected category position default")
        category_sql = connection.execute(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'categories'"
        ).fetchone()
        normalized = "".join(category_sql[0].lower().split()) if category_sql else ""
        if "check(" + "".join(CATEGORY_ID_CHECK.lower().split()) + ")" not in normalized:
            raise RuntimeError("unexpected category ID constraint")
        if f"check(length(cast(colorasblob))=7andcolorglob'{COLOR_PATTERN.lower()}')" not in normalized:
            raise RuntimeError("unexpected category color constraint")
        if "check(categoryin(" in schema_sql:
            raise RuntimeError("obsolete tag category constraint")
    else:
        expected_categories = ",".join(f"'{category[0]}'" for category in CATEGORIES)
        if f"check(categoryin({expected_categories}))" not in schema_sql:
            raise RuntimeError("unexpected tag category constraint")
        if _rows(connection, "PRAGMA foreign_key_list(tags)"):
            raise RuntimeError("unexpected tag foreign key")


def _rows(connection, query):
    return connection.execute(query).fetchall()


def _identity_key(name):
    if not isinstance(name, str):
        return None
    display = unicodedata.normalize("NFC", name.strip(UNICODE_WHITE_SPACE))
    if display != name or not 1 <= len(display) <= 100 or any(
        unicodedata.category(character) == "Cc" for character in display
    ):
        return None
    folded = unicodedata.normalize(
        "NFKD", unicodedata.normalize("NFKD", display).casefold()
    )
    if any(
        ord(character) > 127 and unicodedata.category(character)[0] in ("L", "N")
        for character in folded
    ):
        return None
    key = "".join(
        character
        for character in folded
        if "a" <= character <= "z" or "0" <= character <= "9"
    )
    return key or None


def _validate_database(connection, target=False):
    if unicodedata.unidata_version != "15.0.0":
        raise RuntimeError("tags migration requires Unicode 15.0.0")
    _check_schema(connection, target)
    integrity = _rows(connection, "PRAGMA integrity_check")
    if integrity != [("ok",)]:
        raise RuntimeError("tags database integrity check failed")
    if _rows(connection, "PRAGMA foreign_key_check"):
        raise RuntimeError("tags database foreign key check failed")

    tags = _rows(connection, "SELECT id, category, name FROM tags ORDER BY id")
    for tag_id, category, name in tags:
        key = _identity_key(name)
        if (
            not isinstance(tag_id, str)
            or category not in SOURCE_CATEGORIES
            or key is None
            or tag_id != f"{category}-{key}"
        ):
            raise RuntimeError("invalid tag data")
    assignments = _rows(
        connection,
        "SELECT recipe_id, tag_id FROM assignments ORDER BY recipe_id, tag_id",
    )
    tag_ids = {tag_id for tag_id, _, _ in tags}
    if any(
        not isinstance(recipe_id, str)
        or not recipe_id
        or not isinstance(tag_id, str)
        or tag_id not in tag_ids
        for recipe_id, tag_id in assignments
    ):
        raise RuntimeError("invalid recipe tag assignment")
    if target:
        categories = _rows(
            connection, "SELECT id, name, color, position FROM categories ORDER BY position, id"
        )
        if categories != CATEGORIES:
            raise RuntimeError("unexpected migrated categories")
    return tags, assignments


def _publish_version(path):
    _check_version(path, SOURCE_VERSION)
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=".storage-version-", dir=path.parent
    )
    temporary = Path(temporary_name)
    try:
        with os.fdopen(descriptor, "wb") as file:
            file.write(f"{TARGET_VERSION}\n".encode())
            file.flush()
            os.fsync(file.fileno())
        os.replace(temporary, path)
        directory_descriptor = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory_descriptor)
        finally:
            os.close(directory_descriptor)
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def migrate(data_directory=Path("/data")):
    data_directory = Path(data_directory)
    version_path = data_directory / VERSION_FILE
    database_path = data_directory / DATABASE_FILE
    _check_version(version_path, SOURCE_VERSION)
    _require_regular_file(database_path)

    connection = sqlite3.connect(
        database_path.resolve().as_uri() + "?mode=rw",
        uri=True,
        isolation_level=None,
    )
    try:
        connection.execute("PRAGMA foreign_keys = OFF")
        connection.execute("BEGIN IMMEDIATE")
        if connection.execute(
            "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'categories'"
        ).fetchone():
            _validate_database(connection, target=True)
            connection.execute("COMMIT")
            _publish_version(version_path)
            return
        previous_tags, previous_assignments = _validate_database(connection)
        connection.execute(
            "CREATE TABLE categories ("
            f"id TEXT PRIMARY KEY NOT NULL CHECK ({CATEGORY_ID_CHECK}),"
            "name TEXT NOT NULL,"
            "color TEXT NOT NULL CHECK "
            f"(length(CAST(color AS BLOB)) = 7 AND color GLOB '{COLOR_PATTERN}'),"
            "position INTEGER NOT NULL DEFAULT 4)"
        )
        connection.executemany(
            "INSERT INTO categories (id, name, color, position) VALUES (?, ?, ?, ?)",
            CATEGORIES,
        )
        connection.execute(
            "CREATE TABLE tags_v3 ("
            "id TEXT PRIMARY KEY NOT NULL,"
            "category TEXT NOT NULL REFERENCES categories(id),"
            "name TEXT NOT NULL)"
        )
        connection.executemany(
            "INSERT INTO tags_v3 (id, category, name) VALUES (?, ?, ?)",
            previous_tags,
        )
        connection.execute("DROP TABLE tags")
        connection.execute("ALTER TABLE tags_v3 RENAME TO tags")
        current_tags, current_assignments = _validate_database(connection, target=True)
        if current_tags != previous_tags or current_assignments != previous_assignments:
            raise RuntimeError("tag migration changed existing tags or assignments")
        connection.execute("COMMIT")
    except BaseException:
        if connection.in_transaction:
            connection.execute("ROLLBACK")
        raise
    finally:
        connection.close()

    _publish_version(version_path)


def main():
    try:
        migrate()
    except (OSError, RuntimeError, sqlite3.Error) as error:
        print(f"tags 2-to-3 migration failed: {error}", file=sys.stderr)
        return 1
    print("tags storage migrated from version 2 to 3")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
