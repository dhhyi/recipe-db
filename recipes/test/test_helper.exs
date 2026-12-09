if Enum.any?(Application.started_applications(), fn {name, _, _} -> name == :recipes end) do
  raise "Recipes already started before test storage isolation. Run mise run --raw in-devcontainer recipes test or mix test --no-start."
end

previous_data_location = System.get_env("DATA_LOCATION")

directory =
  Path.join(
    System.tmp_dir!(),
    "recipes-test-#{System.pid()}-#{System.unique_integer([:positive])}"
  )

File.mkdir!(directory)
System.put_env("DATA_LOCATION", directory)
System.put_env("APP_MODE", "testing")
{:ok, _} = Application.ensure_all_started(:recipes)

ExUnit.start()

ExUnit.after_suite(fn _result ->
  :ok = Application.stop(:recipes)
  File.rm_rf!(directory)

  if previous_data_location do
    System.put_env("DATA_LOCATION", previous_data_location)
  else
    System.delete_env("DATA_LOCATION")
  end
end)
