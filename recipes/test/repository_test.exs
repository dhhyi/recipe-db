defmodule Recipes.RepositoryTest do
  use ExUnit.Case

  alias Recipes.Repository

  setup do
    database =
      Path.join(System.tmp_dir!(), "recipes-#{System.unique_integer([:positive])}.sqlite3")

    name = String.to_atom("repository_#{System.unique_integer([:positive])}")
    start_supervised!({Repository, database: database, name: name})
    on_exit(fn -> File.rm(database) end)
    %{repository: name}
  end

  test "backup rejects a missing recipes table without initializing it" do
    root = Path.join(System.tmp_dir!(), "recipes-backup-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    database = Path.join(root, "recipes.sqlite3")
    {:ok, connection} = Exqlite.start_link(database: database)
    assert {:ok, _} = Exqlite.query(connection, "CREATE TABLE unrelated (value TEXT)")
    GenServer.stop(connection)
    original = File.read!(database)
    previous_mode = Application.fetch_env!(:recipes, :mode)
    Application.put_env(:recipes, :mode, :backup)
    on_exit(fn -> Application.put_env(:recipes, :mode, previous_mode) end)

    assert {:stop, message} = Repository.init(database: database)
    assert message =~ "recipes schema unavailable in backup mode"
    assert File.read!(database) == original

    {:ok, connection} = Exqlite.start_link(database: database)
    assert {:ok, _} = Exqlite.query(connection, "CREATE TABLE recipes (id TEXT, document TEXT)")
    GenServer.stop(connection)
    assert {:ok, backup_connection} = Repository.init(database: database)
    GenServer.stop(backup_connection)
  end

  test "backup rejects an absent database without creating paths or changing existing files" do
    root =
      Path.join(System.tmp_dir!(), "recipes-backup-absent-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    database = Path.join(root, "recipes.sqlite3")
    existing_file = Path.join(root, "existing")
    File.write!(existing_file, "untouched")
    previous_mode = Application.fetch_env!(:recipes, :mode)
    Application.put_env(:recipes, :mode, :backup)
    on_exit(fn -> Application.put_env(:recipes, :mode, previous_mode) end)

    assert {:stop, message} = Repository.init(database: database)
    assert message =~ "recipes database missing in backup mode"
    refute File.exists?(database)
    refute File.exists?("#{database}-wal")
    assert File.ls!(root) == ["existing"]
    assert File.read!(existing_file) == "untouched"
  end

  test "backup rejects an orphaned SQLite WAL without creating paths or changing existing files" do
    root =
      Path.join(System.tmp_dir!(), "recipes-backup-wal-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    database = Path.join(root, "recipes.sqlite3")
    wal = "#{database}-wal"
    existing_file = Path.join(root, "existing")
    File.write!(existing_file, "untouched")
    File.write!(wal, "orphaned WAL")
    previous_mode = Application.fetch_env!(:recipes, :mode)
    Application.put_env(:recipes, :mode, :backup)
    on_exit(fn -> Application.put_env(:recipes, :mode, previous_mode) end)

    assert {:stop, message} = Repository.init(database: database)
    assert message =~ "recipes database missing in backup mode"
    refute File.exists?(database)
    assert File.read!(wal) == "orphaned WAL"
    assert Enum.sort(File.ls!(root)) == ["existing", Path.basename(wal)]
    assert File.read!(existing_file) == "untouched"
  end

  test "backup rejects a missing database parent without creating paths or changing existing files" do
    root =
      Path.join(System.tmp_dir!(), "recipes-backup-parent-#{System.unique_integer([:positive])}")

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    parent = Path.join(root, "missing")
    database = Path.join(parent, "recipes.sqlite3")
    existing_file = Path.join(root, "existing")
    File.write!(existing_file, "untouched")
    previous_mode = Application.fetch_env!(:recipes, :mode)
    Application.put_env(:recipes, :mode, :backup)
    on_exit(fn -> Application.put_env(:recipes, :mode, previous_mode) end)

    assert {:stop, message} = Repository.init(database: database)
    assert message =~ "recipes database missing in backup mode"
    refute File.exists?(parent)
    refute File.exists?(database)
    refute File.exists?("#{database}-wal")
    assert File.ls!(root) == ["existing"]
    assert File.read!(existing_file) == "untouched"
  end

  test "does not persist computed recipe fields on create or patch", %{repository: repository} do
    assert {:ok, created} = Repository.create(%{"name" => " Äpfel "}, repository)
    connection = :sys.get_state(repository)

    assert {:ok, %{rows: [[encoded]]}} =
             Exqlite.query(connection, "SELECT document FROM recipes WHERE id = ?", [
               created["id"]
             ])

    refute Map.has_key?(Jason.decode!(encoded), "nameSortKey")

    assert {:ok, _patched} =
             Repository.patch(created["id"], %{"name" => " ÖL Straße "}, repository)

    assert {:ok, %{rows: [[encoded]]}} =
             Exqlite.query(connection, "SELECT document FROM recipes WHERE id = ?", [
               created["id"]
             ])

    refute Map.has_key?(Jason.decode!(encoded), "nameSortKey")
  end

  test "reads existing documents without altering stored data", %{
    repository: repository
  } do
    connection = :sys.get_state(repository)
    timestamp = "2026-10-23T13:00:00.123456Z"

    document =
      Jason.encode!(%{
        "name" => "A\u0308pfel",
        "createdAt" => timestamp,
        "updatedAt" => timestamp
      })

    assert {:ok, _} =
             Exqlite.query(connection, "INSERT INTO recipes (id, document) VALUES (?, ?)", [
               "existing",
               document
             ])

    assert {:ok, recipe} = Repository.get("existing", repository)
    assert recipe["id"] == "existing"
    assert recipe["name"] == "A\u0308pfel"
    assert recipe["createdAt"] == timestamp
    assert recipe["updatedAt"] == timestamp
    assert {:ok, [^recipe]} = Repository.all(repository)

    assert {:ok, %{rows: [[^document]]}} =
             Exqlite.query(connection, "SELECT document FROM recipes WHERE id = ?", ["existing"])

    assert {:ok, patched} = Repository.patch("existing", %{}, repository)
    assert patched == recipe
  end

  test "persists timestamps across repository restarts" do
    database =
      Path.join(System.tmp_dir!(), "recipes-#{System.unique_integer([:positive])}.sqlite3")

    name = String.to_atom("repository_#{System.unique_integer([:positive])}")
    {:ok, first_pid} = Repository.start_link(database: database, name: name)
    assert {:ok, created} = Repository.create(%{"name" => "Rice Pudding"}, name)
    GenServer.stop(first_pid)

    {:ok, second_pid} = Repository.start_link(database: database, name: name)
    assert {:ok, fetched} = Repository.get(created["id"], name)
    assert fetched == created

    GenServer.stop(second_pid)
    File.rm(database)
  end

  test "legacy invalid values are preserved on reads and rejected until repaired", %{
    repository: repository
  } do
    connection = :sys.get_state(repository)

    document = %{
      "name" => " Padded ",
      "ingredients" => [%{"name" => "Rice", "amount" => 3}],
      "createdAt" => "old",
      "updatedAt" => "old"
    }

    assert {:ok, _} =
             Exqlite.query(connection, "INSERT INTO recipes (id, document) VALUES (?, ?)", [
               "legacy",
               Jason.encode!(document)
             ])

    assert {:ok, current} = Repository.get("legacy", repository)
    assert current["name"] == " Padded "

    assert {:error, {:schema_validation, [%{"pointer" => "/ingredients/0/amount"} | _]}} =
             Repository.patch("legacy", %{}, repository)

    assert {:ok, ^current} = Repository.get("legacy", repository)

    assert {:ok, repaired} =
             Repository.patch(
               "legacy",
               %{"ingredients" => [%{"name" => "Rice", "amount" => "3"}]},
               repository
             )

    assert repaired["name"] == "Padded"
    assert repaired["createdAt"] == "old"
    assert repaired["updatedAt"] != "old"
  end

  test "trimming a legacy name on a no-op patch updates its timestamp", %{repository: repository} do
    connection = :sys.get_state(repository)
    document = %{"name" => " Old ", "createdAt" => "old", "updatedAt" => "old"}

    assert {:ok, _} =
             Exqlite.query(connection, "INSERT INTO recipes (id, document) VALUES (?, ?)", [
               "padded",
               Jason.encode!(document)
             ])

    assert {:ok, current} = Repository.get("padded", repository)
    assert current["name"] == " Old "
    assert {:ok, patched} = Repository.patch("padded", %{}, repository)
    assert patched["name"] == "Old"
    assert patched["createdAt"] == "old"
    assert patched["updatedAt"] != "old"
  end

  test "patch validates and normalizes omitted legacy ingredients", %{repository: repository} do
    connection = :sys.get_state(repository)

    document = %{
      "name" => "Meal",
      "ingredients" => [%{"name" => " Rice ", "amount" => " 2 "}, %{"name" => "  "}],
      "createdAt" => "old",
      "updatedAt" => "old"
    }

    assert {:ok, _} =
             Exqlite.query(connection, "INSERT INTO recipes (id, document) VALUES (?, ?)", [
               "legacy-ingredients",
               Jason.encode!(document)
             ])

    assert {:ok, current} = Repository.get("legacy-ingredients", repository)
    assert current["ingredients"] == document["ingredients"]

    assert {:error, {:schema_validation, errors}} =
             Repository.patch("legacy-ingredients", %{"method" => "Cook"}, repository)

    assert Enum.any?(errors, &(&1["pointer"] == "/ingredients/1/name"))
    assert {:ok, ^current} = Repository.get("legacy-ingredients", repository)

    assert {:ok, repaired} =
             Repository.patch(
               "legacy-ingredients",
               %{"ingredients" => [%{"name" => " Rice ", "amount" => " 2 "}]},
               repository
             )

    assert repaired["ingredients"] == [%{"name" => "Rice", "amount" => "2"}]
    assert repaired["createdAt"] == "old"
    assert repaired["updatedAt"] != "old"

    assert {:ok, _} =
             Exqlite.query(connection, "UPDATE recipes SET document = ? WHERE id = ?", [
               Jason.encode!(
                 Map.put(document, "ingredients", [%{"name" => " Rice ", "unit" => " g "}])
               ),
               "legacy-ingredients"
             ])

    assert {:ok, normalized} = Repository.patch("legacy-ingredients", %{}, repository)
    assert normalized["ingredients"] == [%{"name" => "Rice", "unit" => "g"}]
    assert normalized["createdAt"] == "old"
    assert normalized["updatedAt"] != "old"
  end
end
