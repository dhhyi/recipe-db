import math
import os
import sqlite3
import stat
import sys
import tempfile
from pathlib import Path


VERSION_FILE = "storage-version"
DATABASE_FILE = "db.sqlite"
LEGACY_DATABASE_FILE = "db.sqlite.v1"
SOURCE_VERSION = 1
TARGET_VERSION = 2
RATING_COLUMNS = [("key", 1), ("userId", 2), ("value", 0)]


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


def _directory_fsync(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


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
        _directory_fsync(path.parent)
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def _read_source_rows(database_path):
    uri = database_path.resolve().as_uri() + "?mode=ro"
    connection = sqlite3.connect(uri, uri=True, isolation_level=None)
    try:
        connection.execute("BEGIN")
        tables = {
            row[0]
            for row in connection.execute(
                "SELECT name FROM sqlite_master "
                "WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"
            )
        }
        if tables != {"Ratings"}:
            raise RuntimeError("unexpected ratings database tables")

        columns = [
            (row[1], row[5])
            for row in connection.execute("PRAGMA table_info(Ratings)")
        ]
        if columns != RATING_COLUMNS:
            raise RuntimeError("unexpected Ratings table schema")

        if connection.execute("PRAGMA integrity_check").fetchall() != [("ok",)]:
            raise RuntimeError("ratings database integrity check failed")

        rows = connection.execute(
            "SELECT typeof(key), CAST(key AS BLOB), "
            "typeof(userId), CAST(userId AS BLOB), typeof(value), "
            "CASE WHEN typeof(value) = 'integer' THEN value ELSE NULL END "
            "FROM Ratings ORDER BY key COLLATE BINARY, userId COLLATE BINARY"
        ).fetchall()
        validated = []
        for recipe_type, recipe_bytes, user_type, user_bytes, value_type, value in rows:
            if recipe_type != "text" or user_type != "text":
                raise RuntimeError("rating identifiers must be text")
            try:
                recipe_bytes.decode("utf-8")
                user_bytes.decode("utf-8")
            except UnicodeDecodeError as error:
                raise RuntimeError("ratings database contains invalid UTF-8 text") from error
            if value_type != "integer" or type(value) is not int or not 1 <= value <= 5:
                raise RuntimeError("rating value must be an integer from 1 to 5")
            validated.append((recipe_bytes, user_bytes, value))
        connection.execute("COMMIT")
        return validated
    except BaseException:
        if connection.in_transaction:
            connection.execute("ROLLBACK")
        raise
    finally:
        connection.close()


def _output_documents(rows, data_directory):
    grouped = {}
    for recipe_id, user_id, value in rows:
        grouped.setdefault(recipe_id, []).append((user_id, value))

    name_max = os.pathconf(data_directory, "PC_NAME_MAX")
    documents = {}
    for recipe_id, ratings in grouped.items():
        filename = recipe_id.hex() + ".rating"
        if len(os.fsencode(filename)) > name_max:
            raise RuntimeError(
                "recipe ID cannot be represented as a storage filename: "
                "encoded filename is too long"
            )
        total = sum(value for _, value in ratings)
        average = format(math.floor(total / len(ratings) * 2 + 0.5) / 2, ".17g")
        lines = [str(len(ratings)), average]
        lines.extend(
            f"{value}\t{user_id.hex()}" for user_id, value in ratings
        )
        documents[filename] = ("\n".join(lines) + "\n").encode("ascii")
    return documents


def _path_exists(path):
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    return True


def _write_staged_files(data_directory, documents):
    staged = {}
    try:
        for filename, contents in documents.items():
            descriptor, temporary_name = tempfile.mkstemp(
                prefix=".ratings-migration-", dir=data_directory
            )
            temporary = Path(temporary_name)
            staged[filename] = temporary
            with os.fdopen(descriptor, "wb") as file:
                file.write(contents)
                file.flush()
                os.fsync(file.fileno())
        return staged
    except BaseException:
        for temporary in staged.values():
            try:
                temporary.unlink()
            except FileNotFoundError:
                pass
        raise


def _publish_documents(data_directory, documents, staged):
    published = []
    try:
        for filename, temporary in staged.items():
            target = data_directory / filename
            os.link(temporary, target)
            published.append(target)
            temporary.unlink()
        _directory_fsync(data_directory)
        for filename, expected in documents.items():
            target = data_directory / filename
            _require_regular_file(target)
            if target.read_bytes() != expected:
                raise RuntimeError(f"ratings output verification failed for {filename}")
    except BaseException:
        for target in published:
            try:
                target.unlink()
            except FileNotFoundError:
                pass
        _directory_fsync(data_directory)
        raise


def _remove_published_documents(data_directory, documents):
    for filename in documents:
        try:
            (data_directory / filename).unlink()
        except FileNotFoundError:
            pass
    _directory_fsync(data_directory)


def _rename_legacy_database(database_path, legacy_database_path, data_directory):
    if _path_exists(legacy_database_path):
        raise RuntimeError(f"legacy database backup already exists: {legacy_database_path}")
    os.rename(database_path, legacy_database_path)
    _directory_fsync(data_directory)


def migrate(data_directory=Path("/data")):
    data_directory = Path(data_directory)
    try:
        mode = data_directory.lstat().st_mode
    except OSError as error:
        raise RuntimeError(f"cannot inspect {data_directory}: {error}") from error
    if not stat.S_ISDIR(mode):
        raise RuntimeError(f"expected a directory at {data_directory}")

    version_path = data_directory / VERSION_FILE
    database_path = data_directory / DATABASE_FILE
    legacy_database_path = data_directory / LEGACY_DATABASE_FILE
    _check_version(version_path, SOURCE_VERSION)
    if _path_exists(legacy_database_path):
        raise RuntimeError(
            f"legacy database backup already exists: {legacy_database_path}"
        )
    _require_regular_file(database_path)

    rows = _read_source_rows(database_path)
    documents = _output_documents(rows, data_directory)
    existing = [
        path.name
        for path in data_directory.iterdir()
        if path.name.endswith(".rating")
    ]
    if existing:
        raise RuntimeError(f"ratings output already exists: {existing[0]}")

    staged = _write_staged_files(data_directory, documents)
    try:
        _publish_documents(data_directory, documents, staged)
        try:
            _rename_legacy_database(
                database_path, legacy_database_path, data_directory
            )
        except BaseException:
            if _path_exists(database_path) and not _path_exists(legacy_database_path):
                _remove_published_documents(data_directory, documents)
            raise
        _publish_version(version_path)
    finally:
        for temporary in staged.values():
            try:
                temporary.unlink()
            except FileNotFoundError:
                pass


def main():
    try:
        migrate()
    except (OSError, RuntimeError, sqlite3.Error, UnicodeError) as error:
        print(f"ratings 1-to-2 migration failed: {error}", file=sys.stderr)
        return 1
    print("ratings storage migrated from version 1 to 2")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
